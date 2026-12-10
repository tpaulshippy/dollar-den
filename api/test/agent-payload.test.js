// agentPayload codec tests: Swift-shaped sealed JSON fixtures -> REST shape.
// Dates are swift-date numbers (seconds since 2001-01-01), UUIDs uppercase,
// optional fields omitted — exactly as the iOS Codable encoders emit them.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { chachaPolyDecrypt, chachaPolyEncrypt, decodeB64Strict, encodeB64 } from '../src/agentCrypto.ts';
import {
  CHANGE_ENTITY,
  DISTANT_PAST_ISO,
  decodeAccount,
  decodeCategory,
  decodeChange,
  decodeFundState,
  decodeGroup,
  decodeIncomeExpectation,
  decodeMonthDescriptor,
  decodePayee,
  decodePayeeAlias,
  decodePayload,
  decodeStructure,
  decodeTransaction,
  encodeChange,
  graphemeFirst,
  normalizeColorHex,
  openPayload,
  openPayloadDetailed,
  parseCanonicalIso,
  parseIsoDate,
  sealPayload,
  splitsValid,
  swiftDate,
  swiftDateToIso,
} from '../src/agentPayload.ts';

const sw = iso => Date.parse(iso) / 1000 - 978307200;
const low = u => u.toLowerCase();

const ACC = 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA';
const CAT1 = '11111111-1111-4111-8111-111111111111';
const CAT2 = '22222222-2222-4222-8222-222222222222';
const GROUP1 = '33333333-3333-4333-8333-333333333333';
const GROUP_OLD = '44444444-4444-4444-8444-444444444444';
const TX1 = '55555555-5555-4555-8555-555555555555';
const SPLIT1 = '66666666-6666-4666-8666-666666666666';
const SPLIT2 = '77777777-7777-4777-8777-777777777777';
const PAYEE1 = '88888888-8888-4888-8888-888888888888';
const ALIAS1 = '99999999-9999-4999-8999-999999999999';
const EXP1 = 'BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB';
const SCHED1 = 'CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC';
const GROUPING1 = 'DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD';
const FUND_CAT = 'EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE';

const AT = '2026-01-15T12:00:00.000Z';
const AT_SW = sw(AT);

function goldTx(extra = {}) {
  return {
    id: TX1,
    date: AT_SW,
    payee: 'Grocer',
    categoryID: null, // split parent carries no category (null = absent)
    amountCents: 10000,
    note: 'weekly',
    checkNumber: '000123',
    cleared: true,
    payeeID: PAYEE1,
    accountID: ACC,
    isOpeningBalance: false,
    splits: [
      { id: SPLIT1, categoryID: CAT1, amountCents: 6000, note: 'a' },
      { id: SPLIT2, categoryID: CAT2, amountCents: 4000, note: 'b' },
    ],
    updatedAt: AT_SW,
    ...extra,
  };
}

function goldStructure(extra = {}) {
  return {
    groups: [{
      id: GROUP1,
      name: 'Living',
      categories: [
        { id: CAT1, name: 'Groceries', planned: 40000, spent: 123, carryover: true, isHidden: false, emoji: '🥑', colorHex: '34c759' },
        { id: CAT2, name: 'Fun' },
      ],
    }],
    deletedGroupIDs: [{ id: GROUP_OLD, at: AT_SW }, CAT1],
    deletedCategoryIDs: [],
    updatedAt: AT_SW,
    ...extra,
  };
}

