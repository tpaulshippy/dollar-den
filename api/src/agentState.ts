// Household state materialization for the agent REST API.
//
// Pulls the household's opaque envelopes, decrypts them in memory with the
// presented syncCode (never persisted, never logged), and replays the
// changes in rowid (server seq) order, mirroring the iOS appliers in
// BudgetStore.applyOneInMemory as closely as a seq-ordered replay can:
//
// - account / payee / payee-alias: strictly-newer row `updatedAt` wins by
//   id (ties keep the stored row; payee/alias tie-break only at exactly
//   DISTANT_PAST_ISO = smaller name/pattern, as on iOS).
// - transaction: split-gated (splitsValid); strictly-newer wins; a recorded
//   tombstone >= tx.updatedAt rejects it. Accepted rows run the silent
//   remote payee-link synthesis (BudgetStore.swift:3717-3726): a nil
//   payeeID resolves-or-creates deterministically, an unknown payeeID
//   stubs a distantPast row. deleteTransaction expunges rows with `at`
//   newer than the row's updatedAt (cascade to the transfer partner leg),
//   recording the tombstone either way.
// - structure: adopted only when its `updatedAt` beats the budget's
//   structureVersion clock (plan/cover applications bump that clock to
//   their envelope time, mirroring iOS `structureVersion` bumps — but
//   stamped with envelopeUpdatedAt, not wall clock); tombstone marks merge
//   per-id by max clock, then locally-held marks the payload no longer
//   carries drop when older than the payload (BudgetStore.swift:149-192).
// - income: absolute scalar set (derived expectations win at view time).
// - incomeExpectation / fund: month-scoped strictly-newer LWW by id
//   (tombstone rides in-row). month: household LWW by descriptor monthKey,
//   closed-wins-on-tie (MonthStore.swift:792-806).
// - cover: clamped like iOS (min of cents, source remaining, target hole)
//   using server-derived `spent` (system rows — opening balances and
//   transfer legs — never count as spend).
//
// Incremental cache: a watermark cache (WeakMap keyed by the DB binding,
// per-household {state, seq}, LRU-capped at 16 households per DB). Every
// load runs a cheap COUNT/SUM preflight, then fetches only rows with
// rowid > seq, so repeated reads hit D1 for new rows only and never serve
// stale state within the isolate. It is ephemeral runtime state only —
// never D1 — and invalidated on agent writes via invalidateStateCache.

import {
  type Account,
  type FundState,
  type IncomeExpectation,
  type MonthDescriptor,
  type MonthStructure,
  type Payee,
  type PayeeAlias,
  type TombstoneMark,
  type Transaction,
  type V2Payload,
  DISTANT_PAST_ISO,
  openPayloadDetailed,
  splitsValid,
} from './agentPayload.ts';

export interface BudgetState {
  monthKey: string;
  plannedIncome: number;
  // structureVersion clock (ISO, '' = none): plan/cover applications bump
  // it to their envelope time; structure payloads must beat it to adopt.
  structureVersion: string;
  structure: MonthStructure | null;
  // Live groups derived from the winning structure plus plan/cover aging.
  // Categories carry `planned` aged in place; `spent` is recomputed from
  // transactions on read (see computeSpent) and stored here only as the
  // structure-sender value (iOS preserves local spent on adopt).
}

export interface HouseholdState {
  accounts: Map<string, Account>;
  payees: Map<string, Payee>;
  aliases: Map<string, PayeeAlias>;
  transactions: Map<string, Transaction>;
  // Payload monthKey per transaction id (iOS routes by payload monthKey,
  // which is normally the month of the transaction date).
  txMonth: Map<string, string>;
  // Tombstone clocks per expunged transaction id (ISO).
  txTombstones: Map<string, string>;
  budgets: Map<string, BudgetState>;
  expectations: Map<string, IncomeExpectation>;
  funds: Map<string, FundState>;
  months: Map<string, MonthDescriptor>;
  skipped: number; // envelopes that failed to open/decode (never logged)
  authFailures: number; // envelopes whose ciphertext failed Poly1305 auth
  droppedPlans: number; // plan ops naming a category absent from the structure
}

