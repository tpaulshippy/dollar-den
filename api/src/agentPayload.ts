// Swift-compatible sealed payload codec for the agent REST API.
//
// Reproduces the iOS wire shapes exactly (see SyncEngine.swift /
// BudgetStore.swift / Models.swift in the iOS app):
// - Dates inside the sealed payload are JSON NUMBERS: seconds since the
//   Apple reference date 2001-01-01T00:00:00Z (bare JSONEncoder default).
// - UUIDs are uppercase hyphenated strings.
// - Optional nil fields are omitted, never emitted as null.
// - OutboxChange single-value cases wrap as {"<case>":{"_0":value}};
//   labeled cases (plan/cover/deleteTransaction) use their labels.
// - V2Payload = {"monthKey": string, "entity": string, "change": {...}}.
// - ChaCha20-Poly1305 key is the 32-byte syncCode directly, 12-byte random
//   nonce, no AAD; nonce and ciphertext+tag are separate std-b64 fields.
//
// This module speaks the REST-facing domain shape (ISO date strings,
// lowercase UUIDs, optional fields possibly undefined) and converts both
// ways. It never logs payloads, keys, or plaintext.

import {
  chachaPolyDecrypt,
  chachaPolyEncrypt,
  decodeB64Strict,
  encodeB64,
} from './agentCrypto.ts';

// ---------------------------------------------------------------------------
// Small shape helpers

export type Obj = Record<string, unknown>;