describe('decodeChange golden fixtures (all 12 kinds)', () => {
  it('income / plan / cover (labeled cases, integer cents required)', () => {
    assert.deepEqual(decodeChange({ income: { _0: 500000 } }), { kind: 'income', cents: 500000 });
    assert.equal(decodeChange({ income: { _0: 1.5 } }), null);
    assert.deepEqual(
      decodeChange({ plan: { categoryID: CAT1, cents: 40000 } }),
      { kind: 'plan', categoryID: low(CAT1), cents: 40000 },
    );
    assert.equal(decodeChange({ plan: { categoryID: CAT1, cents: 10.5 } }), null);
    assert.equal(decodeChange({ plan: { categoryID: 'nope', cents: 10 } }), null);
    assert.deepEqual(
      decodeChange({ cover: { from: CAT1, to: CAT2, cents: 250 } }),
      { kind: 'cover', from: low(CAT1), to: low(CAT2), cents: 250 },
    );
    assert.equal(decodeChange({ cover: { from: CAT1, to: CAT2, cents: '250' } }), null);
  });

  it('structure', () => {
    const d = decodeChange({ structure: { _0: goldStructure() } });
    assert.ok(d);
    assert.equal(d.kind, 'structure');
    assert.equal(d.structure.updatedAt, AT);
    assert.equal(d.structure.groups[0].id, low(GROUP1));
    assert.deepEqual(d.structure.groups[0].categories[0], {
      id: low(CAT1), name: 'Groceries', planned: 40000, spent: 123,
      carryover: true, isHidden: false, emoji: '🥑', colorHex: '34C759',
    });
    // Defaults for pre-carryover category rows.
    assert.deepEqual(d.structure.groups[0].categories[1], {
      id: low(CAT2), name: 'Fun', planned: 0, spent: 0, carryover: false, isHidden: false,
    });
    assert.deepEqual(d.structure.deletedGroupIDs, [
      { id: low(GROUP_OLD), at: AT },
      { id: low(CAT1), at: DISTANT_PAST_ISO }, // legacy bare-UUID mark
    ]);
    assert.deepEqual(d.structure.deletedCategoryIDs, []);
  });

  it('transaction + deleteTransaction', () => {
    const txGold = goldTx();
    delete txGold.categoryID; // split parent: category omitted on the wire
    const d = decodeChange({ transaction: { _0: txGold } });
    assert.ok(d);
    assert.equal(d.transaction.id, low(TX1));
    assert.equal(d.transaction.date, AT);
    assert.equal(d.transaction.payeeID, low(PAYEE1));
    assert.equal(d.transaction.accountID, low(ACC));
    assert.equal(d.transaction.checkNumber, '000123');
    assert.equal(d.transaction.splits.length, 2);
    assert.equal(d.transaction.splits[0].categoryID, low(CAT1));
    assert.deepEqual(
      decodeChange({ deleteTransaction: { id: TX1, at: AT_SW } }),
      { kind: 'deleteTransaction', id: low(TX1), at: AT },
    );
  });

  it('payee + payeeAlias + account', () => {
    const p = decodeChange({ payee: { _0: { id: PAYEE1, name: 'Grocer', favorite: true, tombstone: false, updatedAt: AT_SW } } });
    assert.deepEqual(p, {
      kind: 'payee',
      payee: { id: low(PAYEE1), name: 'Grocer', favorite: true, tombstone: false, updatedAt: AT },
    });
    const a = decodeChange({
      payeeAlias: { _0: { id: ALIAS1, payeeID: PAYEE1, pattern: 'GROCER', match: 'contains', position: 3, updatedAt: AT_SW, tombstone: false } },
    });
    assert.deepEqual(a, {
      kind: 'payeeAlias',
      alias: { id: low(ALIAS1), payeeID: low(PAYEE1), pattern: 'GROCER', match: 'contains', position: 3, updatedAt: AT, tombstone: false },
    });
    const acct = decodeChange({
      account: { _0: { id: ACC, kind: 'banking', subtype: 'checking', nickname: 'Everyday', institutionName: 'First Bank', startingBalance: 125000, offBudget: false, tombstone: false, updatedAt: AT_SW } },
    });
    assert.equal(acct.account.subtype, 'checking');
    assert.equal(acct.account.institutionName, 'First Bank');
  });

  it('incomeExpectation (paycheckGroupingID wire key)', () => {
    const d = decodeChange({
      incomeExpectation: { _0: {
        id: EXP1, incomeCategoryID: CAT1, monthKey: '2026-01', name: 'paycheck',
        expectedAmount: 250000, expectedDate: AT_SW, scheduleID: SCHED1,
        paycheckGroupingID: GROUPING1, heldForNextMonth: true, tombstone: false, updatedAt: AT_SW,
      } },
    });
    assert.deepEqual(d, {
      kind: 'incomeExpectation',
      expectation: {
        id: low(EXP1), incomeCategoryID: low(CAT1), monthKey: '2026-01', name: 'paycheck',
        expectedAmount: 250000, expectedDate: AT, scheduleID: low(SCHED1),
        paycheckGroupingID: low(GROUPING1), heldForNextMonth: true, tombstone: false, updatedAt: AT,
      },
    });
    // Minimal row: optionals omitted, booleans default false, updatedAt distant.
    const min = decodeIncomeExpectation({
      id: EXP1, incomeCategoryID: CAT1, monthKey: '2026-01', name: 'paycheck', expectedAmount: 100,
    });
    assert.deepEqual(min, {
      id: low(EXP1), incomeCategoryID: low(CAT1), monthKey: '2026-01', name: 'paycheck',
      expectedAmount: 100, heldForNextMonth: false, tombstone: false, updatedAt: DISTANT_PAST_ISO,
    });
    assert.equal(decodeIncomeExpectation({ id: EXP1, incomeCategoryID: CAT1, monthKey: '2026-01', name: 'x', expectedAmount: 1.5 }), null);
    assert.equal(decodeIncomeExpectation({ id: EXP1, incomeCategoryID: CAT1, monthKey: '2026-01', name: 'x', expectedAmount: 100, scheduleID: 'bogus' }), null);
    assert.equal(decodeIncomeExpectation({ id: EXP1, monthKey: '2026-01', name: 'x', expectedAmount: 100 }), null);
  });

  it('fund (tolerant cadence/behavior)', () => {
    const d = decodeChange({
      fund: { _0: {
        id: FUND_CAT, isFund: true, targetAmount: 30000, dueDate: AT_SW, isFavorite: true,
        tombstone: false, cadence: 'custom:14', behavior: 'setAsideAnother',
        targetDate: AT_SW, weeklyAmount: 10000, updatedAt: AT_SW,
      } },
    });
    assert.deepEqual(d, {
      kind: 'fund',
      fund: {
        id: low(FUND_CAT), isFund: true, isFavorite: true, tombstone: false, updatedAt: AT,
        targetAmount: 30000, dueDate: AT, targetDate: AT, weeklyAmount: 10000,
        cadence: 'custom:14', behavior: 'setAsideAnother',
      },
    });
    // Non-string cadence/behavior -> omitted, row still decodes; unknown
    // enum *strings* are kept as-is (newer client spelling).
    const tol = decodeFundState({ id: FUND_CAT, cadence: 42, behavior: 'brandNewBehavior', weeklyAmount: 1.5, targetDate: 'soon' });
    assert.ok(tol);
    assert.equal(tol.cadence, undefined);
    assert.equal(tol.behavior, 'brandNewBehavior');
    assert.equal(tol.weeklyAmount, undefined);
    assert.equal(tol.targetDate, undefined);
    assert.equal(tol.isFund, false);
    assert.equal(tol.updatedAt, DISTANT_PAST_ISO);
    // Older strict fields (Swift decodeIfPresent) reject wrong types.
    assert.equal(decodeFundState({ id: FUND_CAT, targetAmount: 1.5 }), null);
    assert.equal(decodeFundState({ id: FUND_CAT, dueDate: 'soon' }), null);
    assert.equal(decodeFundState({ isFund: true }), null);
  });

  it('month (defaults: state open, createdAt distant-past)', () => {
    assert.deepEqual(decodeChange({ month: { _0: { monthKey: '2026-01' } } }), {
      kind: 'month',
      month: { monthKey: '2026-01', state: 'open', createdAt: DISTANT_PAST_ISO, updatedAt: DISTANT_PAST_ISO },
    });
    const closed = decodeMonthDescriptor({
      monthKey: '2025-12', state: 'closed', createdAt: AT_SW, closedAt: AT_SW,
      rolloverFrom: '2025-11', updatedAt: AT_SW, reopenedAt: AT_SW, reopenedBy: 'device-1',
    });
    assert.deepEqual(closed, {
      monthKey: '2025-12', state: 'closed', createdAt: AT, updatedAt: AT,
      closedAt: AT, rolloverFrom: '2025-11', reopenedAt: AT, reopenedBy: 'device-1',
    });
    assert.equal(decodeMonthDescriptor({ monthKey: '2026-01', state: 'frozen' }), null);
    assert.equal(decodeMonthDescriptor({ state: 'open' }), null);
  });

  it('unknown change kind decodes to null', () => {
    assert.equal(decodeChange({ loan: { _0: { id: TX1 } } }), null);
    assert.equal(decodeChange({}), null);
    assert.equal(decodeChange({ income: { _0: 5 }, plan: {} }), null);
  });
});

