// Household state materialization for the agent REST API.
//
// Pulls the household's opaque envelopes, decrypts them in memory with the
// presented syncCode (never persisted, never logged), and replays the
// Phase-1 changes in rowid (server seq) order, mirroring the iOS appliers
// in BudgetStore.applyOneInMemory as closely as a seq-ordered replay can:
//
// - account / payee / payee-alias: strictly-newer row `updatedAt` wins by
//   id (ties keep the stored row; payee/alias distantPast tie-break =
//   lexicographically smaller name/pattern, as on iOS).
// - transaction: strictly-newer wins; a recorded tombstone >= tx.updatedAt
//   rejects it. deleteTransaction expunges rows with `at` newer than the
//   row's updatedAt and records the tombstone either way.
// - structure: adopted only when its `updatedAt` beats the stored
//   structure clock; tombstone marks strip groups/categories. `planned`
//   for a category is then aged by plan/cover ops in seq order (iOS plan
//   has no row clock of its own; arrival order decides).
// - income: absolute set, arrival order.
// - cover: clamped like iOS (min of cents, source remaining, target hole)
//   using server-derived `spent`.
//
// An in-isolate cache (WeakMap keyed by the DB binding, 15s TTL) absorbs
// repeated reads; it is ephemeral runtime state only — never D1 — and is
// bypassed/invalidated on agent writes (iOS writes made through
// PUT /sync/:hash may be served stale for up to the TTL; write paths
// always re-read fresh before stamping LWW clocks).

import {
  type Account,
  type MonthStructure,
  type Payee,
  type PayeeAlias,
  type Transaction,
  type V2Payload,
  openPayload,
} from './agentPayload.ts';

export interface BudgetState {
  monthKey: string;
  plannedIncome: number;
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
  skipped: number; // envelopes that failed to open/decode (never logged)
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
    skipped: 0,
  };
}

// Max envelopes decrypted per materialization. Pure-TS ChaCha20-Poly1305
// on the Workers free tier bounds what a single request can do; a household
// past this cap gets an explicit 413 instead of a silent partial state.
export const MAX_ENVELOPES = 5000;

const CACHE_TTL_MS = 15_000;
const stateCache = new WeakMap<object, Map<string, { at: number; state: HouseholdState }>>();

export function invalidateStateCache(db: object, householdHash: string): void {
  stateCache.get(db)?.delete(householdHash);
}

function budgetFor(state: HouseholdState, monthKey: string): BudgetState {
  let b = state.budgets.get(monthKey);
  if (!b) {
    b = { monthKey, plannedIncome: 0, structure: null };
    state.budgets.set(monthKey, b);
  }
  return b;
}

function spentOf(state: HouseholdState, monthKey: string, categoryID: string): number {
  let total = 0;
  for (const [id, t] of state.transactions) {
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

// Applies one decoded payload. `headerDeletedAt` mirrors the iOS engine
// conversion: a header-tombstoned envelope carrying a transaction payload
// becomes a deleteTransaction at the envelope updatedAt.
export function applyPayload(
  state: HouseholdState,
  payload: V2Payload,
  headerDeletedAt: string | null,
): void {
  const { monthKey, change } = payload;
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
          isDistantPast(change.payee.updatedAt) &&
          isDistantPast(cur.updatedAt) &&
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
          isDistantPast(change.alias.updatedAt) &&
          isDistantPast(cur.updatedAt) &&
          change.alias.pattern < cur.pattern)
      ) {
        state.aliases.set(change.alias.id, change.alias);
      }
      return;
    }
    case 'income': {
      if (monthKey === '') return;
      budgetFor(state, monthKey).plannedIncome = change.cents;
      return;
    }
    case 'plan': {
      if (monthKey === '') return;
      const b = budgetFor(state, monthKey);
      const cat = findCategory(b, change.categoryID);
      if (cat) cat.planned = change.cents;
      return;
    }
    case 'cover': {
      if (monthKey === '' || change.from === change.to || change.cents <= 0) return;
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
      return;
    }
    case 'structure': {
      if (monthKey === '') return;
      const b = budgetFor(state, monthKey);
      const curClock = b.structure?.updatedAt ?? '';
      if (change.structure.updatedAt > curClock) {
        // Preserve locally aged `planned` values is NOT what iOS does on
        // adopt (sender's planned wins); adopt sender groups verbatim,
        // minus tombstoned groups/categories from this payload.
        const deadGroups = new Set(change.structure.deletedGroupIDs.map(m => m.id));
        const deadCats = new Set(change.structure.deletedCategoryIDs.map(m => m.id));
        const groups = change.structure.groups
          .filter(g => !deadGroups.has(g.id))
          .map(g => ({
            ...g,
            categories: g.categories.filter(c => !deadCats.has(c.id)),
          }));
        b.structure = { ...change.structure, groups };
      }
      return;
    }
    case 'transaction': {
      const t = change.transaction;
      const tomb = state.txTombstones.get(t.id);
      if (tomb !== undefined && tomb >= t.updatedAt) return;
      const cur = state.transactions.get(t.id);
      if (!cur || t.updatedAt > cur.updatedAt) {
        state.transactions.set(t.id, t);
        state.txMonth.set(t.id, monthKey !== '' ? monthKey : monthOfDate(t.date));
        state.txTombstones.delete(t.id);
      }
      return;
    }
    case 'deleteTransaction': {
      applyDelete(state, change.id, change.at);
      return;
    }
  }
  // Header-tombstone conversion (iOS SyncEngine): handled by caller passing
  // a synthesized deleteTransaction payload; see loadState.
  void headerDeletedAt;
}