export function isObj(v: unknown): v is Obj {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

export const UUID_RE =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

export function upUuid(u: string): string {
  return u.toUpperCase();
}

export function lowUuid(u: string): string {
  return u.toLowerCase();
}

// Apple reference epoch offset, seconds.
const APPLE_EPOCH_UNIX_SEC = 978307200;

export function isoToSwiftDate(iso: string): number {
  return Date.parse(iso) / 1000 - APPLE_EPOCH_UNIX_SEC;
}

// The iOS distantPast sentinel encodes as -63114076800.
export const DISTANT_PAST_SWIFT = -63114076800;
export const DISTANT_PAST_ISO = new Date(
  (DISTANT_PAST_SWIFT + APPLE_EPOCH_UNIX_SEC) * 1000,
).toISOString();

export function swiftDateToIso(n: number): string {
  if (typeof n !== 'number' || !Number.isFinite(n)) return DISTANT_PAST_ISO;
  const ms = (n + APPLE_EPOCH_UNIX_SEC) * 1000;
  if (!Number.isFinite(ms) || ms > 8.64e15 || ms < -8.64e15) return DISTANT_PAST_ISO;
  const d = new Date(ms);
  return Number.isNaN(d.getTime()) ? DISTANT_PAST_ISO : d.toISOString();
}

export function swiftDate(v: unknown): string {
  return typeof v === 'number' ? swiftDateToIso(v) : DISTANT_PAST_ISO;
}

const MONTH_KEY_RE = /^\d{4}-(0[1-9]|1[0-2])$/;

// Accept only YYYY-MM-DD or an ISO datetime with a T separator (lowercase
// 't' also accepted), HH:MM(:SS(.fff)?)? and an optional Z/z/±HH:MM/±HHMM
// offset (±HHMM is normalized to ±HH:MM before the offset is applied). A
// missing offset is treated as UTC. Returns canonical millis-Z ISO, or
// null when invalid (including impossible calendar dates such as 2026-02-30).
export function parseIsoDate(v: unknown): string | null {
  if (typeof v !== 'string' || v.length === 0) return null;
  const m =
    /^(\d{4})-(\d{2})-(\d{2})(?:[Tt](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?([Zz]|[+-]\d{2}:\d{2}|[+-]\d{4})?)?$/.exec(
      v,
    );
  if (!m) return null;
  const year = Number(m[1]);
  const month = Number(m[2]);
  const day = Number(m[3]);
  // Round-trip validation: Date.UTC rolls impossible dates over, so the
  // components of the result must match the input exactly.
  const rt = new Date(Date.UTC(year, month - 1, day));
  if (year < 100) rt.setUTCFullYear(year);
  if (
    rt.getUTCFullYear() !== year ||
    rt.getUTCMonth() !== month - 1 ||
    rt.getUTCDate() !== day
  ) {
    return null;
  }
  if (m[4] === undefined) return rt.toISOString();
  const hh = Number(m[4]);
  const mm = Number(m[5]);
  const ss = m[6] === undefined ? 0 : Number(m[6]);
  if (hh > 23 || mm > 59 || ss > 59) return null;
  const fracMs = m[7] === undefined ? 0 : Number((m[7] + '000').slice(0, 3));
  let offsetMs = 0;
  const offRaw = m[8];
  if (offRaw !== undefined && offRaw !== 'Z' && offRaw !== 'z') {
    // Normalize ±HHMM to ±HH:MM (the canonical offset form).
    const off =
      offRaw.length === 5 ? offRaw.slice(0, 3) + ':' + offRaw.slice(3) : offRaw;
    const sign = off[0] === '-' ? -1 : 1;
    const oh = Number(off.slice(1, 3));
    const om = Number(off.slice(4, 6));
    if (oh > 23 || om > 59) return null;
    offsetMs = sign * (oh * 3600000 + om * 60000);
  }
  let ms = Date.UTC(year, month - 1, day, hh, mm, ss, fracMs);
  if (year < 100) {
    const dt = new Date(ms);
    dt.setUTCFullYear(year);
    ms = dt.getTime();
  }
  const out = new Date(ms - offsetMs);
  return Number.isNaN(out.getTime()) ? null : out.toISOString();
}

const CANONICAL_ISO_RE =
  /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;

// Header fallback helper for the state lane: accept only an already-canonical
// millis-Z ISO string (exactly `Date#toISOString()` shape) that round-trips
// through Date.parse unchanged. Anything else (non-string, looser ISO shapes,
// impossible dates/times that Date.parse rolls over) yields null.
export function parseCanonicalIso(s: unknown): string | null {
  if (typeof s !== 'string' || !CANONICAL_ISO_RE.test(s)) return null;
  const ms = Date.parse(s);
  if (Number.isNaN(ms)) return null;
  return new Date(ms).toISOString() === s ? s : null;
}

export function isInt(v: unknown): v is number {
  return typeof v === 'number' && Number.isSafeInteger(v);
}

// Omit undefined/null optional values when building sealed objects.
function putOpt(out: Obj, key: string, value: unknown): void {
  if (value !== undefined && value !== null) out[key] = value;
}

type SegmenterCtor = new (
  locale: string | undefined,
  options: { granularity: string },
) => { segment(input: string): Iterable<{ segment: string }> };

export function graphemeFirst(s: string): string {
  const ctor = (Intl as unknown as { Segmenter?: SegmenterCtor }).Segmenter;
  if (typeof ctor === 'function') {
    try {
      const seg = new ctor(undefined, { granularity: 'grapheme' });
      for (const part of seg.segment(s)) return part.segment;
      return '';
    } catch {
      return [...s][0] ?? '';
    }
  }
  return [...s][0] ?? '';
}

export function normalizeColorHex(v: string): string | undefined {
  let hex = v.trim().toUpperCase();
  if (hex.startsWith('#')) hex = hex.slice(1);
  return /^[0-9A-F]{6}$/.test(hex) ? hex : undefined;
}

// ---------------------------------------------------------------------------
// Domain shapes (REST-facing). Dates are ISO strings, UUIDs lowercase.

export interface Account {
  id: string;
  kind: string; // "banking" | "cash" | "creditCard"
  subtype?: string; // "checking" | "savings" | "moneyMarket" | "other"
  nickname: string;
  institutionName: string;
  startingBalance: number;
  offBudget: boolean;
  tombstone: boolean;
  closedAt?: string;
  updatedAt: string;
}

export interface Payee {
  id: string;
  name: string;
  favorite: boolean;
  tombstone: boolean;
  updatedAt: string;
  defaultCategoryID?: string;
  mergedInto?: string;
}

export interface PayeeAlias {
  id: string;
  payeeID: string;
  pattern: string;
  match: string; // "exact" | "contains"
  position: number;
  updatedAt: string;
  tombstone: boolean;
}

export interface TxSplit {
  id: string;
  categoryID?: string;
  amountCents: number;
  note: string;
}

export interface Transaction {
  id: string;
  date: string;
  payee: string;
  amountCents: number;
  note: string;
  cleared: boolean;
  isOpeningBalance: boolean;
  updatedAt: string;
  categoryID?: string;
  checkNumber?: string;
  deletedAt?: string;
  payeeID?: string;
  importedName?: string;
  accountID?: string;
  transferID?: string;
  transferAccountID?: string;
  splits?: TxSplit[];
}

export interface BudgetCategory {
  id: string;
  name: string;
  planned: number;
  spent: number;
  carryover: boolean;
  isHidden: boolean;
  goalDef?: string;
  emoji?: string;
  colorHex?: string;
}

export interface CategoryGroup {
  id: string;
  name: string;
  categories: BudgetCategory[];
}

export interface TombstoneMark {
  id: string;
  at: string; // ISO
}

export interface MonthStructure {
  groups: CategoryGroup[];
  deletedGroupIDs: TombstoneMark[];
  deletedCategoryIDs: TombstoneMark[];
  updatedAt: string; // ISO (sealed as swift-date number)
}

// Mirrors BudgetStore.validatedSplits (+ the opening-balance / transfer-leg
// gates): nil/empty = unsplit (valid); splits under an opening balance or a
// transfer leg are never valid; at most 20 children; sign-consistent with
// the parent; children sum exactly to the parent amount.
export function splitsValid(
  splits: TxSplit[] | undefined,
  amountCents: number,
  opts: { isOpeningBalance: boolean; hasTransfer: boolean },
): boolean {
  if (!splits || splits.length === 0) return true;
  if (opts.isOpeningBalance || opts.hasTransfer) return false;
  if (splits.length > 20) return false;
  if (amountCents >= 0) {
    if (!splits.every(s => s.amountCents >= 0)) return false;
  } else if (!splits.every(s => s.amountCents <= 0)) {
    return false;
  }
  return splits.reduce((a, s) => a + s.amountCents, 0) === amountCents;
}

export interface IncomeExpectation {
  id: string;
  incomeCategoryID: string;
  monthKey: string;
  name: string;
  expectedAmount: number;
  expectedDate?: string;
  scheduleID?: string;
  paycheckGroupingID?: string;
  heldForNextMonth: boolean;
  tombstone: boolean;
  updatedAt: string;
}

export interface FundState {
  id: string;
  isFund: boolean;
  isFavorite: boolean;
  tombstone: boolean;
  updatedAt: string;
  targetAmount?: number;
  dueDate?: string;
  targetDate?: string;
  weeklyAmount?: number;
  cadence?: string;
  behavior?: string;
}

export interface MonthDescriptor {
  monthKey: string;
  state: 'draft' | 'open' | 'closed';
  createdAt: string;
  updatedAt: string;
  closedAt?: string;
  rolloverFrom?: string;
  reopenedAt?: string;
  reopenedBy?: string;
}

// ---------------------------------------------------------------------------
// Encoders: REST shape -> sealed JSON shape

export function encodeAccount(a: Account): Obj {
  const out: Obj = {
    id: upUuid(a.id),
    kind: a.kind,
    nickname: a.nickname,
    institutionName: a.institutionName,
    startingBalance: a.startingBalance,
    offBudget: a.offBudget,
    tombstone: a.tombstone,
    updatedAt: isoToSwiftDate(a.updatedAt),
  };
  putOpt(out, 'subtype', a.subtype);
  if (a.closedAt !== undefined) out['closedAt'] = isoToSwiftDate(a.closedAt);
  return out;
}

export function encodePayee(p: Payee): Obj {
  const out: Obj = {
    id: upUuid(p.id),
    name: p.name,
    favorite: p.favorite,
    tombstone: p.tombstone,
    updatedAt: isoToSwiftDate(p.updatedAt),
  };
  putOpt(out, 'defaultCategoryID', p.defaultCategoryID ? upUuid(p.defaultCategoryID) : undefined);
  putOpt(out, 'mergedInto', p.mergedInto ? upUuid(p.mergedInto) : undefined);
  return out;
}

export function encodePayeeAlias(a: PayeeAlias): Obj {
  return {
    id: upUuid(a.id),
    payeeID: upUuid(a.payeeID),
    pattern: a.pattern,
    match: a.match,
    position: a.position,
    updatedAt: isoToSwiftDate(a.updatedAt),
    tombstone: a.tombstone,
  };
}

export function encodeTransaction(t: Transaction): Obj {
  const out: Obj = {
    id: upUuid(t.id),
    date: isoToSwiftDate(t.date),
    payee: t.payee,
    amountCents: t.amountCents,
    note: t.note,
    cleared: t.cleared,
    isOpeningBalance: t.isOpeningBalance,
    updatedAt: isoToSwiftDate(t.updatedAt),
  };
  putOpt(out, 'categoryID', t.categoryID ? upUuid(t.categoryID) : undefined);
  putOpt(out, 'checkNumber', t.checkNumber);
  if (t.deletedAt !== undefined) out['deletedAt'] = isoToSwiftDate(t.deletedAt);
  putOpt(out, 'payeeID', t.payeeID ? upUuid(t.payeeID) : undefined);
  putOpt(out, 'importedName', t.importedName);
  putOpt(out, 'accountID', t.accountID ? upUuid(t.accountID) : undefined);
  putOpt(out, 'transferID', t.transferID ? upUuid(t.transferID) : undefined);
  putOpt(out, 'transferAccountID', t.transferAccountID ? upUuid(t.transferAccountID) : undefined);
  if (t.splits !== undefined) {
    out['splits'] = t.splits.map(s => {
      const so: Obj = {
        id: upUuid(s.id),
        amountCents: s.amountCents,
        note: s.note,
      };
      putOpt(so, 'categoryID', s.categoryID ? upUuid(s.categoryID) : undefined);
      return so;
    });
  }
  return out;
}

export function encodeCategory(c: BudgetCategory): Obj {
  const out: Obj = {
    id: upUuid(c.id),
    name: c.name,
    planned: c.planned,
    spent: c.spent,
    carryover: c.carryover,
    isHidden: c.isHidden,
  };
  putOpt(out, 'goalDef', c.goalDef);
  putOpt(out, 'emoji', c.emoji);
  putOpt(out, 'colorHex', c.colorHex);
  return out;
}

export function encodeGroup(g: CategoryGroup): Obj {
  return {
    id: upUuid(g.id),
    name: g.name,
    categories: g.categories.map(encodeCategory),
  };
}

export function encodeTombstoneMarks(marks: TombstoneMark[]): Obj[] {
  return marks.map(m => ({ id: upUuid(m.id), at: isoToSwiftDate(m.at) }));
}

export function encodeStructure(s: MonthStructure): Obj {
  return {
    groups: s.groups.map(encodeGroup),
    deletedGroupIDs: encodeTombstoneMarks(s.deletedGroupIDs),
    deletedCategoryIDs: encodeTombstoneMarks(s.deletedCategoryIDs),
    updatedAt: isoToSwiftDate(s.updatedAt),
  };
}

export function encodeIncomeExpectation(e: IncomeExpectation): Obj {
  const out: Obj = {
    id: upUuid(e.id),
    incomeCategoryID: upUuid(e.incomeCategoryID),
    monthKey: e.monthKey,
    name: e.name,
    expectedAmount: e.expectedAmount,
  };
  if (e.expectedDate !== undefined) out['expectedDate'] = isoToSwiftDate(e.expectedDate);
  putOpt(out, 'scheduleID', e.scheduleID ? upUuid(e.scheduleID) : undefined);
  putOpt(out, 'paycheckGroupingID', e.paycheckGroupingID ? upUuid(e.paycheckGroupingID) : undefined);
  out['heldForNextMonth'] = e.heldForNextMonth;
  out['tombstone'] = e.tombstone;
  out['updatedAt'] = isoToSwiftDate(e.updatedAt);
  return out;
}

export function encodeFundState(f: FundState): Obj {
  const out: Obj = {
    id: upUuid(f.id),
    isFund: f.isFund,
  };
  putOpt(out, 'targetAmount', f.targetAmount);
  if (f.dueDate !== undefined) out['dueDate'] = isoToSwiftDate(f.dueDate);
  out['isFavorite'] = f.isFavorite;
  out['tombstone'] = f.tombstone;
  putOpt(out, 'cadence', f.cadence);
  putOpt(out, 'behavior', f.behavior);
  if (f.targetDate !== undefined) out['targetDate'] = isoToSwiftDate(f.targetDate);
  putOpt(out, 'weeklyAmount', f.weeklyAmount);
  out['updatedAt'] = isoToSwiftDate(f.updatedAt);
  return out;
}

export const encodeFund = encodeFundState;

export function encodeMonthDescriptor(m: MonthDescriptor): Obj {
  const out: Obj = {
    monthKey: m.monthKey,
    state: m.state,
    createdAt: isoToSwiftDate(m.createdAt),
  };
  if (m.closedAt !== undefined) out['closedAt'] = isoToSwiftDate(m.closedAt);
  putOpt(out, 'rolloverFrom', m.rolloverFrom);
  out['updatedAt'] = isoToSwiftDate(m.updatedAt);
  if (m.reopenedAt !== undefined) out['reopenedAt'] = isoToSwiftDate(m.reopenedAt);
  putOpt(out, 'reopenedBy', m.reopenedBy);
  return out;
}

export const encodeMonth = encodeMonthDescriptor;

// OutboxChange builders -> {change, entity} sealed fragments.
export type Change =
  | { kind: 'income'; cents: number }
  | { kind: 'plan'; categoryID: string; cents: number }
  | { kind: 'cover'; from: string; to: string; cents: number }
  | { kind: 'structure'; structure: MonthStructure }
  | { kind: 'transaction'; transaction: Transaction }
  | { kind: 'deleteTransaction'; id: string; at: string }
  | { kind: 'payee'; payee: Payee }
  | { kind: 'payeeAlias'; alias: PayeeAlias }
  | { kind: 'account'; account: Account }
  | { kind: 'incomeExpectation'; expectation: IncomeExpectation }
  | { kind: 'fund'; fund: FundState }
  | { kind: 'month'; month: MonthDescriptor };

export const CHANGE_ENTITY: Record<Change['kind'], string> = {
  income: 'budget',
  plan: 'budget',
  cover: 'budget',
  structure: 'budget',
  transaction: 'transaction',
  deleteTransaction: 'transaction',
  payee: 'payee',
  payeeAlias: 'payee-alias',
  account: 'account',
  incomeExpectation: 'income-expectation',
  fund: 'fund',
  month: 'month',
};

export function encodeChange(c: Change): Obj {
  switch (c.kind) {
    case 'income':
      return { income: { _0: c.cents } };
    case 'plan':
      return { plan: { categoryID: upUuid(c.categoryID), cents: c.cents } };
    case 'cover':
      return { cover: { from: upUuid(c.from), to: upUuid(c.to), cents: c.cents } };
    case 'structure':
      return { structure: { _0: encodeStructure(c.structure) } };
    case 'transaction':
      return { transaction: { _0: encodeTransaction(c.transaction) } };
    case 'deleteTransaction':
      return { deleteTransaction: { id: upUuid(c.id), at: isoToSwiftDate(c.at) } };
    case 'payee':
      return { payee: { _0: encodePayee(c.payee) } };
    case 'payeeAlias':
      return { payeeAlias: { _0: encodePayeeAlias(c.alias) } };
    case 'account':
      return { account: { _0: encodeAccount(c.account) } };
    case 'incomeExpectation':
      return { incomeExpectation: { _0: encodeIncomeExpectation(c.expectation) } };
    case 'fund':
      return { fund: { _0: encodeFundState(c.fund) } };
    case 'month':
      return { month: { _0: encodeMonthDescriptor(c.month) } };
  }
}

// ---------------------------------------------------------------------------
// Decoders: sealed JSON shape -> REST shape. Strictness mirrors the iOS
// Codable tiers: Swift-required fields must be present and correctly typed
// (else null); Swift-defaulted fields (decodeIfPresent ?? default) fall back
// to their default only when the key is absent/null, and a present value of
// the wrong type also fails the decode (null), exactly as Swift throws.

function optUuid(v: unknown): string | undefined {
  return typeof v === 'string' && UUID_RE.test(v) ? lowUuid(v) : undefined;
}

function isFinNum(v: unknown): v is number {
  return typeof v === 'number' && Number.isFinite(v);
}

function isIntNum(v: unknown): v is number {
  return typeof v === 'number' && Number.isInteger(v);
}

// An optional (decodeIfPresent) key counts as present only when it is
// neither undefined nor null (Swift decodes JSON null as nil).
function present(o: Obj, key: string): boolean {
  return o[key] !== undefined && o[key] !== null;
}

const ACCOUNT_KINDS = new Set(['banking', 'cash', 'creditCard']);
const BANKING_SUBTYPES = new Set(['checking', 'savings', 'moneyMarket', 'other']);

export function decodeAccount(o: Obj): Account | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['kind'] !== 'string' || !ACCOUNT_KINDS.has(o['kind'])) return null;
  if (typeof o['nickname'] !== 'string') return null;
  // Strict tiers mirroring Models.swift Account.init(from:) (decodeIfPresent
  // ?? default): a present-but-wrong-type value fails the decode (null);
  // a missing/null key falls back to the default. `institutionName` is
  // likewise strictly typed in Swift (decodeIfPresent(String) ?? "").
  if (present(o, 'institutionName') && typeof o['institutionName'] !== 'string') return null;
  if (present(o, 'startingBalance') && !isIntNum(o['startingBalance'])) return null;
  if (present(o, 'offBudget') && typeof o['offBudget'] !== 'boolean') return null;
  if (present(o, 'tombstone') && typeof o['tombstone'] !== 'boolean') return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  if (present(o, 'closedAt') && !isFinNum(o['closedAt'])) return null;
  const kind = o['kind'] as string;
  const subtypeRaw = o['subtype'];
  if (
    present(o, 'subtype') &&
    (typeof subtypeRaw !== 'string' || !BANKING_SUBTYPES.has(subtypeRaw))
  ) {
    return null;
  }
  // Taxonomy normalization exactly like Account.init in Models.swift:
  // cash ⇒ subtype dropped + institutionName forced ''; creditCard ⇒
  // subtype dropped; banking ⇒ subtype ?? 'other'.
  const a: Account = {
    id: lowUuid(o['id']),
    kind,
    nickname: o['nickname'] as string,
    institutionName:
      kind === 'cash'
        ? ''
        : present(o, 'institutionName')
          ? (o['institutionName'] as string)
          : '',
    startingBalance: present(o, 'startingBalance') ? (o['startingBalance'] as number) : 0,
    offBudget: present(o, 'offBudget') ? (o['offBudget'] as boolean) : false,
    tombstone: present(o, 'tombstone') ? (o['tombstone'] as boolean) : false,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  if (kind === 'banking') {
    a.subtype = typeof subtypeRaw === 'string' && subtypeRaw !== '' ? subtypeRaw : 'other';
  }
  if (present(o, 'closedAt')) a.closedAt = swiftDate(o['closedAt']);
  return a;
}

export function decodePayee(o: Obj): Payee | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['name'] !== 'string') return null;
  // Strict tiers mirroring Models.swift Payee.init(from:) (decodeIfPresent
  // ?? default): present-but-wrong-type fails the decode (null); missing
  // keys take the defaults.
  if (present(o, 'favorite') && typeof o['favorite'] !== 'boolean') return null;
  if (present(o, 'tombstone') && typeof o['tombstone'] !== 'boolean') return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  if (
    present(o, 'defaultCategoryID') &&
    (typeof o['defaultCategoryID'] !== 'string' || !UUID_RE.test(o['defaultCategoryID']))
  ) {
    return null;
  }
  if (
    present(o, 'mergedInto') &&
    (typeof o['mergedInto'] !== 'string' || !UUID_RE.test(o['mergedInto']))
  ) {
    return null;
  }
  const p: Payee = {
    id: lowUuid(o['id']),
    name: o['name'] as string,
    favorite: present(o, 'favorite') ? (o['favorite'] as boolean) : false,
    tombstone: present(o, 'tombstone') ? (o['tombstone'] as boolean) : false,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  if (present(o, 'defaultCategoryID')) p.defaultCategoryID = lowUuid(o['defaultCategoryID'] as string);
  if (present(o, 'mergedInto')) p.mergedInto = lowUuid(o['mergedInto'] as string);
  return p;
}