describe('account taxonomy (Models.swift Account.init)', () => {
  const base = { id: ACC, nickname: 'Wallet Money', institutionName: 'Some Bank', updatedAt: AT_SW };
  it('banking without subtype gains other; checking is kept', () => {
    assert.equal(decodeAccount({ ...base, kind: 'banking' }).subtype, 'other');
    assert.equal(decodeAccount({ ...base, kind: 'banking', subtype: 'savings' }).subtype, 'savings');
    assert.equal(decodeAccount({ ...base, kind: 'banking' }).institutionName, 'Some Bank');
  });
  it('cash drops subtype and forces institutionName to empty', () => {
    const a = decodeAccount({ ...base, kind: 'cash', subtype: 'checking' });
    assert.equal(a.subtype, undefined);
    assert.equal(a.institutionName, '');
  });
  it('creditCard drops subtype but keeps institutionName', () => {
    const a = decodeAccount({ ...base, kind: 'creditCard', subtype: 'moneyMarket' });
    assert.equal(a.subtype, undefined);
    assert.equal(a.institutionName, 'Some Bank');
  });
  it('strict rejects: bogus kind, missing/non-string nickname, bogus subtype', () => {
    assert.equal(decodeAccount({ ...base, kind: 'loan' }), null);
    const noKind = { ...base }; delete noKind.kind;
    assert.equal(decodeAccount(noKind), null);
    assert.equal(decodeAccount({ id: ACC, kind: 'banking' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', nickname: 7 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', subtype: 'vault' }), null);
    assert.equal(decodeAccount({ nickname: 'x', kind: 'cash' }), null);
  });
  it('strict tiers: present-but-wrong-type nulls, missing takes defaults', () => {
    // Missing optional tiers -> Swift defaults (0 / false / distantPast).
    assert.deepEqual(decodeAccount({ id: ACC, kind: 'banking', nickname: 'Everyday' }), {
      id: low(ACC), kind: 'banking', subtype: 'other', nickname: 'Everyday',
      institutionName: '', startingBalance: 0, offBudget: false, tombstone: false,
      updatedAt: DISTANT_PAST_ISO,
    });
    assert.equal(decodeAccount({ ...base, kind: 'banking', startingBalance: 1.5 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', startingBalance: '100' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', startingBalance: NaN }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', offBudget: 'no' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', offBudget: 1 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', tombstone: 'yes' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', tombstone: 0 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', updatedAt: 'now' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', updatedAt: Infinity }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', updatedAt: NaN }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', closedAt: '2026-01-15' }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', closedAt: Infinity }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', subtype: 42 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'cash', subtype: 42 }), null);
    assert.equal(decodeAccount({ ...base, kind: 'banking', institutionName: 42 }), null);
    // Valid present values are kept verbatim.
    const full = decodeAccount({
      ...base, kind: 'banking', subtype: 'savings', startingBalance: 500,
      offBudget: true, tombstone: true, closedAt: AT_SW,
    });
    assert.equal(full.startingBalance, 500);
    assert.equal(full.offBudget, true);
    assert.equal(full.tombstone, true);
    assert.equal(full.closedAt, AT);
    assert.equal(full.subtype, 'savings');
    // Null counts as absent (decodeIfPresent), not wrong-type.
    assert.equal(decodeAccount({ ...base, kind: 'banking', startingBalance: null }).startingBalance, 0);
    assert.equal(decodeAccount({ ...base, kind: 'banking', closedAt: null }).closedAt, undefined);
    assert.equal(decodeAccount({ ...base, kind: 'banking', updatedAt: null }).updatedAt, DISTANT_PAST_ISO);
  });
});

