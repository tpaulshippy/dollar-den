// agentState materializer tests: watermark incremental cache + SQL
// preflight, structureVersion gating, tombstone-mark merge, derived
// income / funds / month descriptors, spent exclusions, the split gate,
// transfer-delete cascade, header-tombstone conversion, failed-envelope
// self-heal + single-flight loads, and deterministic payee synthesis (BudgetStore.swift
// remote-apply semantics). States are built via applyPayload directly and
// via loadState against directly-inserted sealed envelopes.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { DISTANT_PAST_ISO, sealPayload } from '../src/agentPayload.ts';
import {
  HouseholdTooLargeError,
  MAX_ENVELOPES,
  applyPayload,
  computeSpent,
  derivedPlannedIncome,
  emptyState,
  fundCarryover,
  hasUndecryptable,
  isMonthClosed,
  loadState,
} from '../src/agentState.ts';

import { makeEnv } from './helpers.js';

const KEY = Uint8Array.from({ length: 32 }, (_, i) => i);
const ID = n => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const T1 = '2026-01-01T00:00:00.000Z';
const T2 = '2026-01-02T00:00:00.000Z';
const T3 = '2026-01-03T00:00:00.000Z';
const T4 = '2026-01-04T00:00:00.000Z';
const G1 = ID(1);
const G2 = ID(2);
const C1 = ID(11);
const C2 = ID(12);
const C3 = ID(13);
const C4 = ID(14);
const MONTH = '2026-01';

function cat(id, planned = 1000) {
  return { id, name: `cat-${id.slice(-2)}`, planned, spent: 0, carryover: false, isHidden: false };
}

function mkStructure({ updatedAt = T1, groups = null, deletedGroupIDs = [], deletedCategoryIDs = [] } = {}) {
  return {
    groups: groups ?? [{ id: G1, name: 'Everyday', categories: [cat(C1), cat(C2)] }],
    deletedGroupIDs,
    deletedCategoryIDs,
    updatedAt,
  };
}

function mkTx(over = {}) {
  return {
    id: ID(100),
    date: '2026-01-10T00:00:00.000Z',
    payee: '',
    amountCents: 500,
    note: '',
    cleared: true,
    isOpeningBalance: false,
    updatedAt: T1,
    ...over,
  };
}

function apply(state, monthKey, change, envelopeUpdatedAt = '') {
  applyPayload(state, { monthKey, entity: 'test', change }, envelopeUpdatedAt);
}

function applyTx(state, tx, monthKey = MONTH) {
  apply(state, monthKey, { kind: 'transaction', transaction: tx });
}

// Independent reimplementation of DeterministicID.uuid (Models.swift:1107-1132)
// from the spec constants, so the synthesis assertions validate the
// algorithm rather than echoing the implementation.
function detUuid(domain, key) {
  const bytes = new TextEncoder().encode(`${domain}:${key}`);
  const fnv = seed => {
    let h = seed;
    for (const b of bytes) {
      h ^= BigInt(b);
      h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
    }
    return h;
  };
  let lo = fnv(0xcbf29ce484222325n);
  let hi = fnv(0x84222325cbf29ce4n);
  hi = (hi & 0xffffffffffff0fffn) | 0x0000000000004000n;
  lo = (lo & 0x3fffffffffffffffn) | 0x8000000000000000n;
  const hex = v => v.toString(16).padStart(16, '0');
  const raw = `${hex(hi)}${hex(lo)}`;
  return `${raw.slice(0, 8)}-${raw.slice(8, 12)}-${raw.slice(12, 16)}-${raw.slice(16, 20)}-${raw.slice(20)}`;
}

