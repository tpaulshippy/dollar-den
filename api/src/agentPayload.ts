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

export function swiftDateToIso(n: number): string {
  return new Date((n + APPLE_EPOCH_UNIX_SEC) * 1000).toISOString();
}

// The iOS distantPast sentinel encodes as -63114076800.
export const DISTANT_PAST_SWIFT = -63114076800;
export const DISTANT_PAST_ISO = swiftDateToIso(DISTANT_PAST_SWIFT);

// Accept ISO strings (and date-only YYYY-MM-DD) for REST date fields.
// Returns canonical millis-Z ISO, or null when unparseable.
export function parseIsoDate(v: unknown): string | null {
  if (typeof v !== 'string' || v.length === 0) return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(v)) {
    const d = new Date(`${v}T00:00:00.000Z`);
    return Number.isNaN(d.getTime()) ? null : d.toISOString();
  }
  const t = Date.parse(v);
  if (Number.isNaN(t)) return null;
  return new Date(t).toISOString();
}

export function isInt(v: unknown): v is number {
  return typeof v === 'number' && Number.isSafeInteger(v);
}

// Omit undefined/null optional values when building sealed objects.
function putOpt(out: Obj, key: string, value: unknown): void {
  if (value !== undefined && value !== null) out[key] = value;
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
  | { kind: 'account'; account: Account };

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
  }
}

// ---------------------------------------------------------------------------
// Decoders: sealed JSON shape -> REST shape (tolerant, mirrors iOS decode
// defaults for the Phase-1 entities).

function str(v: unknown, dflt = ''): string {
  return typeof v === 'string' ? v : dflt;
}

function num(v: unknown, dflt = 0): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : dflt;
}

function bool(v: unknown, dflt = false): boolean {
  return typeof v === 'boolean' ? v : dflt;
}

function optUuid(v: unknown): string | undefined {
  return typeof v === 'string' && UUID_RE.test(v) ? lowUuid(v) : undefined;
}

function swiftDate(v: unknown): string {
  return typeof v === 'number' && Number.isFinite(v)
    ? swiftDateToIso(v)
    : DISTANT_PAST_ISO;
}

export function decodeAccount(o: Obj): Account | null {
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  const a: Account = {
    id: lowUuid(o['id']),
    kind: str(o['kind'], 'banking'),
    nickname: str(o['nickname']),
    institutionName: str(o['institutionName']),
    startingBalance: num(o['startingBalance']),
    offBudget: bool(o['offBudget']),
    tombstone: bool(o['tombstone']),
    updatedAt: swiftDate(o['updatedAt']),
  };
  const subtype = optUuid(o['subtype']) ?? (typeof o['subtype'] === 'string' ? o['subtype'] : undefined);
  if (subtype !== undefined && subtype !== '') a.subtype = subtype;
  if (typeof o['closedAt'] === 'number') a.closedAt = swiftDate(o['closedAt']);
  return a;
}

export function decodePayee(o: Obj): Payee | null {
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  const p: Payee = {
    id: lowUuid(o['id']),
    name: str(o['name']),
    favorite: bool(o['favorite']),
    tombstone: bool(o['tombstone']),
    updatedAt: swiftDate(o['updatedAt']),
  };
  const dc = optUuid(o['defaultCategoryID']);
  if (dc !== undefined) p.defaultCategoryID = dc;
  const mi = optUuid(o['mergedInto']);
  if (mi !== undefined) p.mergedInto = mi;
  return p;
}

export function decodePayeeAlias(o: Obj): PayeeAlias | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['payeeID'] !== 'string' || !UUID_RE.test(o['payeeID'])) return null;
  return {
    id: lowUuid(o['id']),
    payeeID: lowUuid(o['payeeID']),
    pattern: str(o['pattern']),
    match: str(o['match'], 'exact'),
    position: num(o['position']),
    updatedAt: swiftDate(o['updatedAt']),
    tombstone: bool(o['tombstone']),
  };
}

export function decodeTransaction(o: Obj): Transaction | null {
  if (!isObj(o)) return null;
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  if (typeof o['date'] !== 'number') return null;
  if (typeof o['amountCents'] !== 'number') return null;
  const t: Transaction = {
    id: lowUuid(o['id']),
    date: swiftDate(o['date']),
    payee: str(o['payee']),
    amountCents: o['amountCents'] as number,
    note: str(o['note']),
    // iOS decode-missing default for `cleared` is true (Models.swift).
    cleared: bool(o['cleared'], true),
    isOpeningBalance: bool(o['isOpeningBalance']),
    updatedAt: swiftDate(o['updatedAt']),
  };
  const cat = optUuid(o['categoryID']);
  if (cat !== undefined) t.categoryID = cat;
  if (typeof o['checkNumber'] === 'string') t.checkNumber = o['checkNumber'];
  if (typeof o['deletedAt'] === 'number') t.deletedAt = swiftDate(o['deletedAt']);
  const pid = optUuid(o['payeeID']);
  if (pid !== undefined) t.payeeID = pid;
  if (typeof o['importedName'] === 'string') t.importedName = o['importedName'];
  const aid = optUuid(o['accountID']);
  if (aid !== undefined) t.accountID = aid;
  const tid = optUuid(o['transferID']);
  if (tid !== undefined) t.transferID = tid;
  const taid = optUuid(o['transferAccountID']);
  if (taid !== undefined) t.transferAccountID = taid;
  if (Array.isArray(o['splits'])) {
    const splits: TxSplit[] = [];
    for (const s of o['splits'] as unknown[]) {
      if (!isObj(s)) continue;
      if (typeof s['id'] !== 'string' || !UUID_RE.test(s['id'])) continue;
      const sp: TxSplit = {
        id: lowUuid(s['id']),
        amountCents: num(s['amountCents']),
        note: str(s['note']),
      };
      const sc = optUuid(s['categoryID']);
      if (sc !== undefined) sp.categoryID = sc;
      splits.push(sp);
    }
    t.splits = splits;
  }
  return t;
}