describe('strict decoders: payee / alias / category / group / structure', () => {
  it('payee name is required-string', () => {
    assert.equal(decodePayee({ id: PAYEE1 }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 3 }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: '' }).name, '');
    assert.equal(decodePayee({ name: 'x' }), null);
  });

  it('payee strict tiers: present-but-wrong-type nulls, missing defaults', () => {
    assert.deepEqual(decodePayee({ id: PAYEE1, name: 'Grocer' }), {
      id: low(PAYEE1), name: 'Grocer', favorite: false, tombstone: false,
      updatedAt: DISTANT_PAST_ISO,
    });
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', favorite: 'yes' }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', favorite: 1 }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', tombstone: 'no' }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', tombstone: 0 }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', updatedAt: 'now' }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', updatedAt: Infinity }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', updatedAt: NaN }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', defaultCategoryID: 'bogus' }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', defaultCategoryID: 42 }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', mergedInto: 'bogus' }), null);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', mergedInto: 42 }), null);
    const full = decodePayee({
      id: PAYEE1, name: 'x', favorite: true, tombstone: true, updatedAt: AT_SW,
      defaultCategoryID: CAT1, mergedInto: PAYEE1,
    });
    assert.deepEqual(full, {
      id: low(PAYEE1), name: 'x', favorite: true, tombstone: true, updatedAt: AT,
      defaultCategoryID: low(CAT1), mergedInto: low(PAYEE1),
    });
    // Null counts as absent (decodeIfPresent), not wrong-type.
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', favorite: null }).favorite, false);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', defaultCategoryID: null }).defaultCategoryID, undefined);
    assert.equal(decodePayee({ id: PAYEE1, name: 'x', mergedInto: null }).mergedInto, undefined);
  });

  it('payeeAlias: every field required and typed', () => {
    const gold = { id: ALIAS1, payeeID: PAYEE1, pattern: 'GROCER', match: 'exact', position: 0, updatedAt: AT_SW, tombstone: false };
    assert.ok(decodePayeeAlias(gold));
    for (const key of Object.keys(gold)) {
      const copy = { ...gold };
      delete copy[key];
      assert.equal(decodePayeeAlias(copy), null, `missing ${key}`);
    }
    assert.equal(decodePayeeAlias({ ...gold, match: 'startsWith' }), null);
    assert.equal(decodePayeeAlias({ ...gold, position: 1.5 }), null);
    assert.equal(decodePayeeAlias({ ...gold, tombstone: 'no' }), null);
    assert.equal(decodePayeeAlias({ ...gold, updatedAt: 'now' }), null);
    assert.equal(decodePayeeAlias({ ...gold, pattern: 9 }), null);
  });

  it('category: planned/spent integers, carryover/isHidden bools when present', () => {
    const gold = { id: CAT1, name: 'Groceries' };
    assert.deepEqual(decodeCategory(gold), {
      id: low(CAT1), name: 'Groceries', planned: 0, spent: 0, carryover: false, isHidden: false,
    });
    assert.equal(decodeCategory({ ...gold, planned: 1.5 }), null);
    assert.equal(decodeCategory({ ...gold, spent: '12' }), null);
    assert.equal(decodeCategory({ ...gold, carryover: 'yes' }), null);
    assert.equal(decodeCategory({ ...gold, isHidden: 1 }), null);
    assert.equal(decodeCategory({ id: CAT1 }), null);
    assert.equal(decodeCategory({ name: 'x' }), null);
  });

  it('category emoji/colorHex normalization on decode', () => {
    const c = decodeCategory({ id: CAT1, name: 'x', emoji: '  👨‍👩‍👧‍👦party', colorHex: ' #a1b2c3 ' });
    assert.equal(c.emoji, '👨‍👩‍👧‍👦');
    assert.equal(c.colorHex, 'A1B2C3');
    const flag = decodeCategory({ id: CAT1, name: 'x', emoji: '🇨🇦!' });
    assert.equal(flag.emoji, '🇨🇦');
    const bad = decodeCategory({ id: CAT1, name: 'x', emoji: '   ', colorHex: '12#34A' });
    assert.equal(bad.emoji, undefined);
    assert.equal(bad.colorHex, undefined);
    assert.equal(decodeCategory({ id: CAT1, name: 'x', emoji: 5 }), null);
  });

  it('group requires id, name, categories array; bad category fails group', () => {
    assert.equal(decodeGroup({ id: GROUP1, name: 'Living' }), null);
    assert.equal(decodeGroup({ id: GROUP1, categories: [] }), null);
    assert.equal(decodeGroup({ name: 'Living', categories: [] }), null);
    assert.equal(decodeGroup({ id: GROUP1, name: 'Living', categories: 'x' }), null);
    assert.equal(decodeGroup({ id: GROUP1, name: 'Living', categories: [{ id: CAT1 }] }), null);
    assert.deepEqual(decodeGroup({ id: GROUP1, name: 'Living', categories: [] }), {
      id: low(GROUP1), name: 'Living', categories: [],
    });
  });

  it('structure requires groups + updatedAt; absent marks default to []', () => {
    assert.ok(decodeStructure(goldStructure()));
    const noGroups = goldStructure(); delete noGroups.groups;
    assert.equal(decodeStructure(noGroups), null);
    const noUpdated = goldStructure(); delete noUpdated.updatedAt;
    assert.equal(decodeStructure(noUpdated), null);
    // Absent mark keys decode to [] (Swift decodeIfPresent default), in
    // either or both positions; the other key still decodes normally.
    const noMarks = goldStructure(); delete noMarks.deletedGroupIDs;
    assert.deepEqual(decodeStructure(noMarks).deletedGroupIDs, []);
    assert.deepEqual(decodeStructure(noMarks).deletedCategoryIDs, []);
    const noMarks2 = goldStructure(); delete noMarks2.deletedCategoryIDs;
    assert.deepEqual(decodeStructure(noMarks2).deletedCategoryIDs, []);
    assert.equal(decodeStructure(noMarks2).deletedGroupIDs.length, 2);
    const noMarksBoth = goldStructure();
    delete noMarksBoth.deletedGroupIDs; delete noMarksBoth.deletedCategoryIDs;
    const both = decodeStructure(noMarksBoth);
    assert.ok(both);
    assert.deepEqual(both.deletedGroupIDs, []);
    assert.deepEqual(both.deletedCategoryIDs, []);
    // Null mark keys also count as absent (decodeIfPresent).
    assert.deepEqual(decodeStructure(goldStructure({ deletedGroupIDs: null })).deletedGroupIDs, []);
    assert.deepEqual(decodeStructure(goldStructure({ deletedCategoryIDs: null })).deletedCategoryIDs, []);
    // Present but not an array fails the whole payload.
    assert.equal(decodeStructure(goldStructure({ deletedGroupIDs: 'nope' })), null);
    assert.equal(decodeStructure(goldStructure({ deletedCategoryIDs: 42 })), null);
    assert.equal(decodeStructure(goldStructure({ deletedGroupIDs: {} })), null);
    assert.equal(decodeStructure(goldStructure({ updatedAt: 'now' })), null);
    // Malformed marks fail the whole payload.
    assert.equal(decodeStructure(goldStructure({ deletedGroupIDs: [{ id: CAT1, at: 'now' }] })), null);
    assert.equal(decodeStructure(goldStructure({ deletedGroupIDs: [{ id: 'bogus', at: AT_SW }] })), null);
    assert.equal(decodeStructure(goldStructure({ deletedCategoryIDs: ['not-a-uuid'] })), null);
    assert.equal(decodeStructure(goldStructure({ deletedCategoryIDs: [42] })), null);
    // Malformed nested group/category fails the structure (no skipping).
    assert.equal(decodeStructure(goldStructure({ groups: [{ id: GROUP1, name: 'Living' }] })), null);
  });
});