// Directly insert a sealed envelope row (header mirrors envelopeStore.js).
async function insertEnvelope(db, hash, { monthKey, change, updatedAt = T1, deleted = false, tamper = false, headerUpdatedAt, envelopeId } = {}) {
  const sealed = sealPayload(KEY, monthKey, change);
  let ct = sealed.ciphertext;
  if (tamper) ct = (ct[0] === 'A' ? 'B' : 'A') + ct.slice(1);
  const id = envelopeId ?? crypto.randomUUID();
  const header = JSON.stringify({
    v: 2, alg: 'ChaCha20-Poly1305', kid: 'test', householdHash: hash, id,
    entity: 'test', updatedAt: headerUpdatedAt ?? updatedAt, deviceId: 'dev-test', deleted,
  });
  await db.prepare(
    `INSERT INTO e2e_envelopes
       (household_hash, id, updated_at, device_id, deleted, header, nonce, ciphertext)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
  ).bind(hash, id, updatedAt, 'dev-test', deleted ? 1 : 0, header, sealed.nonce, ct).run();
  return id;
}

function account(id, nickname, updatedAt) {
  return {
    id, kind: 'banking', nickname, institutionName: 'Bank',
    startingBalance: 0, offBudget: false, tombstone: false, updatedAt,
  };
}

describe('agentState', () => {
  it('loadState incremental: second load fetches only new rows; tampered ct is a failed envelope once', async () => {
    const env = makeEnv();
    const hash = 'hash-incremental';
    await insertEnvelope(env.DB, hash, {
      monthKey: '', change: { kind: 'account', account: account(ID(201), 'First', T1) },
    });
    const s1 = await loadState(env.DB, hash, KEY);
    assert.equal(s1.accounts.size, 1);
    assert.equal(s1.skipped, 0);
    assert.equal(hasUndecryptable(s1), false);
    assert.equal(s1.failedEnvelopes.size, 0);

    await insertEnvelope(env.DB, hash, {
      monthKey: '', change: { kind: 'account', account: account(ID(202), 'Second', T2) }, updatedAt: T2,
    });
    // opts.fresh is accepted but ignored — the watermark still applies.
    const s2 = await loadState(env.DB, hash, KEY, { fresh: true });
    assert.equal(s2, s1);
    assert.equal(s2.accounts.size, 2);
    assert.ok(s2.accounts.has(ID(202)));

    await insertEnvelope(env.DB, hash, {
      monthKey: '', change: { kind: 'account', account: account(ID(203), 'Bad', T3) },
      updatedAt: T3, tamper: true,
    });
    const s3 = await loadState(env.DB, hash, KEY);
    assert.equal(s3.accounts.size, 2);
    assert.equal(hasUndecryptable(s3), true);
    assert.equal(s3.failedEnvelopes.size, 1);
    assert.equal(s3.skipped, 1);
    // A further load with no new rows does not recount the tampered row.
    const s4 = await loadState(env.DB, hash, KEY);
    assert.equal(hasUndecryptable(s4), true);
    assert.equal(s4.failedEnvelopes.size, 1);
    assert.equal(s4.skipped, 1);
  });

  it('loadState preflight: > MAX_ENVELOPES rows throws HouseholdTooLargeError', async () => {
    const env = makeEnv();
    const hash = 'hash-too-many';
    const stmt = env.DB.prepare(
      `INSERT INTO e2e_envelopes
         (household_hash, id, updated_at, device_id, deleted, header, nonce, ciphertext)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    );
    for (let i = 0; i < MAX_ENVELOPES + 1; i += 1) {
      stmt.bind(hash, `env-${i}`, T1, '', 0, '{}', 'nonce', 'x').run();
    }
    await assert.rejects(loadState(env.DB, hash, KEY), HouseholdTooLargeError);
  });

  it('structure marks merge: per-id max, stale local marks dropped, groups/categories filtered', () => {
    const state = emptyState();
    apply(state, MONTH, {
      kind: 'structure',
      structure: mkStructure({
        updatedAt: T2,
        deletedGroupIDs: [{ id: G2, at: T1 }],
      }),
    });
    let b = state.budgets.get(MONTH);
    assert.equal(b.structureVersion, T2);
    assert.deepEqual(b.structure.deletedGroupIDs, [{ id: G2, at: T1 }]);

    apply(state, MONTH, {
      kind: 'structure',
      structure: mkStructure({
        updatedAt: T3,
        groups: [
          { id: G1, name: 'Everyday', categories: [cat(C1), cat(C2), cat(C3)] },
          { id: G2, name: 'Revived', categories: [cat(C4)] },
        ],
        deletedGroupIDs: [],
        deletedCategoryIDs: [{ id: C2, at: T2 }],
      }),
    });
    b = state.budgets.get(MONTH);
    // G2's local mark (T1) is absent from the T3 payload and older than it,
    // so it drops and the G2 group survives; C2's incoming mark filters it.
    assert.deepEqual(b.structure.groups.map(g => g.id), [G1, G2]);
    assert.deepEqual(b.structure.groups[0].categories.map(c => c.id), [C1, C3]);
    assert.deepEqual(b.structure.deletedGroupIDs, []);
    assert.deepEqual(b.structure.deletedCategoryIDs, [{ id: C2, at: T2 }]);
    assert.equal(b.structureVersion, T3);
  });

  it('plan bumps structureVersion to envelope time and gates older structures; dropped plans counted', () => {
    const state = emptyState();
    apply(state, MONTH, { kind: 'structure', structure: mkStructure({ updatedAt: T1 }) });
    apply(state, MONTH, { kind: 'plan', categoryID: C1, cents: 777 }, T2);
    let b = state.budgets.get(MONTH);
    assert.equal(b.structure.groups[0].categories[0].planned, 777);
    assert.equal(b.structureVersion, T2);

    // Structure payload older than the plan's envelope stamp: rejected.
    apply(state, MONTH, {
      kind: 'structure',
      structure: mkStructure({ updatedAt: T1, groups: [{ id: G1, name: 'Everyday', categories: [cat(C1, 111)] }] }),
    });
    b = state.budgets.get(MONTH);
    assert.equal(b.structure.groups[0].categories[0].planned, 777);
    assert.equal(b.structureVersion, T2);

    // Newer structure adopts.
    apply(state, MONTH, {
      kind: 'structure',
      structure: mkStructure({ updatedAt: T3, groups: [{ id: G1, name: 'Everyday', categories: [cat(C1, 222)] }] }),
    });
    b = state.budgets.get(MONTH);
    assert.equal(b.structure.groups[0].categories[0].planned, 222);
    assert.equal(b.structureVersion, T3);

    // Plan for an unknown category drops (and does not bump the clock).
    apply(state, MONTH, { kind: 'plan', categoryID: ID(999), cents: 5 }, T4);
    assert.equal(state.droppedPlans, 1);
    assert.equal(state.budgets.get(MONTH).structureVersion, T3);
  });

  it('income scalar, derived expectations, off-month expectation rejected, empty-month kinds skipped', () => {
    const state = emptyState();
    apply(state, '', { kind: 'income', cents: 5 });
    assert.equal(state.budgets.size, 0);

    apply(state, MONTH, { kind: 'income', cents: 1000 });
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 1000);

    const exp = (id, amount, held, tombstone, updatedAt, monthKey = MONTH) => ({
      kind: 'incomeExpectation',
      expectation: {
        id, incomeCategoryID: C1, monthKey, name: 'Paycheck',
        expectedAmount: amount, heldForNextMonth: held, tombstone, updatedAt,
      },
    });
    apply(state, MONTH, exp(ID(301), 700, false, false, T1));
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 700);
    apply(state, MONTH, exp(ID(302), 300, true, false, T1));
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 700);
    // Tombstone the live row: only the held row remains live -> derives 0.
    apply(state, MONTH, exp(ID(301), 700, false, true, T2));
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 0);
    // Row month must equal payload month.
    apply(state, MONTH, exp(ID(303), 999, false, false, T3, '2026-02'));
    assert.equal(state.expectations.has(ID(303)), false);
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 0);

    // All rows tombstoned: ANY row for the month means derived (0), not scalar.
    apply(state, MONTH, exp(ID(302), 300, true, true, T4));
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 0);

    // Blank-name / non-positive expectations rejected before LWW: a newer
    // blank row neither stores nor overwrites the tombstoned row's clock.
    const badExp = (id, name, amount, updatedAt) => ({
      kind: 'incomeExpectation',
      expectation: {
        id, incomeCategoryID: C1, monthKey: MONTH, name,
        expectedAmount: amount, heldForNextMonth: false, tombstone: false, updatedAt,
      },
    });
    apply(state, MONTH, badExp(ID(301), '   ', 777, '2026-01-05T00:00:00.000Z'));
    assert.equal(state.expectations.get(ID(301)).name, 'Paycheck');
    assert.equal(state.expectations.get(ID(301)).tombstone, true);
    apply(state, MONTH, badExp(ID(304), 'Paycheck', 0, T4));
    assert.equal(state.expectations.has(ID(304)), false);
    apply(state, MONTH, badExp(ID(305), 'Paycheck', -50, T4));
    assert.equal(state.expectations.has(ID(305)), false);
    assert.equal(derivedPlannedIncome(state, MONTH, 1000), 0);
  });

  it('fund LWW + sticky per-month carryover, month descriptor LWW with closed-wins-on-tie', () => {
    const state = emptyState();
    const fund = (isFund, tombstone, updatedAt, id = C1) => ({
      kind: 'fund',
      fund: { id, isFund, isFavorite: false, tombstone, updatedAt },
    });
    apply(state, MONTH, fund(true, false, T2));
    assert.equal(fundCarryover(state, MONTH, C1), true);
    assert.equal(fundCarryover(state, MONTH, ID(404)), false);
    // Per-month scoping: a January fund does not carry into February.
    assert.equal(fundCarryover(state, '2026-02', C1), false);
    apply(state, MONTH, fund(false, false, T1)); // older loses
    assert.equal(fundCarryover(state, MONTH, C1), true);
    apply(state, MONTH, fund(true, true, T3)); // newer tombstone: sticky set never clears
    assert.equal(fundCarryover(state, MONTH, C1), true);
    apply(state, MONTH, fund(false, false, T4)); // unmake: still sticky
    assert.equal(fundCarryover(state, MONTH, C1), true);
    // The stored row itself is per-month keyed, not shared across months.
    assert.equal(state.funds.has(`${MONTH}:${C1}`), true);
    assert.equal(state.funds.has(C1), false);
    apply(state, '2026-02', fund(true, false, T2));
    assert.equal(fundCarryover(state, '2026-02', C1), true);

    const month = (s, updatedAt) => ({
      kind: 'month',
      month: { monthKey: MONTH, state: s, createdAt: T1, updatedAt },
    });
    apply(state, '', month('open', T2));
    assert.equal(isMonthClosed(state, MONTH), false);
    apply(state, '', month('closed', T2)); // tie: closed wins
    assert.equal(isMonthClosed(state, MONTH), true);
    apply(state, '', month('open', T2)); // tie: open loses to closed
    assert.equal(isMonthClosed(state, MONTH), true);
    apply(state, '', month('open', T3)); // strictly newer reopens
    assert.equal(isMonthClosed(state, MONTH), false);
  });

  it('spent excludes opening balances and transfer legs (incl. splits); trashed rows still count', () => {
    const state = emptyState();
    applyTx(state, mkTx({ id: ID(401), categoryID: C1, amountCents: 500 }));
    applyTx(state, mkTx({ id: ID(402), categoryID: C1, amountCents: 700, isOpeningBalance: true }));
    applyTx(state, mkTx({ id: ID(403), categoryID: C1, amountCents: 900, transferID: ID(900) }));
    applyTx(state, mkTx({
      id: ID(404), categoryID: C1, amountCents: 300,
      splits: [
        { id: ID(941), categoryID: C1, amountCents: 100, note: '' },
        { id: ID(942), categoryID: C2, amountCents: 200, note: '' },
      ],
    }));
    applyTx(state, mkTx({ id: ID(405), categoryID: C1, amountCents: 50, deletedAt: T1 }));
    const spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 650); // 500 + split 100 + trashed 50
    assert.equal(spent.get(C2), 200);
  });

  it('split gate: malformed splits never materialize; valid splits clear categoryID', () => {
    const state = emptyState();
    applyTx(state, mkTx({
      id: ID(501), amountCents: 500,
      splits: [
        { id: ID(951), categoryID: C1, amountCents: 100, note: '' },
        { id: ID(952), categoryID: C1, amountCents: 100, note: '' },
      ],
    }));
    assert.equal(state.transactions.has(ID(501)), false);

    const splitTx = mkTx({
      id: ID(502), amountCents: 300, categoryID: C2,
      splits: [{ id: ID(953), categoryID: C1, amountCents: 300, note: '' }],
    });
    applyTx(state, splitTx);
    assert.equal(state.transactions.has(ID(502)), true);
    assert.equal(state.transactions.get(ID(502)).categoryID, undefined);

    applyTx(state, mkTx({
      id: ID(503), amountCents: 300, transferID: ID(901),
      splits: [{ id: ID(954), categoryID: C1, amountCents: 300, note: '' }],
    }));
    assert.equal(state.transactions.has(ID(503)), false);
  });

  it('deleteTransaction cascades via mutual transferID pointers (unconditional) and records both tombstones', () => {
    const state = emptyState();
    // Mutual pointers per BudgetStore.createTransfer: A's transferID is
    // B's id and vice versa (no shared transfer-pair id).
    applyTx(state, mkTx({ id: ID(601), amountCents: -1000, transferID: ID(602) }));
    applyTx(state, mkTx({ id: ID(602), amountCents: 1000, transferID: ID(601), updatedAt: T1 }));
    apply(state, MONTH, { kind: 'deleteTransaction', id: ID(601), at: T3 });
    assert.equal(state.transactions.has(ID(601)), false);
    assert.equal(state.transactions.has(ID(602)), false);
    assert.equal(state.txTombstones.get(ID(601)), T3);
    assert.equal(state.txTombstones.get(ID(602)), T3);
    // Re-PUT pair regression: neither leg resurrects at its old clock —
    // deleting A leaves B gone even when B is replayed from the wire.
    applyTx(state, mkTx({ id: ID(601), amountCents: -1000, transferID: ID(602), updatedAt: T1 }));
    applyTx(state, mkTx({ id: ID(602), amountCents: 1000, transferID: ID(601), updatedAt: T1 }));
    assert.equal(state.transactions.has(ID(601)), false);
    assert.equal(state.transactions.has(ID(602)), false);
    // Unknown target: tombstone recorded, no cascade, no throw.
    apply(state, MONTH, { kind: 'deleteTransaction', id: ID(699), at: T3 });
    assert.equal(state.txTombstones.get(ID(699)), T3);

    // No partner-clock gate: a partner NEWER than the delete clock still
    // cascades when the deleted leg's own clock is beaten.
    const s2 = emptyState();
    applyTx(s2, mkTx({ id: ID(611), amountCents: -1000, transferID: ID(612), updatedAt: T1 }));
    applyTx(s2, mkTx({ id: ID(612), amountCents: 1000, transferID: ID(611), updatedAt: T4 }));
    apply(s2, MONTH, { kind: 'deleteTransaction', id: ID(611), at: T3 });
    assert.equal(s2.transactions.has(ID(611)), false);
    assert.equal(s2.transactions.has(ID(612)), false);
    assert.equal(s2.txTombstones.get(ID(612)), T3);
  });

  it('payee synthesis: deterministic id + exact alias for a nil payeeID; case-insensitive alias hit reuses the row', () => {
    const state = emptyState();
    const expectedID = detUuid('payee', 'coffee');
    applyTx(state, mkTx({ id: ID(701), payee: 'Coffee', amountCents: 1200 }));
    const stored = state.transactions.get(ID(701));
    assert.equal(stored.payeeID, expectedID);
    assert.equal(stored.payee, 'Coffee');
    assert.equal(stored.importedName, 'Coffee');
    const payee = state.payees.get(expectedID);
    assert.equal(payee.name, 'Coffee');
    assert.equal(payee.updatedAt, DISTANT_PAST_ISO);
    const alias = [...state.aliases.values()].find(a => a.pattern === 'Coffee');
    assert.ok(alias);
    assert.equal(alias.payeeID, expectedID);
    assert.equal(alias.match, 'exact');
    assert.equal(alias.position, 0);
    assert.equal(alias.id, detUuid('payee-alias', `${expectedID.toUpperCase()}:exact`));
    assert.equal(alias.updatedAt, DISTANT_PAST_ISO);

    // Same text, different case: exact alias (case-insensitive) resolves to
    // the canonical row; no new payee is minted.
    applyTx(state, mkTx({ id: ID(702), payee: 'coffee', amountCents: 300 }));
    const stored2 = state.transactions.get(ID(702));
    assert.equal(stored2.payeeID, expectedID);
    assert.equal(stored2.payee, 'Coffee');
    assert.equal(stored2.importedName, 'coffee');
    assert.equal(state.payees.size, 1);

    // Stability: a fresh state mints the identical id (no sync traffic needed).
    const fresh = emptyState();
    applyTx(fresh, mkTx({ id: ID(703), payee: 'Coffee' }));
    assert.equal(fresh.transactions.get(ID(703)).payeeID, expectedID);
  });

  it('payee synthesis: unknown payeeID stubs a distantPast row; known links store as-is; system rows skip', () => {
    const state = emptyState();
    const unknownID = ID(800);
    applyTx(state, mkTx({ id: ID(801), payee: 'Mystery', payeeID: unknownID }));
    const stub = state.payees.get(unknownID);
    assert.ok(stub);
    assert.equal(stub.name, 'Mystery');
    assert.equal(stub.updatedAt, DISTANT_PAST_ISO);
    assert.equal(state.transactions.get(ID(801)).importedName, undefined);

    // The real row LWW-wins over the stub.
    apply(state, '', {
      kind: 'payee',
      payee: { id: unknownID, name: 'Mystery Co', favorite: false, tombstone: false, updatedAt: T2 },
    });
    assert.equal(state.payees.get(unknownID).name, 'Mystery Co');

    // Remote-apply semantics (BudgetStore.swift:3717-3726): a known link is
    // stored verbatim — no re-resolution, no importedName rewrite.
    applyTx(state, mkTx({ id: ID(802), payee: 'Different Text', payeeID: unknownID, updatedAt: T3 }));
    const stored2 = state.transactions.get(ID(802));
    assert.equal(stored2.payeeID, unknownID);
    assert.equal(stored2.payee, 'Different Text');
    assert.equal(stored2.importedName, undefined);

    // System rows never synthesize (preparePayeeLink guard, Swift:1738).
    applyTx(state, mkTx({ id: ID(803), payee: 'Opening', payeeID: ID(804), isOpeningBalance: true }));
    assert.equal(state.payees.has(ID(804)), false);
  });

  it('loadState header tombstones: tx converts to delete (canonical header clock, else now fallback), non-tx suppressed, deleteTransaction applies', async () => {
    const env = makeEnv();
    const hash = 'hash-header';
    const txA = mkTx({ id: ID(901), updatedAt: T1 });
    const txB = mkTx({ id: ID(902), updatedAt: T1 });
    await insertEnvelope(env.DB, hash, { monthKey: MONTH, change: { kind: 'transaction', transaction: txA } });
    await insertEnvelope(env.DB, hash, { monthKey: MONTH, change: { kind: 'transaction', transaction: txB } });
    let state = await loadState(env.DB, hash, KEY);
    assert.equal(state.transactions.size, 2);

    // Header-deleted tx envelope with a malformed header clock: falls back
    // to now (Swift Date() fallback), NOT the transaction's own updatedAt.
    const before = new Date().toISOString();
    await insertEnvelope(env.DB, hash, {
      monthKey: MONTH,
      change: { kind: 'transaction', transaction: mkTx({ id: ID(901), updatedAt: T2 }) },
      updatedAt: T3, deleted: true, headerUpdatedAt: 'not-a-date',
    });
    state = await loadState(env.DB, hash, KEY);
    assert.equal(state.transactions.has(ID(901)), false);
    const tomb = state.txTombstones.get(ID(901));
    assert.ok(tomb >= before && tomb > T2, `expected now-fallback tombstone, got ${tomb}`);
    assert.equal(state.transactions.has(ID(902)), true);

    // Header-deleted non-tx/non-deleteTransaction envelopes suppress whole.
    await insertEnvelope(env.DB, hash, {
      monthKey: '', change: { kind: 'account', account: account(ID(903), 'Ghost', T3) },
      updatedAt: T3, deleted: true,
    });
    state = await loadState(env.DB, hash, KEY);
    assert.equal(state.accounts.has(ID(903)), false);

    // Header-deleted deleteTransaction payload applies normally.
    await insertEnvelope(env.DB, hash, {
      monthKey: MONTH, change: { kind: 'deleteTransaction', id: ID(902), at: T4 },
      updatedAt: T4, deleted: true,
    });
    state = await loadState(env.DB, hash, KEY);
    assert.equal(state.transactions.has(ID(902)), false);
    assert.equal(state.txTombstones.get(ID(902)), T4);
  });

  it('loadState single-flight: concurrent loads share one execution (cover moves planned once)', async () => {
    const env = makeEnv();
    const hash = 'hash-concurrent';
    await insertEnvelope(env.DB, hash, {
      monthKey: MONTH,
      change: {
        kind: 'structure',
        structure: mkStructure({
          updatedAt: T1,
          groups: [{ id: G1, name: 'Everyday', categories: [cat(C1, 1000), cat(C2, 0)] }],
        }),
      },
    });
    await insertEnvelope(env.DB, hash, {
      monthKey: MONTH,
      change: { kind: 'transaction', transaction: mkTx({ id: ID(1001), categoryID: C2, amountCents: 500 }) },
    });
    const seeded = await loadState(env.DB, hash, KEY);
    assert.equal(seeded.budgets.get(MONTH).structure.groups[0].categories[1].planned, 0);

    await insertEnvelope(env.DB, hash, {
      monthKey: MONTH,
      change: { kind: 'cover', from: C1, to: C2, cents: 300 },
      updatedAt: T2,
    });
    const [a, b] = await Promise.all([
      loadState(env.DB, hash, KEY),
      loadState(env.DB, hash, KEY),
    ]);
    assert.equal(a, b);
    const cats = a.budgets.get(MONTH).structure.groups[0].categories;
    // Moved exactly once (300): a double-apply would move 300+200=500.
    assert.equal(cats.find(c => c.id === C1).planned, 700);
    assert.equal(cats.find(c => c.id === C2).planned, 300);
  });

  it('loadState failed envelopes self-heal on re-PUT of the same envelope id', async () => {
    const env = makeEnv();
    const hash = 'hash-self-heal';
    const envelopeId = 'failed-env-1';
    await insertEnvelope(env.DB, hash, {
      monthKey: '',
      change: { kind: 'account', account: account(ID(1101), 'Bad', T1) },
      tamper: true, envelopeId,
    });
    let state = await loadState(env.DB, hash, KEY);
    assert.equal(hasUndecryptable(state), true);
    assert.equal(state.failedEnvelopes.has(envelopeId), true);
    assert.equal(state.accounts.size, 0);

    // Simulate a re-PUT: delete the garbage row and insert a valid
    // ciphertext under the same envelope id. A sentinel row inserted first
    // keeps the table's max rowid above the watermark, so the re-PUT lands
    // at a new rowid past seq (a lone delete+insert into an empty table
    // would reuse rowid 1 in SQLite).
    await insertEnvelope(env.DB, hash, {
      monthKey: '',
      change: { kind: 'account', account: account(ID(1102), 'Sentinel', T2) },
      updatedAt: T2,
    });
    await env.DB.prepare('DELETE FROM e2e_envelopes WHERE household_hash = ? AND id = ?')
      .bind(hash, envelopeId).run();
    await insertEnvelope(env.DB, hash, {
      monthKey: '',
      change: { kind: 'account', account: account(ID(1101), 'Healed', T2) },
      updatedAt: T2, envelopeId,
    });
    state = await loadState(env.DB, hash, KEY);
    assert.equal(hasUndecryptable(state), false);
    assert.equal(state.failedEnvelopes.size, 0);
    assert.equal(state.accounts.get(ID(1101)).nickname, 'Healed');
    assert.equal(state.accounts.get(ID(1102)).nickname, 'Sentinel');
  });

  it('loadState in-loop cap: fetched count beyond MAX_ENVELOPES throws even if preflight passes', async () => {
    const rows = Array.from({ length: MAX_ENVELOPES + 1 }, (_, i) => ({
      rowid: i + 1, header: '{}', nonce: '', ciphertext: 'x',
    }));
    const mockDb = {
      prepare() {
        return {
          bind() {
            return {
              all: () => ({ results: rows }),
              first: () => ({ n: 0, bytes: 0 }),
            };
          },
        };
      },
    };
    await assert.rejects(loadState(mockDb, 'hash-loopcap', KEY), HouseholdTooLargeError);
  });

  it('expunged spent persists after delete; resurrection does not double-count', () => {
    const state = emptyState();
    applyTx(state, mkTx({ id: ID(1201), categoryID: C1, amountCents: 500 }));
    applyTx(state, mkTx({
      id: ID(1202), amountCents: 300,
      splits: [
        { id: ID(1211), categoryID: C1, amountCents: 100, note: '' },
        { id: ID(1212), categoryID: C2, amountCents: 200, note: '' },
      ],
    }));
    let spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 600);
    assert.equal(spent.get(C2), 200);

    apply(state, MONTH, { kind: 'deleteTransaction', id: ID(1201), at: T2 });
    assert.equal(state.transactions.has(ID(1201)), false);
    spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 600); // expunged 500 still counts

    apply(state, MONTH, { kind: 'deleteTransaction', id: ID(1202), at: T2 });
    spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 600); // split ledger fans out per child
    assert.equal(spent.get(C2), 200);

    // Resurrection (newer than the tombstone): ledger entry for that tx is
    // dropped, live row counts once — 500 + split-ledger 100, not 1100.
    applyTx(state, mkTx({ id: ID(1201), categoryID: C1, amountCents: 500, updatedAt: T3 }));
    assert.equal(state.transactions.has(ID(1201)), true);
    spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 600);

    // Plain REPLACE of the live row: old amount drops out of the live sum.
    applyTx(state, mkTx({ id: ID(1201), categoryID: C1, amountCents: 650, updatedAt: T4 }));
    spent = computeSpent(state, MONTH);
    assert.equal(spent.get(C1), 750);

    // System rows record no expunged spent.
    applyTx(state, mkTx({ id: ID(1203), categoryID: C1, amountCents: 999, isOpeningBalance: true }));
    apply(state, MONTH, { kind: 'deleteTransaction', id: ID(1203), at: T4 });
    assert.equal(state.expungedSpentByTx.has(ID(1203)), false);
    assert.equal(computeSpent(state, MONTH).get(C1), 750);
  });

  it('closed-month parking: month-scoped ops park while closed and replay on reopen (deferred queue)', () => {
    const state = emptyState();
    const monthDesc = (s, updatedAt) => ({
      kind: 'month',
      month: { monthKey: MONTH, state: s, createdAt: T1, updatedAt },
    });
    apply(state, '', monthDesc('closed', T2));
    assert.equal(isMonthClosed(state, MONTH), true);

    // Household kinds are unaffected by the parking.
    apply(state, '', { kind: 'account', account: account(ID(1302), 'Still Here', T2) });
    assert.equal(state.accounts.has(ID(1302)), true);

    // Month-scoped ops park entirely.
    applyTx(state, mkTx({ id: ID(1301), categoryID: C1, amountCents: 500 }));
    assert.equal(state.transactions.has(ID(1301)), false);
    apply(state, MONTH, { kind: 'income', cents: 9999 });
    assert.equal(state.budgets.has(MONTH), false);

    // Reopen: the deferred queue replays in seq order (iOS replayDeferred).
    apply(state, '', monthDesc('open', T3));
    assert.equal(isMonthClosed(state, MONTH), false);
    assert.equal(state.transactions.has(ID(1301)), true);
    assert.equal(state.budgets.get(MONTH).plannedIncome, 9999);
    assert.equal(derivedPlannedIncome(state, MONTH, state.budgets.get(MONTH).plannedIncome), 9999);
    assert.equal(state.deferred.has(MONTH), false);
  });

  it('payee synthesis: known/forwarded links store the tx verbatim (whitespace preserved, cycles never stub)', () => {
    const state = emptyState();
    const applyPayee = (payee) => apply(state, '', { kind: 'payee', payee });
    applyPayee({ id: ID(1401), name: 'Coffee', favorite: false, tombstone: false, updatedAt: T1 });
    applyTx(state, mkTx({ id: ID(1402), payeeID: ID(1401), payee: '  Coffee  ', amountCents: 100, updatedAt: T2 }));
    let stored = state.transactions.get(ID(1402));
    assert.equal(stored.payee, '  Coffee  ');
    assert.equal(stored.payeeID, ID(1401));
    assert.equal(stored.importedName, undefined);

    // Forwarded (mergedInto a live winner): verbatim, and the tombstoned
    // anchor row is not stub-overwritten.
    applyPayee({ id: ID(1403), name: 'Merged Co', favorite: false, tombstone: false, updatedAt: T1 });
    applyPayee({ id: ID(1404), name: 'Old Co', favorite: false, tombstone: true, mergedInto: ID(1403), updatedAt: T2 });
    applyTx(state, mkTx({ id: ID(1405), payeeID: ID(1404), payee: '  Anything  ', amountCents: 100, updatedAt: T3 }));
    stored = state.transactions.get(ID(1405));
    assert.equal(stored.payee, '  Anything  ');
    assert.equal(stored.payeeID, ID(1404));
    assert.equal(state.payees.get(ID(1404)).tombstone, true);

    // Plain tombstone (no mergedInto): presence in the ledger is enough —
    // the stub branch must NOT resurrect the deleted payee.
    applyPayee({ id: ID(1409), name: 'Deleted Co', favorite: false, tombstone: true, updatedAt: T2 });
    applyTx(state, mkTx({ id: ID(1410), payeeID: ID(1409), payee: 'Deleted Co', amountCents: 100, updatedAt: T3 }));
    assert.equal(state.payees.get(ID(1409)).tombstone, true);
    assert.equal(state.payees.get(ID(1409)).updatedAt, T2);
    assert.equal(state.transactions.get(ID(1410)).payeeID, ID(1409));

    // Forwarding cycle: returns the anchor row — verbatim, no stub.
    applyPayee({ id: ID(1406), name: 'Loop A', favorite: false, tombstone: true, mergedInto: ID(1407), updatedAt: T2 });
    applyPayee({ id: ID(1407), name: 'Loop B', favorite: false, tombstone: true, mergedInto: ID(1406), updatedAt: T2 });
    applyTx(state, mkTx({ id: ID(1408), payeeID: ID(1406), payee: 'Loopy', amountCents: 100, updatedAt: T3 }));
    stored = state.transactions.get(ID(1408));
    assert.equal(stored.payee, 'Loopy');
    assert.equal(state.payees.get(ID(1406)).tombstone, true);
  });

  it('alias resolution: exact aliases win in Map insertion order (no alias-id tie-break)', () => {
    const state = emptyState();
    const applyPayee = (payee) => apply(state, '', { kind: 'payee', payee });
    applyPayee({ id: ID(1501), name: 'One', favorite: false, tombstone: false, updatedAt: T1 });
    applyPayee({ id: ID(1502), name: 'Two', favorite: false, tombstone: false, updatedAt: T1 });
    const applyAlias = (alias) => apply(state, '', { kind: 'payeeAlias', alias });
    // Inserted first but with the larger alias id: insertion order wins.
    applyAlias({ id: ID(1599), payeeID: ID(1501), pattern: 'SHOP', match: 'exact', position: 0, tombstone: false, updatedAt: T1 });
    applyAlias({ id: ID(1500), payeeID: ID(1502), pattern: 'shop', match: 'exact', position: 0, tombstone: false, updatedAt: T1 });
    applyTx(state, mkTx({ id: ID(1503), payee: 'Shop', amountCents: 100 }));
    const stored = state.transactions.get(ID(1503));
    assert.equal(stored.payeeID, ID(1501));
    assert.equal(stored.payee, 'One');
  });
});