export function decodePayeeAlias(o: Obj): PayeeAlias | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['payeeID'] !== 'string' || !UUID_RE.test(o['payeeID'])) return null;
  if (typeof o['pattern'] !== 'string') return null;
  if (o['match'] !== 'exact' && o['match'] !== 'contains') return null;
  if (!isIntNum(o['position'])) return null;
  if (!isFinNum(o['updatedAt'])) return null;
  if (typeof o['tombstone'] !== 'boolean') return null;
  return {
    id: lowUuid(o['id']),
    payeeID: lowUuid(o['payeeID']),
    pattern: o['pattern'] as string,
    match: o['match'] as string,
    position: o['position'] as number,
    updatedAt: swiftDate(o['updatedAt']),
    tombstone: o['tombstone'] as boolean,
  };
}

export function decodeTransaction(o: Obj): Transaction | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (!isFinNum(o['date'])) return null;
  if (typeof o['payee'] !== 'string') return null;
  if (!isIntNum(o['amountCents'])) return null;
  if (present(o, 'note') && typeof o['note'] !== 'string') return null;
  if (present(o, 'cleared') && typeof o['cleared'] !== 'boolean') return null;
  if (present(o, 'isOpeningBalance') && typeof o['isOpeningBalance'] !== 'boolean') return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  const t: Transaction = {
    id: lowUuid(o['id']),
    date: swiftDate(o['date']),
    payee: o['payee'] as string,
    amountCents: o['amountCents'] as number,
    note: present(o, 'note') ? (o['note'] as string) : '',
    // iOS decode-missing default for `cleared` is true (Models.swift).
    cleared: present(o, 'cleared') ? (o['cleared'] as boolean) : true,
    isOpeningBalance: present(o, 'isOpeningBalance') ? (o['isOpeningBalance'] as boolean) : false,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  // Optional UUID links: when present they must be valid UUIDs (Swift
  // decodeIfPresent(UUID) throws on a malformed value).
  const optKeys = ['categoryID', 'payeeID', 'accountID', 'transferID', 'transferAccountID'] as const;
  for (const key of optKeys) {
    if (!present(o, key)) continue;
    const v = o[key];
    if (typeof v !== 'string' || !UUID_RE.test(v)) return null;
    t[key] = lowUuid(v);
  }
  if (present(o, 'checkNumber')) {
    if (typeof o['checkNumber'] !== 'string') return null;
    // Models.swift normalizeCheckNumber: trim, cap 32 (code points here),
    // trim again, empty -> omitted.
    const capped = [...(o['checkNumber'] as string).trim()].slice(0, 32).join('').trim();
    if (capped !== '') t.checkNumber = capped;
  }
  if (present(o, 'deletedAt')) {
    if (!isFinNum(o['deletedAt'])) return null;
    t.deletedAt = swiftDate(o['deletedAt']);
  }
  if (present(o, 'importedName')) {
    if (typeof o['importedName'] !== 'string') return null;
    t.importedName = o['importedName'] as string;
  }
  if (present(o, 'splits')) {
    if (!Array.isArray(o['splits'])) return null;
    const splits: TxSplit[] = [];
    for (const s of o['splits'] as unknown[]) {
      // Strict: a malformed split element fails the whole transaction;
      // elements are never skipped.
      if (!isObj(s)) return null;
      if (typeof s['id'] !== 'string' || !UUID_RE.test(s['id'])) return null;
      if (!isIntNum(s['amountCents'])) return null;
      if (typeof s['note'] !== 'string') return null;
      const sp: TxSplit = {
        id: lowUuid(s['id']),
        amountCents: s['amountCents'] as number,
        note: s['note'] as string,
      };
      if (present(s, 'categoryID')) {
        const sc = s['categoryID'];
        if (typeof sc !== 'string' || !UUID_RE.test(sc)) return null;
        sp.categoryID = lowUuid(sc);
      }
      splits.push(sp);
    }
    t.splits = splits;
  }
  return t;
}