export function emptyState(): HouseholdState {
  return {
    accounts: new Map(),
    payees: new Map(),
    aliases: new Map(),
    transactions: new Map(),
    txMonth: new Map(),
    txTombstones: new Map(),
    budgets: new Map(),
    expectations: new Map(),
    funds: new Map(),
    months: new Map(),
    skipped: 0,
    authFailures: 0,
    droppedPlans: 0,
  };
}

export function isMonthClosed(state: HouseholdState, monthKey: string): boolean {
  return state.months.get(monthKey)?.state === 'closed';
}

// Derived planned income (iOS reconcileDerivedIncome): when live
// expectation rows exist for the month, the derived sum wins over the
// legacy scalar — held-for-next-month rows are excluded, so an all-held
// month derives 0 rather than falling back to the scalar.
export function derivedPlannedIncome(
  state: HouseholdState,
  monthKey: string,
  scalar: number,
): number {
  let live = 0;
  let sum = 0;
  for (const row of state.expectations.values()) {
    if (row.tombstone || row.monthKey !== monthKey) continue;
    live += 1;
    if (!row.heldForNextMonth) sum += row.expectedAmount;
  }
  return live > 0 ? sum : scalar;
}

export function fundCarryover(state: HouseholdState, categoryID: string): boolean {
  const fund = state.funds.get(categoryID);
  return fund !== undefined && !fund.tombstone && fund.isFund;
}

// Max envelopes decrypted per materialization. Pure-TS ChaCha20-Poly1305
// on the Workers free tier bounds what a single request can do; a household
// past this cap (or the ciphertext byte cap below) gets an explicit 413
// instead of a silent partial state — checked by SQL preflight before any
// row is fetched.
export const MAX_ENVELOPES = 5000;
export const MAX_MATERIALIZE_BYTES = 16 * 1024 * 1024;

const CACHE_CAP = 16;
const stateCache = new WeakMap<object, Map<string, { state: HouseholdState; seq: number }>>();

export function invalidateStateCache(db: object, householdHash: string): void {
  stateCache.get(db)?.delete(householdHash);
}

function budgetFor(state: HouseholdState, monthKey: string): BudgetState {
  let b = state.budgets.get(monthKey);
  if (!b) {
    b = { monthKey, plannedIncome: 0, structureVersion: '', structure: null };
    state.budgets.set(monthKey, b);
  }
  return b;
}

// System rows (opening-balance markers, transfer legs) are ledger
// baselines/moves, never spend: excluded whole-row, splits included.
// Trashed rows (deletedAt set) still count, matching iOS foldedSpent.
function isSystemRow(t: Transaction): boolean {
  return t.isOpeningBalance || t.transferID !== undefined;
}

function spentOf(state: HouseholdState, monthKey: string, categoryID: string): number {
  let total = 0;
  for (const [id, t] of state.transactions) {
    if (isSystemRow(t)) continue;
    if ((state.txMonth.get(id) ?? monthOfDate(t.date)) !== monthKey) continue;
    if (t.splits && t.splits.length > 0) {
      for (const s of t.splits) if (s.categoryID === categoryID) total += s.amountCents;
    } else if (t.categoryID === categoryID) {
      total += t.amountCents;
    }
  }
  return total;
}

export function monthOfDate(iso: string): string {
  return iso.slice(0, 7);
}

function bumpStructureVersion(b: BudgetState, envelopeUpdatedAt: string): void {
  if (envelopeUpdatedAt > b.structureVersion) b.structureVersion = envelopeUpdatedAt;
}

// Month-scoped kinds: a payload with monthKey '' has no owning store and
// is skipped entirely (household kinds — account/payee/payeeAlias/month —
// are unaffected).
const MONTH_SCOPED_KINDS = new Set([
  'income',
  'plan',
  'cover',
  'structure',
  'transaction',
  'deleteTransaction',
  'incomeExpectation',
  'fund',
]);