export function decodeCategory(o: Obj): BudgetCategory | null {
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  const c: BudgetCategory = {
    id: lowUuid(o['id']),
    name: str(o['name']),
    planned: num(o['planned']),
    spent: num(o['spent']),
    carryover: bool(o['carryover']),
    isHidden: bool(o['isHidden']),
  };
  if (typeof o['goalDef'] === 'string') c.goalDef = o['goalDef'];
  if (typeof o['emoji'] === 'string') c.emoji = o['emoji'];
  if (typeof o['colorHex'] === 'string') c.colorHex = o['colorHex'];
  return c;
}

export function decodeGroup(o: Obj): CategoryGroup | null {
  if (typeof o['id'] !== 'string' || !UUID_RE.test(o['id'])) return null;
  const cats: BudgetCategory[] = [];
  if (Array.isArray(o['categories'])) {
    for (const c of o['categories'] as unknown[]) {
      if (!isObj(c)) continue;
      const d = decodeCategory(c);
      if (d) cats.push(d);
    }
  }
  return { id: lowUuid(o['id']), name: str(o['name']), categories: cats };
}

export function decodeMarks(v: unknown): TombstoneMark[] {
  if (!Array.isArray(v)) return [];
  const out: TombstoneMark[] = [];
  for (const m of v as unknown[]) {
    if (typeof m === 'string' && UUID_RE.test(m)) {
      out.push({ id: lowUuid(m), at: DISTANT_PAST_ISO });
    } else if (isObj(m) && typeof m['id'] === 'string' && UUID_RE.test(m['id'])) {
      out.push({ id: lowUuid(m['id']), at: swiftDate(m['at']) });
    }
  }
  return out;
}

export function decodeStructure(o: Obj): MonthStructure | null {
  const groups: CategoryGroup[] = [];
  if (Array.isArray(o['groups'])) {
    for (const g of o['groups'] as unknown[]) {
      if (!isObj(g)) continue;
      const d = decodeGroup(g);
      if (d) groups.push(d);
    }
  }
  return {
    groups,
    deletedGroupIDs: decodeMarks(o['deletedGroupIDs']),
    deletedCategoryIDs: decodeMarks(o['deletedCategoryIDs']),
    updatedAt: swiftDate(o['updatedAt']),
  };
}

// Decoded sealed change in REST shape (Phase-1 entities only; anything else
// decodes to null and is preserved/skipped by the materializer).
export type DecodedChange =
  | { kind: 'income'; cents: number }
  | { kind: 'plan'; categoryID: string; cents: number }
  | { kind: 'cover'; from: string; to: string; cents: number }
  | { kind: 'structure'; structure: MonthStructure }
  | { kind: 'transaction'; transaction: Transaction }
  | { kind: 'deleteTransaction'; id: string; at: string }
  | { kind: 'payee'; payee: Payee }
  | { kind: 'payeeAlias'; alias: PayeeAlias }
  | { kind: 'account'; account: Account };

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
      return typeof inner === 'number' ? { kind: 'income', cents: inner } : null;
    case 'plan': {
      const cid = optUuid(v['categoryID']);
      return cid !== undefined && typeof v['cents'] === 'number'
        ? { kind: 'plan', categoryID: cid, cents: v['cents'] as number }
        : null;
    }
    case 'cover': {
      const from = optUuid(v['from']);
      const to = optUuid(v['to']);
      return from !== undefined && to !== undefined && typeof v['cents'] === 'number'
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
      return id !== undefined && typeof v['at'] === 'number'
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
    default:
      return null;
  }
}

export function decodePayload(plain: unknown): V2Payload | null {
  if (!isObj(plain)) return null;
  if (typeof plain['change'] !== 'object' || plain['change'] === null) return null;
  const change = decodeChange(plain['change'] as Obj);
  if (!change) return null;
  return {
    monthKey: typeof plain['monthKey'] === 'string' ? plain['monthKey'] : '',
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

export function openPayload(
  key: Uint8Array,
  nonceB64: string,
  ciphertextB64: string,
): V2Payload | null {
  const nonce = decodeB64Strict(nonceB64);
  const ct = decodeB64Strict(ciphertextB64);
  if (!nonce || nonce.length !== 12 || !ct) return null;
  const plain = chachaPolyDecrypt(key, nonce, ct);
  if (!plain) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(plain));
  } catch {
    return null;
  }
  return decodePayload(parsed);
}