export function decodeCategory(o: Obj): BudgetCategory | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['name'] !== 'string') return null;
  if (present(o, 'planned') && !isIntNum(o['planned'])) return null;
  if (present(o, 'spent') && !isIntNum(o['spent'])) return null;
  if (present(o, 'carryover') && typeof o['carryover'] !== 'boolean') return null;
  if (present(o, 'isHidden') && typeof o['isHidden'] !== 'boolean') return null;
  const c: BudgetCategory = {
    id: lowUuid(o['id']),
    name: o['name'] as string,
    planned: present(o, 'planned') ? (o['planned'] as number) : 0,
    spent: present(o, 'spent') ? (o['spent'] as number) : 0,
    carryover: present(o, 'carryover') ? (o['carryover'] as boolean) : false,
    isHidden: present(o, 'isHidden') ? (o['isHidden'] as boolean) : false,
  };
  if (present(o, 'goalDef')) {
    if (typeof o['goalDef'] !== 'string') return null;
    c.goalDef = o['goalDef'] as string;
  }
  if (present(o, 'emoji')) {
    if (typeof o['emoji'] !== 'string') return null;
    const trimmed = (o['emoji'] as string).trim();
    if (trimmed !== '') {
      const first = graphemeFirst(trimmed);
      if (first !== '') c.emoji = first;
    }
  }
  if (present(o, 'colorHex')) {
    if (typeof o['colorHex'] !== 'string') return null;
    const norm = normalizeColorHex(o['colorHex'] as string);
    if (norm !== undefined) c.colorHex = norm;
  }
  return c;
}