function isDistantPast(iso: string): boolean {
  return iso <= '2001-01-02T00:00:00.000Z';
}

function applyDelete(state: HouseholdState, id: string, atIso: string): void {
  const cur = state.transactions.get(id);
  if (cur && atIso <= cur.updatedAt) return;
  state.transactions.delete(id);
  state.txMonth.delete(id);
  const prev = state.txTombstones.get(id);
  if (prev === undefined || atIso > prev) state.txTombstones.set(id, atIso);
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

export async function loadState(
  db: {
    prepare(sql: string): {
      bind(...p: unknown[]): {
        all(): Promise<{ results: EnvelopeRow[] }>;
      };
    };
  },
  householdHash: string,
  key: Uint8Array,
  opts: { fresh?: boolean } = {},
): Promise<HouseholdState> {
  const cache = stateCache.get(db as object);
  if (!opts.fresh && cache) {
    const hit = cache.get(householdHash);
    if (hit && Date.now() - hit.at < CACHE_TTL_MS) return hit.state;
  }
  const state = emptyState();
  let after = 0;
  let total = 0;
  for (;;) {
    const { results } = await db
      .prepare(
        `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
         WHERE household_hash = ? AND rowid > ? ORDER BY rowid ASC LIMIT ?`,
      )
      .bind(householdHash, after, 1000)
      .all();
    const rows = results ?? [];
    if (rows.length === 0) break;
    total += rows.length;
    if (total > MAX_ENVELOPES) throw new HouseholdTooLargeError();
    for (const row of rows) {
      after = Number(row.rowid);
      let header: Record<string, unknown> = {};
      try {
        header = JSON.parse(row.header) as Record<string, unknown>;
      } catch {
        state.skipped += 1;
        continue;
      }
      const payload = openPayload(key, row.nonce, row.ciphertext);
      if (!payload) {
        state.skipped += 1;
        continue;
      }
      if (header['deleted'] === true && payload.change.kind === 'transaction') {
        const at = typeof header['updatedAt'] === 'string' ? header['updatedAt'] : payload.change.transaction.updatedAt;
        applyDelete(state, payload.change.transaction.id, at);
        continue;
      }
      applyPayload(state, payload, null);
    }
    if (rows.length < 1000) break;
  }
  let perDb = stateCache.get(db as object);
  if (!perDb) {
    perDb = new Map();
    stateCache.set(db as object, perDb);
  }
  perDb.set(householdHash, { at: Date.now(), state });
  return state;
}

// Server-derived spent per category for a budget month (response shaping).
export function computeSpent(state: HouseholdState, monthKey: string): Map<string, number> {
  const spent = new Map<string, number>();
  for (const [id, t] of state.transactions) {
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