describe('strict transaction decoding', () => {
  it('golden tx with splits and check-number normalization', () => {
    const t = decodeTransaction(goldTx());
    assert.ok(t);
    assert.equal(t.checkNumber, '000123');
    const long = decodeTransaction(goldTx({ checkNumber: '  ' + '1'.repeat(40) + '  ' }));
    assert.equal(long.checkNumber, '1'.repeat(32));
    const blank = goldTx(); delete blank.checkNumber;
    assert.equal(decodeTransaction(blank).checkNumber, undefined);
    const spaces = decodeTransaction(goldTx({ checkNumber: '   ' }));
    assert.equal(spaces.checkNumber, undefined);
    // Missing cleared decodes as true (pre-02 snapshots); missing
    // isOpeningBalance/note/updatedAt take Swift defaults.
    const legacy = goldTx();
    delete legacy.cleared; delete legacy.isOpeningBalance; delete legacy.note; delete legacy.updatedAt;
    const lt = decodeTransaction(legacy);
    assert.equal(lt.cleared, true);
    assert.equal(lt.isOpeningBalance, false);
    assert.equal(lt.note, '');
    assert.equal(lt.updatedAt, DISTANT_PAST_ISO);
  });

  it('rejects float/non-number amounts and bad dates', () => {
    assert.equal(decodeTransaction(goldTx({ amountCents: 10.5 })), null);
    assert.equal(decodeTransaction(goldTx({ amountCents: '100' })), null);
    assert.equal(decodeTransaction(goldTx({ date: '2026-01-15' })), null);
    const noDate = goldTx(); delete noDate.date;
    assert.equal(decodeTransaction(noDate), null);
    const noPayee = goldTx(); delete noPayee.payee;
    assert.equal(decodeTransaction(noPayee), null);
    assert.equal(decodeTransaction(goldTx({ categoryID: 'bogus' })), null);
  });

  it('splits are strict: one malformed element nulls the whole tx', () => {
    const badNote = goldTx();
    delete badNote.splits[0].note;
    assert.equal(decodeTransaction(badNote), null);
    assert.equal(decodeTransaction(goldTx({ splits: [{ id: SPLIT1, amountCents: 1.5, note: 'a' }] })), null);
    assert.equal(decodeTransaction(goldTx({ splits: [{ id: 'bogus', amountCents: 100, note: 'a' }] })), null);
    assert.equal(decodeTransaction(goldTx({ splits: [{ id: SPLIT1, amountCents: 100, note: 'a', categoryID: 'bogus' }] })), null);
    assert.equal(decodeTransaction(goldTx({ splits: 'nope' })), null);
    assert.equal(decodeTransaction(goldTx({ splits: [42] })), null);
    // Empty splits array is valid and preserved.
    assert.deepEqual(decodeTransaction(goldTx({ splits: [] })).splits, []);
  });
});