export function decodeGroup(o: Obj): CategoryGroup | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['name'] !== 'string') return null;
  if (!Array.isArray(o['categories'])) return null;
  const cats: BudgetCategory[] = [];
  for (const c of o['categories'] as unknown[]) {
    if (!isObj(c)) return null;
    const d = decodeCategory(c);
    if (!d) return null;
    cats.push(d);
  }
  return { id: lowUuid(o['id']), name: o['name'] as string, categories: cats };
}

function decodeMarksStrict(v: unknown): TombstoneMark[] | null {
  if (!Array.isArray(v)) return null;
  const out: TombstoneMark[] = [];
  for (const m of v as unknown[]) {
    if (typeof m === 'string') {
      // Legacy bare-UUID marks decode as infinitely stale.
      if (!UUID_RE.test(m)) return null;
      out.push({ id: lowUuid(m), at: DISTANT_PAST_ISO });
    } else if (isObj(m)) {
      if (typeof m['id'] !== 'string' || !UUID_RE.test(m['id'])) return null;
      if (!isFinNum(m['at'])) return null;
      out.push({ id: lowUuid(m['id']), at: swiftDate(m['at']) });
    } else {
      return null;
    }
  }
  return out;
}

// Legacy tolerant entry point kept for existing callers: malformed marks
// yield []. decodeStructure uses the strict field variant below: absent
// (or null) mark keys decode to [] (Swift decodeIfPresent default), while
// present-but-malformed marks fail the whole payload (null).
export function decodeMarks(v: unknown): TombstoneMark[] {
  return decodeMarksStrict(v) ?? [];
}

