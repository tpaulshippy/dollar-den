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
//   newer than the row's updatedAt (unconditional cascade via the mutual
//   transferID pointer to the partner leg), recording the tombstone
//   either way; expunged spent persists in a per-tx ledger until the tx
//   resurrects.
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
  parseCanonicalIso,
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

export interface ExpungedSpentEntry {
  monthKey: string;
  amounts: Map<string, number>; // categoryID -> cents expunged with the tx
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
  // Funds keyed `${monthKey}:${id}` (payload monthKey scope).
  funds: Map<string, FundState>;
  // Sticky fund carryover keys `${monthKey}:${categoryID}`: added when a
  // winning fund row isFund && !tombstone, never removed (mirrors the iOS
  // flip-on-only carryover; unmake/tombstone do not clear it).
  fundCarryover: Set<string>;
  // Per-tx expunged-spent ledger: deleting a tx keeps its spent
  // contribution in server-derived spent (iOS expunge keeps folded spent);
  // resurrection of the same tx id deletes its ledger entry so the live
  // row is not double-counted.
  expungedSpentByTx: Map<string, ExpungedSpentEntry>;
  months: Map<string, MonthDescriptor>;
  // Month-scoped payloads received while their month was closed, in seq
  // order per month; replayed when a reopen descriptor lands (iOS
  // deferred queue). Entries for months that never reopen stay parked.
  deferred: Map<string, { payload: V2Payload; envelopeUpdatedAt: string }[]>;
  skipped: number; // envelopes that failed to open/decode (never logged)
  // Envelope ids (header.id, else `row:<rowid>`) whose ciphertext last
  // failed Poly1305 auth. A later successful open of the same envelope id
  // (re-PUT) clears it, so undecryptability self-heals.
  failedEnvelopes: Set<string>;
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
    fundCarryover: new Set(),
    expungedSpentByTx: new Map(),
    months: new Map(),
    deferred: new Map(),
    skipped: 0,
    failedEnvelopes: new Set(),
    droppedPlans: 0,
  };
}

export function hasUndecryptable(state: HouseholdState): boolean {
  return state.failedEnvelopes.size > 0;
}

export function isMonthClosed(state: HouseholdState, monthKey: string): boolean {
  return state.months.get(monthKey)?.state === 'closed';
}

// Derived planned income (iOS reconcileDerivedIncome): when ANY
// expectation rows exist for the month (live or tombstoned), the derived
// sum wins over the legacy scalar — held-for-next-month rows are excluded,
// so an all-held or all-tombstoned month derives 0 rather than falling
// back to the scalar.
export function derivedPlannedIncome(
  state: HouseholdState,
  monthKey: string,
  scalar: number,
): number {
  let any = false;
  let sum = 0;
  for (const row of state.expectations.values()) {
    if (row.monthKey !== monthKey) continue;
    any = true;
    if (!row.tombstone && !row.heldForNextMonth) sum += row.expectedAmount;
  }
  return any ? sum : scalar;
}