describe('splitsValid matrix', () => {
  const split = (amountCents, i = 0) => ({ id: `00000000-0000-4000-8000-00000000000${i}`, amountCents, note: '' });
  const ok = { isOpeningBalance: false, hasTransfer: false };
  it('nil/empty always valid (even opening/transfer)', () => {
    assert.equal(splitsValid(undefined, 100, ok), true);
    assert.equal(splitsValid([], 100, ok), true);
    assert.equal(splitsValid([], -100, { isOpeningBalance: true, hasTransfer: true }), true);
  });
  it('opening-balance and transfer parents reject any splits', () => {
    assert.equal(splitsValid([split(100)], 100, { isOpeningBalance: true, hasTransfer: false }), false);
    assert.equal(splitsValid([split(100)], 100, { isOpeningBalance: false, hasTransfer: true }), false);
  });
  it('count cap: 20 ok, 21 rejected', () => {
    const twenty = Array.from({ length: 20 }, () => split(5));
    assert.equal(splitsValid(twenty, 100, ok), true);
    const twentyOne = Array.from({ length: 21 }, () => split(5));
    assert.equal(splitsValid(twentyOne, 105, ok), false);
  });
  it('sign consistency follows the parent sign', () => {
    assert.equal(splitsValid([split(60), split(40)], 100, ok), true);
    assert.equal(splitsValid([split(120), split(-20)], 100, ok), false);
    assert.equal(splitsValid([split(-60), split(-40)], -100, ok), true);
    assert.equal(splitsValid([split(-120), split(20)], -100, ok), false);
    assert.equal(splitsValid([split(0), split(100)], 100, ok), true);
  });
  it('children must sum exactly to the parent', () => {
    assert.equal(splitsValid([split(60), split(30)], 100, ok), false);
    assert.equal(splitsValid([split(60)], 100, ok), false);
  });
});

describe('helpers: graphemeFirst / normalizeColorHex', () => {
  it('graphemeFirst keeps family emoji and flags whole', () => {
    assert.equal(graphemeFirst('👨‍👩‍👧‍👦abc'), '👨‍👩‍👧‍👦');
    assert.equal(graphemeFirst('🇺🇸x'), '🇺🇸');
    assert.equal(graphemeFirst('éclair'), 'é');
    assert.equal(graphemeFirst(''), '');
  });
  it('normalizeColorHex trims, strips one #, uppercases, validates', () => {
    assert.equal(normalizeColorHex('  #a1b2c3\n'), 'A1B2C3');
    assert.equal(normalizeColorHex('a1B2c3'), 'A1B2C3');
    assert.equal(normalizeColorHex('##A1B2C3'), undefined);
    assert.equal(normalizeColorHex('12#34A'), undefined);
    assert.equal(normalizeColorHex('#12345'), undefined);
    assert.equal(normalizeColorHex('#1234567'), undefined);
    assert.equal(normalizeColorHex('GGGGGG'), undefined);
    assert.equal(normalizeColorHex(''), undefined);
  });
});