function decodeMarksField(o: Obj, key: string): TombstoneMark[] | null {
  if (!present(o, key)) return [];
  return decodeMarksStrict(o[key]);
}

export function decodeStructure(o: Obj): MonthStructure | null {
  if (!isObj(o)) return null;
  if (!Array.isArray(o['groups'])) return null;
  if (!isFinNum(o['updatedAt'])) return null;
  const deletedGroupIDs = decodeMarksField(o, 'deletedGroupIDs');
  if (!deletedGroupIDs) return null;
  const deletedCategoryIDs = decodeMarksField(o, 'deletedCategoryIDs');
  if (!deletedCategoryIDs) return null;
  const groups: CategoryGroup[] = [];
  for (const g of o['groups'] as unknown[]) {
    if (!isObj(g)) return null;
    const d = decodeGroup(g);
    if (!d) return null;
    groups.push(d);
  }
  return {
    groups,
    deletedGroupIDs,
    deletedCategoryIDs,
    updatedAt: swiftDate(o['updatedAt']),
  };
}

export function decodeIncomeExpectation(o: Obj): IncomeExpectation | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['incomeCategoryID'] !== 'string' || !UUID_RE.test(o['incomeCategoryID'])) return null;
  if (typeof o['monthKey'] !== 'string') return null;
  if (typeof o['name'] !== 'string') return null;
  if (!isIntNum(o['expectedAmount'])) return null;
  if (present(o, 'expectedDate') && !isFinNum(o['expectedDate'])) return null;
  if (present(o, 'scheduleID') && (typeof o['scheduleID'] !== 'string' || !UUID_RE.test(o['scheduleID'] as string))) return null;
  if (present(o, 'paycheckGroupingID') && (typeof o['paycheckGroupingID'] !== 'string' || !UUID_RE.test(o['paycheckGroupingID'] as string))) return null;
  if (present(o, 'heldForNextMonth') && typeof o['heldForNextMonth'] !== 'boolean') return null;
  if (present(o, 'tombstone') && typeof o['tombstone'] !== 'boolean') return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  const e: IncomeExpectation = {
    id: lowUuid(o['id']),
    incomeCategoryID: lowUuid(o['incomeCategoryID']),
    monthKey: o['monthKey'] as string,
    name: o['name'] as string,
    expectedAmount: o['expectedAmount'] as number,
    heldForNextMonth: present(o, 'heldForNextMonth') ? (o['heldForNextMonth'] as boolean) : false,
    tombstone: present(o, 'tombstone') ? (o['tombstone'] as boolean) : false,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  if (present(o, 'expectedDate')) e.expectedDate = swiftDate(o['expectedDate']);
  if (present(o, 'scheduleID')) e.scheduleID = lowUuid(o['scheduleID'] as string);
  if (present(o, 'paycheckGroupingID')) e.paycheckGroupingID = lowUuid(o['paycheckGroupingID'] as string);
  return e;
}