// Applies one decoded payload. `envelopeUpdatedAt` is the envelope
// header's updatedAt (ISO, '' when unknown): plan/cover applications stamp
// the budget's structureVersion with it, exactly like iOS bumps its
// structureVersion on apply (wall clock there, envelope clock here so a
// seq-ordered replay stays deterministic).
export function applyPayload(
  state: HouseholdState,
  payload: V2Payload,
  envelopeUpdatedAt: string = '',
): void {
  const { monthKey, change } = payload;
  if (monthKey === '' && MONTH_SCOPED_KINDS.has(change.kind)) return;
  switch (change.kind) {
    case 'account': {
      const cur = state.accounts.get(change.account.id);
      if (!cur || change.account.updatedAt > cur.updatedAt) {
        state.accounts.set(change.account.id, change.account);
      }
      return;
    }
    case 'payee': {
      const cur = state.payees.get(change.payee.id);
      if (
        !cur ||
        change.payee.updatedAt > cur.updatedAt ||
        (change.payee.updatedAt === cur.updatedAt &&
          change.payee.updatedAt === DISTANT_PAST_ISO &&
          change.payee.name < cur.name)
      ) {
        state.payees.set(change.payee.id, change.payee);
      }
      return;
    }
    case 'payeeAlias': {
      const cur = state.aliases.get(change.alias.id);
      if (
        !cur ||
        change.alias.updatedAt > cur.updatedAt ||
        (change.alias.updatedAt === cur.updatedAt &&
          change.alias.updatedAt === DISTANT_PAST_ISO &&
          change.alias.pattern < cur.pattern)
      ) {
        state.aliases.set(change.alias.id, change.alias);
      }
      return;
    }
    case 'income': {
      budgetFor(state, monthKey).plannedIncome = change.cents;
      return;
    }
    case 'plan': {
      const b = budgetFor(state, monthKey);
      const cat = findCategory(b, change.categoryID);
      if (!cat) {
        state.droppedPlans += 1;
        return;
      }
      cat.planned = change.cents;
      bumpStructureVersion(b, envelopeUpdatedAt);
      return;
    }
    case 'cover': {
      if (change.from === change.to || change.cents <= 0) return;
      const b = budgetFor(state, monthKey);
      const from = findCategory(b, change.from);
      const to = findCategory(b, change.to);
      if (!from || !to) return;
      const amount = Math.min(
        change.cents,
        Math.max(0, from.planned - spentOf(state, monthKey, from.id)),
        Math.max(0, spentOf(state, monthKey, to.id) - to.planned),
      );
      if (amount <= 0) return;
      from.planned -= amount;
      to.planned += amount;
      bumpStructureVersion(b, envelopeUpdatedAt);
      return;
    }
    case 'structure': {
      const b = budgetFor(state, monthKey);
      mergeStructure(b, change.structure);
      return;
    }
    case 'transaction': {
      const t = change.transaction;
      if (
        !splitsValid(t.splits, t.amountCents, {
          isOpeningBalance: t.isOpeningBalance,
          hasTransfer: t.transferID !== undefined,
        })
      ) {
        return;
      }
      if (t.splits && t.splits.length > 0) t.categoryID = undefined;
      const tomb = state.txTombstones.get(t.id);
      if (tomb !== undefined && tomb >= t.updatedAt) return;
      const cur = state.transactions.get(t.id);
      if (cur && t.updatedAt <= cur.updatedAt) return;
      // Acceptance first (BudgetStore.swift:3697-3709): synthesis runs only
      // for rows that will actually be stored, so a stale legacy row can
      // never leave a phantom payee behind.
      synthesizePayeeLink(state, t);
      state.transactions.set(t.id, t);
      state.txMonth.set(t.id, monthKey);
      state.txTombstones.delete(t.id);
      return;
    }
    case 'deleteTransaction': {
      applyDelete(state, change.id, change.at);
      return;
    }
    case 'incomeExpectation': {
      const row = change.expectation;
      if (row.monthKey !== monthKey) return;
      budgetFor(state, monthKey);
      const cur = state.expectations.get(row.id);
      if (!cur || row.updatedAt > cur.updatedAt) {
        state.expectations.set(row.id, row);
      }
      return;
    }
    case 'fund': {
      const fund = change.fund;
      const cur = state.funds.get(fund.id);
      if (!cur || fund.updatedAt > cur.updatedAt) {
        state.funds.set(fund.id, fund);
      }
      return;
    }
    case 'month': {
      // Household-scoped (payload monthKey '' on the wire): store by the
      // descriptor's own monthKey, MonthStore LWW with closed-wins-on-tie.
      const desc = change.month;
      const cur = state.months.get(desc.monthKey);
      if (
        !cur ||
        desc.updatedAt > cur.updatedAt ||
        (desc.updatedAt === cur.updatedAt &&
          desc.state === 'closed' &&
          cur.state !== 'closed')
      ) {
        state.months.set(desc.monthKey, desc);
      }
      return;
    }
  }
}