describe('parseIsoDate strictness', () => {
  it('accepts date-only and ISO datetimes, canonicalizing to millis-Z', () => {
    assert.equal(parseIsoDate('2026-01-15'), '2026-01-15T00:00:00.000Z');
    assert.equal(parseIsoDate('2024-02-29'), '2024-02-29T00:00:00.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30Z'), '2026-01-15T12:30:00.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05Z'), '2026-01-15T12:30:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05.123Z'), '2026-01-15T12:30:05.123Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05.1Z'), '2026-01-15T12:30:05.100Z');
    // No offset is treated as UTC; explicit offsets convert.
    assert.equal(parseIsoDate('2026-01-15T12:30:05'), '2026-01-15T12:30:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05+05:30'), '2026-01-15T07:00:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05-02:00'), '2026-01-15T14:30:05.000Z');
    // Lowercase 't' separator and 'z' suffix are accepted.
    assert.equal(parseIsoDate('2026-01-15t12:30:05Z'), '2026-01-15T12:30:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05z'), '2026-01-15T12:30:05.000Z');
    assert.equal(parseIsoDate('2026-01-15t12:30:05.123z'), '2026-01-15T12:30:05.123Z');
    assert.equal(parseIsoDate('2026-01-15t12:30z'), '2026-01-15T12:30:00.000Z');
    // ±HHMM offsets (no colon) normalize to ±HH:MM and convert identically.
    assert.equal(parseIsoDate('2026-01-15T12:30:05+0530'), '2026-01-15T07:00:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05-0200'), '2026-01-15T14:30:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30:05.123+0530'), '2026-01-15T07:00:05.123Z');
    assert.equal(parseIsoDate('2026-01-15t12:30:05+0530'), '2026-01-15T07:00:05.000Z');
    assert.equal(parseIsoDate('2026-01-15T12:30+0530'), '2026-01-15T07:00:00.000Z');
  });
  it('rejects non-ISO shapes and impossible components', () => {
    const bad = [
      'Jan 15 2026', '2026-02-30', '2026-02-29', '2026-13-01', '2026-00-10',
      '2026-01-00', '2026-01-32', '2026-1-15', '2026/01/15', '',
      '2026-01-15 12:30:05', '2026-01-15T24:00:00Z', '2026-01-15T12:60:00Z',
      '2026-01-15T12:30:60Z', '2026-01-15T12:30:05+24:00',
      '2026-01-15T12:30:05+05:60', '2026-01-15T12:30:05+2400',
      '2026-01-15T12:30:05+0560', '2026-01-15T12:30:05+053',
      '2026-01-15T12:30:05+05', '2026-01-15T12:30:05.123+05:3',
      '2026-02-30T12:00:00Z', '2026-02-30t12:00:00z',
      '2026-01-15T12Z', ' 2026-01-15',
      '2026-01-15T12:30:05Zjunk',
    ];
    for (const b of bad) assert.equal(parseIsoDate(b), null, JSON.stringify(b));
    assert.equal(parseIsoDate(null), null);
    assert.equal(parseIsoDate(42), null);
    assert.equal(parseIsoDate(undefined), null);
  });
});

describe('parseCanonicalIso (header fallback helper)', () => {
  it('accepts only exact millis-Z canonical strings that round-trip', () => {
    assert.equal(parseCanonicalIso('2026-01-15T12:30:05.123Z'), '2026-01-15T12:30:05.123Z');
    assert.equal(parseCanonicalIso('2026-01-15T12:30:05.000Z'), '2026-01-15T12:30:05.000Z');
    assert.equal(parseCanonicalIso(AT), AT);
    assert.equal(parseCanonicalIso('2024-02-29T00:00:00.000Z'), '2024-02-29T00:00:00.000Z');
  });
  it('rejects looser ISO shapes parseIsoDate accepts, and impossible dates', () => {
    const bad = [
      '2026-01-15T12:30:05Z', // missing millis
      '2026-01-15T12:30:05.1Z',
      '2026-01-15T12:30:05.12Z',
      '2026-01-15T12:30:05.1234Z',
      '2026-01-15t12:30:05.123Z', // lowercase t: parseIsoDate ok, canonical no
      '2026-01-15T12:30:05.123z',
      '2026-01-15T12:30:05.123+00:00',
      '2026-01-15T12:30:05.123+0000',
      '2026-01-15T12:30:05.123',
      '2026-01-15',
      '2026-02-30T12:00:00.000Z',
      '2026-02-29T12:00:00.000Z', // 2026 is not a leap year
      '2026-01-15T24:00:00.000Z',
      '2026-01-15T12:60:00.000Z',
      '2026-01-15T12:30:60.000Z',
      '2026-13-15T12:30:05.123Z',
      '', 'Jan 15 2026', ' 2026-01-15T12:30:05.123Z',
      '2026-01-15T12:30:05.123Zjunk',
    ];
    for (const b of bad) assert.equal(parseCanonicalIso(b), null, JSON.stringify(b));
    assert.equal(parseCanonicalIso(null), null);
    assert.equal(parseCanonicalIso(42), null);
    assert.equal(parseCanonicalIso(undefined), null);
    assert.equal(parseCanonicalIso({}), null);
  });
});

describe('swiftDate clamp', () => {
  it('non-finite and out-of-range dates clamp to distant past, never throw', () => {
    assert.equal(swiftDateToIso(1e20), DISTANT_PAST_ISO);
    assert.equal(swiftDateToIso(-1e20), DISTANT_PAST_ISO);
    assert.equal(swiftDateToIso(Infinity), DISTANT_PAST_ISO);
    assert.equal(swiftDateToIso(NaN), DISTANT_PAST_ISO);
    assert.equal(swiftDate('2026-01-15'), DISTANT_PAST_ISO);
    assert.equal(swiftDate(undefined), DISTANT_PAST_ISO);
    assert.equal(swiftDateToIso(AT_SW), AT);
    // A huge (finite) sealed date decodes to the sentinel, not an exception.
    const t = decodeTransaction(goldTx({ date: 1e20 }));
    assert.equal(t.date, DISTANT_PAST_ISO);
  });
});

describe('decodePayload monthKey validation', () => {
  const incomeChange = { income: { _0: 5 } };
  it('keeps valid/empty, defaults missing to empty, rejects invalid', () => {
    assert.equal(decodePayload({ monthKey: '2026-01', entity: 'budget', change: incomeChange }).monthKey, '2026-01');
    assert.equal(decodePayload({ monthKey: '', entity: 'budget', change: incomeChange }).monthKey, '');
    assert.equal(decodePayload({ entity: 'budget', change: incomeChange }).monthKey, '');
    assert.equal(decodePayload({ monthKey: '2026-13', change: incomeChange }), null);
    assert.equal(decodePayload({ monthKey: '2026-1', change: incomeChange }), null);
    assert.equal(decodePayload({ monthKey: 'garbage', change: incomeChange }), null);
    assert.equal(decodePayload({ monthKey: 202601, change: incomeChange }), null);
    assert.equal(decodePayload({ monthKey: null, change: incomeChange }), null);
  });
});