export function fundCarryover(
  state: HouseholdState,
  monthKey: string,
  categoryID: string,
): boolean {
  const key = `${monthKey}:${categoryID}`;
  if (state.fundCarryover.has(key)) return true;
  const fund = state.funds.get(key);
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
// Single-flight loads: concurrent loadState calls for the same (db, hash)
// share one in-flight execution, so a cover/plan envelope can never be
// double-applied by two overlapping replays over the watermark.
const inFlight = new WeakMap<object, Map<string, Promise<HouseholdState>>>();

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
  for (const entry of state.expungedSpentByTx.values()) {
    if (entry.monthKey !== monthKey) continue;
    total += entry.amounts.get(categoryID) ?? 0;
  }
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

// Spent contribution of one row (system rows excluded whole-row; splits
// fan out per child category), recorded into the expunged-spent ledger
// under the row's tx month at delete time so computeSpent keeps counting
// expunged rows exactly as before the delete.
function recordExpungedSpent(state: HouseholdState, t: Transaction): void {
  if (isSystemRow(t)) return;
  const amounts = new Map<string, number>();
  if (t.splits && t.splits.length > 0) {
    for (const s of t.splits) {
      if (s.categoryID) amounts.set(s.categoryID, (amounts.get(s.categoryID) ?? 0) + s.amountCents);
    }
  } else if (t.categoryID) {
    amounts.set(t.categoryID, t.amountCents);
  }
  if (amounts.size === 0) return;
  const monthKey = state.txMonth.get(t.id) ?? monthOfDate(t.date);
  state.expungedSpentByTx.set(t.id, { monthKey, amounts });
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
  // Closed-month replay parking (SyncEngine deferred queue): month-scoped
  // ops arriving while their month is closed are buffered per month and
  // replayed in seq order when a reopen descriptor lands (see 'month').
  // Household kinds + month descriptors are unaffected.
  if (MONTH_SCOPED_KINDS.has(change.kind) && isMonthClosed(state, monthKey)) {
    const q = state.deferred.get(monthKey) ?? [];
    q.push({ payload, envelopeUpdatedAt });
    state.deferred.set(monthKey, q);
    return;
  }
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
      // Resurrection after an expunge: drop the tx's expunged-spent ledger
      // entry so its (possibly new) live contribution is not double-counted.
      // A plain REPLACE of a live row has no tombstone and leaves any
      // ledger untouched (the old version's spent drops out of the live sum).
      if (tomb !== undefined) state.expungedSpentByTx.delete(t.id);
      state.txTombstones.delete(t.id);
      return;
    }
    case 'deleteTransaction': {
      applyDelete(state, change.id, change.at);
      return;
    }
    case 'incomeExpectation': {
      const row = change.expectation;
      // Guard BEFORE LWW: blank names / non-positive amounts / off-month
      // rows are rejected with no store or clock effect (a newer blank
      // row can never overwrite or tombstone a live expectation).
      if (row.monthKey !== monthKey) return;
      if (typeof row.name !== 'string' || row.name.trim() === '') return;
      if (!(row.expectedAmount > 0)) return;
      budgetFor(state, monthKey);
      const cur = state.expectations.get(row.id);
      if (!cur || row.updatedAt > cur.updatedAt) {
        state.expectations.set(row.id, row);
      }
      return;
    }
    case 'fund': {
      const fund = change.fund;
      const key = `${monthKey}:${fund.id}`;
      const cur = state.funds.get(key);
      if (!cur || fund.updatedAt > cur.updatedAt) {
        state.funds.set(key, fund);
        if (fund.isFund && !fund.tombstone) state.fundCarryover.add(key);
      }
      return;
    }
    case 'month': {
      // Household-scoped (payload monthKey '' on the wire): store by the
      // descriptor's own monthKey, MonthStore LWW with closed-wins-on-tie.
      const desc = change.month;
      const wasClosed = isMonthClosed(state, desc.monthKey);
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
      // Reopen replay: drain this month's deferred queue in seq order
      // (SyncEngine.replayDeferred), now that the month is open again.
      if (wasClosed && !isMonthClosed(state, desc.monthKey)) {
        const queued = state.deferred.get(desc.monthKey) ?? [];
        state.deferred.delete(desc.monthKey);
        for (const entry of queued) {
          applyPayload(state, entry.payload, entry.envelopeUpdatedAt);
        }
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
// - set with no live forwarded payee: a stub payee row is appended from
//   the display string verbatim so links never dangle; the real row
//   LWW-wins later.
// - set with a forwarded-live payee: stored VERBATIM (no rewrite).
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

function livePayeeDirect(state: HouseholdState, id: string): Payee | null {
  const row = state.payees.get(id);
  return row && !row.tombstone ? row : null;
}

// Ordered alias resolution (matchPayee, Swift:1597-1623): exact aliases
// first (case-insensitive, Map insertion order — first wins), then contains
// aliases stable-sorted by position (ties keep insertion order).
// Tombstoned aliases and aliases targeting tombstoned payees never win.
function matchAliasPayee(state: HouseholdState, raw: string): Payee | null {
  const needle = raw.toLowerCase();
  for (const alias of state.aliases.values()) {
    if (alias.tombstone || alias.match !== 'exact') continue;
    if (alias.pattern.toLowerCase() !== needle) continue;
    const hit = livePayeeDirect(state, alias.payeeID);
    if (hit) return hit;
  }
  const contains = [...state.aliases.values()].filter(
    a =>
      !a.tombstone &&
      a.match === 'contains' &&
      a.pattern !== '' &&
      needle.includes(a.pattern.toLowerCase()),
  );
  contains.sort((x, y) => x.position - y.position);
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
    // Known-link branch (Swift:3721): the id exists in the ledger at all
    // (tombstoned rows included — cachedAliasLookup().all) — store the tx
    // VERBATIM. Forwarding/live-ness is irrelevant remotely; stubbing a
    // tombstoned link would resurrect the deleted payee.
    if (state.payees.has(t.payeeID)) return;
    // Stub branch (Swift:3722): id absent from the ledger altogether —
    // materialize a distantPast row named from the display string
    // verbatim. Fires regardless of whether the text is empty — the real
    // row replaces it via LWW.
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
// its transfer partner. Transfer legs carry mutual transferID pointers
// (BudgetStore.createTransfer: A's transferID is B's id and vice versa),
// so the partner is state.transactions.get(deletedTx.transferID); when it
// exists (and is not the deleted row itself) it is expunged
// unconditionally under the same `at` — no partner-clock gate. An unknown
// target records its tombstone but cascades nothing (its transferID is
// unknowable). Every expunged row first records its spent contribution
// into the expunged-spent ledger.
function applyDelete(state: HouseholdState, id: string, atIso: string): void {
  const cur = state.transactions.get(id);
  if (cur && atIso <= cur.updatedAt) return;
  const deletedTx = cur;
  if (cur) recordExpungedSpent(state, cur);
  state.transactions.delete(id);
  state.txMonth.delete(id);
  recordTombstone(state, id, atIso);
  if (!deletedTx || deletedTx.transferID === undefined) return;
  const partner = state.transactions.get(deletedTx.transferID);
  if (!partner || partner.id === id) return;
  recordExpungedSpent(state, partner);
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

export function loadState(
  db: StateDb,
  householdHash: string,
  key: Uint8Array,
  opts: { fresh?: boolean } = {},
): Promise<HouseholdState> {
  const dbObj = db as object;
  let perDbFlight = inFlight.get(dbObj);
  if (!perDbFlight) {
    perDbFlight = new Map();
    inFlight.set(dbObj, perDbFlight);
  }
  const existing = perDbFlight.get(householdHash);
  if (existing) return existing;
  let promise!: Promise<HouseholdState>;
  promise = loadStateImpl(db, householdHash, key, opts).finally(() => {
    if (perDbFlight.get(householdHash) === promise) perDbFlight.delete(householdHash);
  });
  perDbFlight.set(householdHash, promise);
  return promise;
}

async function loadStateImpl(
  db: StateDb,
  householdHash: string,
  key: Uint8Array,
  opts: { fresh?: boolean } = {},
): Promise<HouseholdState> {
  // opts.fresh is accepted for call-site compatibility but ignored: the
  // watermark cache always re-reads D1 for rows past the stored seq.
  void opts;
  const dbObj = db as object;
  let perDb = stateCache.get(dbObj);
  if (!perDb) {
    perDb = new Map();
    stateCache.set(dbObj, perDb);
  }
  // Get-or-create the cache entry up front: entry.seq is advanced after
  // each successful batch, and ANY throw below deletes the entry so the
  // next load rebuilds fresh from seq 0 (replay-from-scratch is idempotent)
  // instead of trusting a partially-mutated state at a stale watermark.
  let entry = perDb.get(householdHash);
  if (!entry) {
    entry = { state: emptyState(), seq: 0 };
    perDb.set(householdHash, entry);
  }
  const state = entry.state;
  let seq = entry.seq;
  try {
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
    let fetchedCount = 0;
    let fetchedBytes = 0;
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
        fetchedCount += 1;
        fetchedBytes += typeof row.ciphertext === 'string' ? row.ciphertext.length : 0;
        if (fetchedCount > MAX_ENVELOPES || fetchedBytes > MAX_MATERIALIZE_BYTES) {
          throw new HouseholdTooLargeError();
        }
        const rowid = Number(row.rowid);
        if (rowid > seq) seq = rowid;
        let envelopeId = `row:${rowid}`;
        try {
          const parsed: unknown = JSON.parse(row.header);
          const header: Record<string, unknown> =
            typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)
              ? (parsed as Record<string, unknown>)
              : {};
          if (typeof header['id'] === 'string' && header['id'] !== '') {
            envelopeId = header['id'];
          }
          const { payload, authFailed } = openPayloadDetailed(key, row.nonce, row.ciphertext);
          if (authFailed) {
            state.failedEnvelopes.add(envelopeId);
            state.skipped += 1;
            continue;
          }
          // Successful open (payload, or unsupported-schema null) clears
          // any prior auth failure for this envelope id (re-PUT self-heal).
          state.failedEnvelopes.delete(envelopeId);
          if (!payload) {
            state.skipped += 1;
            continue;
          }
          if (header['deleted'] === true) {
            // Header-tombstone conversion (iOS SyncEngine): only a
            // transaction payload becomes a delete (at the canonical
            // header clock, else now — mirroring the Swift Date()
            // fallback); a deleteTransaction payload applies normally;
            // anything else is suppressed whole-envelope.
            if (payload.change.kind === 'transaction') {
              const tx = payload.change.transaction;
              applyDelete(
                state,
                tx.id,
                parseCanonicalIso(header['updatedAt']) ?? new Date().toISOString(),
              );
            } else if (payload.change.kind === 'deleteTransaction') {
              applyPayload(state, payload, parseCanonicalIso(header['updatedAt']) ?? '');
            }
            continue;
          }
          applyPayload(state, payload, parseCanonicalIso(header['updatedAt']) ?? '');
        } catch {
          state.skipped += 1;
        }
      }
      entry.seq = seq;
      if (rows.length < 500) break;
    }
    // Store back only if no existing entry, or the new watermark does not
    // regress behind the existing entry's seq.
    const current = perDb.get(householdHash);
    if (!current || seq >= current.seq) {
      entry.seq = seq;
      perDb.delete(householdHash);
      perDb.set(householdHash, entry);
      while (perDb.size > CACHE_CAP) {
        const oldest = perDb.keys().next().value;
        if (oldest === undefined) break;
        perDb.delete(oldest);
      }
    }
    return state;
  } catch (err) {
    if (perDb.get(householdHash) === entry) perDb.delete(householdHash);
    throw err;
  }
}

// Server-derived spent per category for a budget month (response shaping).
// System rows (opening balances, transfer legs) never count; trashed rows
// (deletedAt set) still do.
export function computeSpent(state: HouseholdState, monthKey: string): Map<string, number> {
  const spent = new Map<string, number>();
  for (const entry of state.expungedSpentByTx.values()) {
    if (entry.monthKey !== monthKey) continue;
    for (const [categoryID, cents] of entry.amounts) {
      spent.set(categoryID, (spent.get(categoryID) ?? 0) + cents);
    }
  }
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