// Per-id tombstone-mark merge (BudgetStore.swift:153-172): merged clock =
// max(payload mark, existing mark) per id; then existing marks the payload
// no longer carries drop when their clock is older than the payload stamp.
function mergeMarks(
  existing: TombstoneMark[],
  incoming: TombstoneMark[],
  payloadUpdatedAt: string,
): TombstoneMark[] {
  const merged = new Map<string, string>();
  for (const m of existing) merged.set(m.id, m.at);
  const incomingIDs = new Set<string>();
  for (const m of incoming) {
    incomingIDs.add(m.id);
    const prev = merged.get(m.id);
    if (prev === undefined || m.at > prev) merged.set(m.id, m.at);
  }
  for (const [id, at] of [...merged.entries()]) {
    if (!incomingIDs.has(id) && at < payloadUpdatedAt) merged.delete(id);
  }
  return [...merged.entries()].map(([id, at]) => ({ id, at }));
}

// Adopt a structure payload iff it beats the budget's structureVersion
// clock (BudgetStore.applyStructurePayloadInMemory, Swift:149-192):
// marks merge per id, groups/categories filter by merged mark ids, and
// the payload's own marks (merged) ride along as deletedGroupIDs /
// deletedCategoryIDs. Sender `planned` wins verbatim on adopt.
function mergeStructure(b: BudgetState, payload: MonthStructure): void {
  if (!(payload.updatedAt > b.structureVersion)) return;
  const deletedGroupIDs = mergeMarks(
    b.structure?.deletedGroupIDs ?? [],
    payload.deletedGroupIDs,
    payload.updatedAt,
  );
  const deletedCategoryIDs = mergeMarks(
    b.structure?.deletedCategoryIDs ?? [],
    payload.deletedCategoryIDs,
    payload.updatedAt,
  );
  const deadGroups = new Set(deletedGroupIDs.map(m => m.id));
  const deadCats = new Set(deletedCategoryIDs.map(m => m.id));
  const groups = payload.groups
    .filter(g => !deadGroups.has(g.id))
    .map(g => ({
      ...g,
      categories: g.categories
        .filter(c => !deadCats.has(c.id))
        .map(c => ({ ...c })),
    }));
  b.structure = { ...payload, groups, deletedGroupIDs, deletedCategoryIDs };
  b.structureVersion = payload.updatedAt;
}

// ---------------------------------------------------------------------------
// Payee synthesis (remote-apply semantics, BudgetStore.swift:3717-3726 +
// preparePayeeLink silent mode at 1735-1764 + resolvePayee at 1686-1721).
//
// The remote path in applyOneInMemory branches on the incoming payeeID:
// - nil: preparePayeeLink(silent:true, clock:.distantPast) resolves-or-
//   creates from the display/imported text ("Coffee" mints the same
//   deterministic payee on every device).
// - set but unknown to the ledger: a stub payee row is appended from the
//   display string so links never dangle; the real row LWW-wins later.
// - set and known: stored as-is (the linked-name fast path inside
//   preparePayeeLink is unreachable remotely); the only canonicalization
//   kept is the mergedInto-forwarded live name when it already equals the
//   incoming text, mirroring preparePayeeLink's early exit.
// System rows (opening balances, transfer legs) never link in either path.