export function decodeFundState(o: Obj): FundState | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (present(o, 'isFund') && typeof o['isFund'] !== 'boolean') return null;
  if (present(o, 'isFavorite') && typeof o['isFavorite'] !== 'boolean') return null;
  if (present(o, 'tombstone') && typeof o['tombstone'] !== 'boolean') return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  if (present(o, 'targetAmount') && !isIntNum(o['targetAmount'])) return null;
  if (present(o, 'dueDate') && !isFinNum(o['dueDate'])) return null;
  const f: FundState = {
    id: lowUuid(o['id']),
    isFund: present(o, 'isFund') ? (o['isFund'] as boolean) : false,
    isFavorite: present(o, 'isFavorite') ? (o['isFavorite'] as boolean) : false,
    tombstone: present(o, 'tombstone') ? (o['tombstone'] as boolean) : false,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  if (present(o, 'targetAmount')) f.targetAmount = o['targetAmount'] as number;
  if (present(o, 'dueDate')) f.dueDate = swiftDate(o['dueDate']);
  // Plan-01 fields decode tolerantly in Swift (try?): a type-mismatched
  // targetDate/weeklyAmount falls back to nil instead of failing the row.
  if (present(o, 'targetDate') && isFinNum(o['targetDate'])) f.targetDate = swiftDate(o['targetDate']);
  if (present(o, 'weeklyAmount') && isIntNum(o['weeklyAmount'])) f.weeklyAmount = o['weeklyAmount'] as number;
  // Enum strings decode tolerantly: keep a string as-is, else undefined.
  if (typeof o['cadence'] === 'string') f.cadence = o['cadence'];
  if (typeof o['behavior'] === 'string') f.behavior = o['behavior'];
  return f;
}

export const decodeFund = decodeFundState;

const MONTH_STATES = new Set(['draft', 'open', 'closed']);

export function decodeMonthDescriptor(o: Obj): MonthDescriptor | null {
  if (!isObj(o)) return null;
  if (typeof o['monthKey'] !== 'string') return null;
  if (present(o, 'state') && (typeof o['state'] !== 'string' || !MONTH_STATES.has(o['state'] as string))) return null;
  if (present(o, 'createdAt') && !isFinNum(o['createdAt'])) return null;
  if (present(o, 'updatedAt') && !isFinNum(o['updatedAt'])) return null;
  if (present(o, 'closedAt') && !isFinNum(o['closedAt'])) return null;
  if (present(o, 'reopenedAt') && !isFinNum(o['reopenedAt'])) return null;
  if (present(o, 'rolloverFrom') && typeof o['rolloverFrom'] !== 'string') return null;
  if (present(o, 'reopenedBy') && typeof o['reopenedBy'] !== 'string') return null;
  const m: MonthDescriptor = {
    monthKey: o['monthKey'] as string,
    state: present(o, 'state') ? (o['state'] as MonthDescriptor['state']) : 'open',
    // Swift decodes a missing createdAt as Date() (now); unknowable on the
    // wire, so the distant-past sentinel stands in (see spec).
    createdAt: present(o, 'createdAt') ? swiftDate(o['createdAt']) : DISTANT_PAST_ISO,
    updatedAt: present(o, 'updatedAt') ? swiftDate(o['updatedAt']) : DISTANT_PAST_ISO,
  };
  if (present(o, 'closedAt')) m.closedAt = swiftDate(o['closedAt']);
  if (present(o, 'rolloverFrom')) m.rolloverFrom = o['rolloverFrom'] as string;
  if (present(o, 'reopenedAt')) m.reopenedAt = swiftDate(o['reopenedAt']);
  if (present(o, 'reopenedBy')) m.reopenedBy = o['reopenedBy'] as string;
  return m;
}

export const decodeMonth = decodeMonthDescriptor;

// Decoded sealed change in REST shape; anything else decodes to null and
// is preserved/skipped by the materializer.
export type DecodedChange =
  | { kind: 'income'; cents: number }
  | { kind: 'plan'; categoryID: string; cents: number }
  | { kind: 'cover'; from: string; to: string; cents: number }
  | { kind: 'structure'; structure: MonthStructure }
  | { kind: 'transaction'; transaction: Transaction }
  | { kind: 'deleteTransaction'; id: string; at: string }
  | { kind: 'payee'; payee: Payee }
  | { kind: 'payeeAlias'; alias: PayeeAlias }
  | { kind: 'account'; account: Account }
  | { kind: 'incomeExpectation'; expectation: IncomeExpectation }
  | { kind: 'fund'; fund: FundState }
  | { kind: 'month'; month: MonthDescriptor };