describe('seal/open round-trip and openPayloadDetailed discrimination', () => {
  const key = new Uint8Array(32);
  for (let i = 0; i < 32; i++) key[i] = i + 1;

  it('sealPayload -> openPayload round-trips, incl. new kinds + entities', () => {
    assert.equal(CHANGE_ENTITY.incomeExpectation, 'income-expectation');
    assert.equal(CHANGE_ENTITY.fund, 'fund');
    assert.equal(CHANGE_ENTITY.month, 'month');
    const exp = sealPayload(key, '2026-01', {
      kind: 'incomeExpectation',
      expectation: {
        id: low(EXP1), incomeCategoryID: low(CAT1), monthKey: '2026-01', name: 'paycheck',
        expectedAmount: 250000, expectedDate: AT, paycheckGroupingID: low(GROUPING1),
        heldForNextMonth: false, tombstone: false, updatedAt: AT,
      },
    });
    const opened = openPayloadDetailed(key, exp.nonce, exp.ciphertext);
    assert.equal(opened.authFailed, false);
    assert.equal(opened.payload.change.kind, 'incomeExpectation');
    assert.equal(opened.payload.change.expectation.paycheckGroupingID, low(GROUPING1));
    assert.equal(opened.payload.change.expectation.expectedDate, AT);

    const fund = sealPayload(key, '2026-01', {
      kind: 'fund',
      fund: { id: low(FUND_CAT), isFund: true, isFavorite: false, tombstone: false, updatedAt: AT, targetAmount: 30000, cadence: 'weekly' },
    });
    assert.equal(openPayload(key, fund.nonce, fund.ciphertext).change.fund.cadence, 'weekly');

    const month = sealPayload(key, '', {
      kind: 'month',
      month: { monthKey: '2026-01', state: 'closed', createdAt: AT, updatedAt: AT, closedAt: AT },
    });
    const mp = openPayload(key, month.nonce, month.ciphertext);
    assert.equal(mp.change.month.state, 'closed');
    assert.equal(mp.change.month.closedAt, AT);
  });

  it('tampered tag and bad base64 are auth failures', () => {
    const sealed = sealPayload(key, '2026-01', { kind: 'income', cents: 42 });
    const ct = decodeB64Strict(sealed.ciphertext);
    ct[ct.length - 1] ^= 0x01; // flip a tag bit
    const tampered = openPayloadDetailed(key, sealed.nonce, encodeB64(ct));
    assert.equal(tampered.authFailed, true);
    assert.equal(tampered.payload, null);
    assert.equal(openPayload(key, sealed.nonce, encodeB64(ct)), null);
    assert.deepEqual(openPayloadDetailed(key, 'not base64!', sealed.ciphertext), { payload: null, authFailed: true });
    assert.deepEqual(openPayloadDetailed(key, sealed.nonce, '***'), { payload: null, authFailed: true });
  });

  it('unknown change kind from a newer client: decrypts, payload null, authFailed false', () => {
    const nonce = new Uint8Array(12);
    for (let i = 0; i < 12; i++) nonce[i] = 0xa0 + i;
    const plain = new TextEncoder().encode(JSON.stringify({
      monthKey: '2026-01', entity: 'budget', change: { brandNewKind: { _0: { id: TX1 } } },
    }));
    const ct = chachaPolyEncrypt(key, nonce, plain);
    const nonceB64 = encodeB64(nonce);
    const ctB64 = encodeB64(ct);
    // Sanity: the hand-built envelope really decrypts under our key.
    assert.ok(chachaPolyDecrypt(key, nonce, ct));
    const detailed = openPayloadDetailed(key, nonceB64, ctB64);
    assert.equal(detailed.authFailed, false);
    assert.equal(detailed.payload, null);
    assert.equal(openPayload(key, nonceB64, ctB64), null);
    // Non-JSON plaintext is likewise a schema failure, not an auth failure.
    const junk = chachaPolyEncrypt(key, nonce, new TextEncoder().encode('not json'));
    const junkDetailed = openPayloadDetailed(key, nonceB64, encodeB64(junk));
    assert.equal(junkDetailed.authFailed, false);
    assert.equal(junkDetailed.payload, null);
  });

  it('encodeChange emits the paycheckGroupingID wire key', () => {
    const encoded = encodeChange({
      kind: 'incomeExpectation',
      expectation: {
        id: low(EXP1), incomeCategoryID: low(CAT1), monthKey: '2026-01', name: 'paycheck',
        expectedAmount: 100, paycheckGroupingID: low(GROUPING1), heldForNextMonth: false,
        tombstone: false, updatedAt: AT,
      },
    });
    assert.equal(encoded.incomeExpectation._0.paycheckGroupingID, GROUPING1);
    assert.equal(encoded.incomeExpectation._0.id, EXP1);
  });
});