function deterministicUuid(domain: string, key: string): string {
  const bytes = new TextEncoder().encode(`${domain}:${key}`);
  const prime = 0x100000001b3n;
  const mask = 0xffffffffffffffffn;
  const fnv = (seed: bigint): bigint => {
    let h = seed;
    for (const b of bytes) {
      h ^= BigInt(b);
      h = (h * prime) & mask;
    }
    return h;
  };
  let lo = fnv(0xcbf29ce484222325n);
  let hi = fnv(0x84222325cbf29ce4n);
  hi = (hi & 0xffffffffffff0fffn) | 0x0000000000004000n;
  lo = (lo & 0x3fffffffffffffffn) | 0x8000000000000000n;
  const hex16 = (v: bigint): string => v.toString(16).padStart(16, '0');
  const raw = `${hex16(hi)}${hex16(lo)}`;
  return `${raw.slice(0, 8)}-${raw.slice(8, 12)}-${raw.slice(12, 16)}-${raw.slice(16, 20)}-${raw.slice(20)}`;
}

// Live payee by id following merge forwarding (payee(id:), Swift:1557-1566):
// tombstoned rows with mergedInto resolve to their winner, transitively.
// Capped at 8 hops (and cycle-safe) for a total, bounded walk.
function livePayeeForwarding(state: HouseholdState, id: string): Payee | null {
  let current: string | undefined = id;
  const seen = new Set<string>();
  for (let hops = 0; hops <= 8 && current !== undefined && !seen.has(current); hops += 1) {
    seen.add(current);
    const row = state.payees.get(current);
    if (!row) return null;
    if (!row.tombstone) return row;
    current = row.mergedInto;
  }
  return null;
}

function livePayeeDirect(state: HouseholdState, id: string): Payee | null {
  const row = state.payees.get(id);
  return row && !row.tombstone ? row : null;
}

// Ordered alias resolution (matchPayee, Swift:1597-1623): exact aliases
// first (case-insensitive), then contains aliases in position order.
// Tombstoned aliases and aliases targeting tombstoned payees never win.
// Deterministic: exact candidates scan in alias-id order, contains in
// (position, id) order, independent of map iteration order.
function matchAliasPayee(state: HouseholdState, raw: string): Payee | null {
  const needle = raw.toLowerCase();
  const byId = (x: PayeeAlias, y: PayeeAlias): number =>
    x.id < y.id ? -1 : x.id > y.id ? 1 : 0;
  const exact = [...state.aliases.values()]
    .filter(
      a => !a.tombstone && a.match === 'exact' && a.pattern.toLowerCase() === needle,
    )
    .sort(byId);
  for (const alias of exact) {
    const hit = livePayeeDirect(state, alias.payeeID);
    if (hit) return hit;
  }
  const contains = [...state.aliases.values()]
    .filter(
      a =>
        !a.tombstone &&
        a.match === 'contains' &&
        a.pattern !== '' &&
        needle.includes(a.pattern.toLowerCase()),
    )
    .sort((x, y) => x.position - y.position || byId(x, y));
  for (const alias of contains) {
    const hit = livePayeeDirect(state, alias.payeeID);
    if (hit) return hit;
  }
  return null;
}