export interface V2Payload {
  monthKey: string;
  entity: string;
  change: DecodedChange;
}

export function decodeChange(o: Obj): DecodedChange | null {
  const keys = Object.keys(o);
  if (keys.length !== 1) return null;
  const k = keys[0] as string;
  const v = o[k];
  if (!isObj(v)) return null;
  const inner = (v as Obj)['_0'];
  switch (k) {
    case 'income':
      return isIntNum(inner) ? { kind: 'income', cents: inner } : null;
    case 'plan': {
      const cid = optUuid(v['categoryID']);
      return cid !== undefined && isIntNum(v['cents'])
        ? { kind: 'plan', categoryID: cid, cents: v['cents'] as number }
        : null;
    }
    case 'cover': {
      const from = optUuid(v['from']);
      const to = optUuid(v['to']);
      return from !== undefined && to !== undefined && isIntNum(v['cents'])
        ? { kind: 'cover', from, to, cents: v['cents'] as number }
        : null;
    }
    case 'structure': {
      if (!isObj(inner)) return null;
      const s = decodeStructure(inner);
      return s ? { kind: 'structure', structure: s } : null;
    }
    case 'transaction': {
      if (!isObj(inner)) return null;
      const t = decodeTransaction(inner);
      return t ? { kind: 'transaction', transaction: t } : null;
    }
    case 'deleteTransaction': {
      const id = optUuid(v['id']);
      return id !== undefined && isFinNum(v['at'])
        ? { kind: 'deleteTransaction', id, at: swiftDate(v['at']) }
        : null;
    }
    case 'payee': {
      if (!isObj(inner)) return null;
      const p = decodePayee(inner);
      return p ? { kind: 'payee', payee: p } : null;
    }
    case 'payeeAlias': {
      if (!isObj(inner)) return null;
      const a = decodePayeeAlias(inner);
      return a ? { kind: 'payeeAlias', alias: a } : null;
    }
    case 'account': {
      if (!isObj(inner)) return null;
      const a = decodeAccount(inner);
      return a ? { kind: 'account', account: a } : null;
    }
    case 'incomeExpectation': {
      if (!isObj(inner)) return null;
      const e = decodeIncomeExpectation(inner);
      return e ? { kind: 'incomeExpectation', expectation: e } : null;
    }
    case 'fund': {
      if (!isObj(inner)) return null;
      const f = decodeFundState(inner);
      return f ? { kind: 'fund', fund: f } : null;
    }
    case 'month': {
      if (!isObj(inner)) return null;
      const m = decodeMonthDescriptor(inner);
      return m ? { kind: 'month', month: m } : null;
    }
    default:
      return null;
  }
}

export function decodePayload(plain: unknown): V2Payload | null {
  if (!isObj(plain)) return null;
  if (typeof plain['change'] !== 'object' || plain['change'] === null) return null;
  const mk = plain['monthKey'];
  let monthKey: string;
  if (mk === undefined) {
    monthKey = ''; // legacy payloads predate the field
  } else if (typeof mk === 'string' && (mk === '' || MONTH_KEY_RE.test(mk))) {
    monthKey = mk;
  } else {
    return null;
  }
  const change = decodeChange(plain['change'] as Obj);
  if (!change) return null;
  return {
    monthKey,
    entity: typeof plain['entity'] === 'string' ? plain['entity'] : 'outbox',
    change,
  };
}

// ---------------------------------------------------------------------------
// Seal / open of V2Payload

export interface SealedPayload {
  nonce: string; // std b64, 12 bytes
  ciphertext: string; // std b64, ct||tag
}

export function sealPayload(
  key: Uint8Array,
  monthKey: string,
  change: Change,
): SealedPayload {
  const payload: Obj = {
    monthKey,
    entity: CHANGE_ENTITY[change.kind],
    change: encodeChange(change),
  };
  const plain = new TextEncoder().encode(JSON.stringify(payload));
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ct = chachaPolyEncrypt(key, nonce, plain);
  return { nonce: encodeB64(nonce), ciphertext: encodeB64(ct) };
}

// authFailed is true iff base64 decoding fails or ChaCha20-Poly1305
// authentication fails (decrypt returns null). A null payload with
// authFailed=false means the envelope decrypted fine but its plaintext is
// not a supported/malformed-free V2 payload (e.g. an unknown change kind
// from a newer client) — callers can skip-and-preserve instead of treating
// it as corruption.
export function openPayloadDetailed(
  key: Uint8Array,
  nonceB64: string,
  ctB64: string,
): { payload: V2Payload | null; authFailed: boolean } {
  const nonce = decodeB64Strict(nonceB64);
  const ct = decodeB64Strict(ctB64);
  if (!nonce || nonce.length !== 12 || !ct) return { payload: null, authFailed: true };
  const plain = chachaPolyDecrypt(key, nonce, ct);
  if (!plain) return { payload: null, authFailed: true };
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(plain));
  } catch {
    return { payload: null, authFailed: false };
  }
  return { payload: decodePayload(parsed), authFailed: false };
}

export function openPayload(
  key: Uint8Array,
  nonceB64: string,
  ciphertextB64: string,
): V2Payload | null {
  return openPayloadDetailed(key, nonceB64, ciphertextB64).payload;
}