function synthesizePayeeLink(state: HouseholdState, t: Transaction): void {
  if (t.isOpeningBalance || t.transferID !== undefined) return;
  const display = t.payee.trim();
  const raw = display || (t.importedName ?? '').trim();
  if (t.payeeID !== undefined) {
    if (state.payees.has(t.payeeID)) {
      const linked = livePayeeForwarding(state, t.payeeID);
      if (linked && raw !== '' && linked.name === raw) t.payee = linked.name;
      return;
    }
    // Stub branch (Swift:3721-3722): unknown link id materializes a
    // distantPast row named from the display string. Fires regardless of
    // whether the text is empty — the real row replaces it via LWW.
    state.payees.set(t.payeeID, {
      id: t.payeeID,
      name: t.payee,
      favorite: false,
      tombstone: false,
      updatedAt: DISTANT_PAST_ISO,
    });
    return;
  }
  if (raw === '') return;
  let row = matchAliasPayee(state, raw);
  if (!row) {
    // Silent resolve-or-create (Swift:1689-1720, clock = distantPast):
    // deterministic id on the lowercased text; an existing (possibly
    // tombstoned) row is kept verbatim — silent synthesis never resurrects.
    const id = deterministicUuid('payee', raw.toLowerCase());
    const existing = state.payees.get(id);
    if (existing) {
      row = existing;
    } else {
      row = {
        id,
        name: raw,
        favorite: false,
        tombstone: false,
        updatedAt: DISTANT_PAST_ISO,
      };
      state.payees.set(id, row);
    }
    const aliasID = deterministicUuid('payee-alias', `${id.toUpperCase()}:exact`);
    if (!state.aliases.has(aliasID)) {
      state.aliases.set(aliasID, {
        id: aliasID,
        payeeID: id,
        pattern: raw,
        match: 'exact',
        position: 0,
        tombstone: false,
        updatedAt: DISTANT_PAST_ISO,
      });
    }
  }
  t.payeeID = row.id;
  t.payee = row.name;
  t.importedName = raw;
}

function recordTombstone(state: HouseholdState, id: string, atIso: string): void {
  const prev = state.txTombstones.get(id);
  if (prev === undefined || atIso > prev) state.txTombstones.set(id, atIso);
}

// Expunge one transaction (tombstone recorded either way) and cascade to
// its transfer partner: deleting one leg of a transfer pair deletes the
// other under the same clock rule (partner removed only when `at` beats
// the partner's updatedAt). An unknown target records its tombstone but
// cascades nothing — its transferID is unknowable.
function applyDelete(state: HouseholdState, id: string, atIso: string): void {
  const cur = state.transactions.get(id);
  if (cur && atIso <= cur.updatedAt) return;
  const deletedTx = cur;
  state.transactions.delete(id);
  state.txMonth.delete(id);
  recordTombstone(state, id, atIso);
  if (!deletedTx || deletedTx.transferID === undefined) return;
  const partners = [...state.transactions.values()]
    .filter(t => t.id !== id && t.transferID === deletedTx.transferID)
    .sort((x, y) => (x.id < y.id ? -1 : x.id > y.id ? 1 : 0));
  const partner = partners[0];
  if (!partner || atIso <= partner.updatedAt) return;
  state.transactions.delete(partner.id);
  state.txMonth.delete(partner.id);
  recordTombstone(state, partner.id, atIso);
}

function findCategory(b: BudgetState, categoryID: string) {
  if (!b.structure) return undefined;
  for (const g of b.structure.groups) {
    const c = g.categories.find(c => c.id === categoryID);
    if (c) return c;
  }
  return undefined;
}

export class HouseholdTooLargeError extends Error {
  constructor() {
    super('household-too-large');
  }
}

interface EnvelopeRow {
  rowid: number;
  header: string;
  nonce: string;
  ciphertext: string;
}

// Canonical envelope-header timestamp gate: exactly
// YYYY-MM-DDTHH:MM:SS.mmmZ and a real date, else null.
function strictParse(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(v)) return null;
  return Number.isNaN(Date.parse(v)) ? null : v;
}

// Structural D1 shim: prepare/bind with all() (row fetch) and first()
// (preflight aggregate). Compatible with the agentApi env.DB as never cast.
export interface StateDb {
  prepare(sql: string): {
    bind(...p: unknown[]): {
      all():
        | Promise<{ results: EnvelopeRow[] }>
        | { results: EnvelopeRow[] };
      first():
        | Promise<{ n: number; bytes: number } | null>
        | { n: number; bytes: number }
        | null;
    };
  };
}

export async function loadState(
  db: StateDb,
  householdHash: string,
  key: Uint8Array,
  opts: { fresh?: boolean } = {},
): Promise<HouseholdState> {
  // opts.fresh is accepted for call-site compatibility but ignored: the
  // watermark cache always re-reads D1 for rows past the stored seq.
  void opts;
  const pre = await db
    .prepare(
      `SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(ciphertext)), 0) AS bytes
       FROM e2e_envelopes WHERE household_hash = ?`,
    )
    .bind(householdHash)
    .first();
  const n = Number(pre?.n ?? 0);
  const bytes = Number(pre?.bytes ?? 0);
  if (n > MAX_ENVELOPES || bytes > MAX_MATERIALIZE_BYTES) {
    throw new HouseholdTooLargeError();
  }
  const cached = stateCache.get(db as object)?.get(householdHash);
  const state = cached?.state ?? emptyState();
  let seq = cached?.seq ?? 0;
  for (;;) {
    const { results } = await db
      .prepare(
        `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
         WHERE household_hash = ? AND rowid > ? ORDER BY rowid ASC LIMIT ?`,
      )
      .bind(householdHash, seq, 500)
      .all();
    const rows = results ?? [];
    if (rows.length === 0) break;
    for (const row of rows) {
      const rowid = Number(row.rowid);
      if (rowid > seq) seq = rowid;
      try {
        const parsed: unknown = JSON.parse(row.header);
        const header: Record<string, unknown> =
          typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)
            ? (parsed as Record<string, unknown>)
            : {};
        const { payload, authFailed } = openPayloadDetailed(key, row.nonce, row.ciphertext);
        if (authFailed) {
          state.authFailures += 1;
          state.skipped += 1;
          continue;
        }
        if (!payload) {
          state.skipped += 1;
          continue;
        }
        if (header['deleted'] === true) {
          // Header-tombstone conversion (iOS SyncEngine): only a
          // transaction payload becomes a delete (at the header clock);
          // a deleteTransaction payload applies normally; anything else
          // is suppressed whole-envelope.
          if (payload.change.kind === 'transaction') {
            const tx = payload.change.transaction;
            applyDelete(state, tx.id, strictParse(header['updatedAt']) ?? tx.updatedAt);
          } else if (payload.change.kind === 'deleteTransaction') {
            applyPayload(state, payload, strictParse(header['updatedAt']) ?? '');
          }
          continue;
        }
        applyPayload(state, payload, strictParse(header['updatedAt']) ?? '');
      } catch {
        state.skipped += 1;
      }
    }
    if (rows.length < 500) break;
  }
  let perDb = stateCache.get(db as object);
  if (!perDb) {
    perDb = new Map();
    stateCache.set(db as object, perDb);
  }
  perDb.delete(householdHash);
  perDb.set(householdHash, { state, seq });
  while (perDb.size > CACHE_CAP) {
    const oldest = perDb.keys().next().value;
    if (oldest === undefined) break;
    perDb.delete(oldest);
  }
  return state;
}

// Server-derived spent per category for a budget month (response shaping).
// System rows (opening balances, transfer legs) never count; trashed rows
// (deletedAt set) still do.
export function computeSpent(state: HouseholdState, monthKey: string): Map<string, number> {
  const spent = new Map<string, number>();
  for (const [id, t] of state.transactions) {
    if (isSystemRow(t)) continue;
    if ((state.txMonth.get(id) ?? monthOfDate(t.date)) !== monthKey) continue;
    if (t.splits && t.splits.length > 0) {
      for (const s of t.splits) {
        if (s.categoryID) spent.set(s.categoryID, (spent.get(s.categoryID) ?? 0) + s.amountCents);
      }
    } else if (t.categoryID) {
      spent.set(t.categoryID, (spent.get(t.categoryID) ?? 0) + t.amountCents);
    }
  }
  return spent;
}
