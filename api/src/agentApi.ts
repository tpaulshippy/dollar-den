// Agent REST API (issue #33): plaintext read/write for enrolled agent
// devices over the existing blind envelope store.
//
// TRUST MODEL (deliberate, documented in api/AGENT.md and README): for
// agent requests only, this Worker decrypts envelopes in memory using the
// household secret (syncCode) the agent presents per request. Keys and
// plaintext are memory-only: never persisted to D1, never logged, and
// discarded when the request ends (the one exception is the ephemeral
// in-isolate materialization cache in agentState.ts — runtime state only,
// never at rest). iOS sync routes are untouched and remain blind.
//
// AUTH per request (all on every /agent route):
//   1. Existing Ed25519 device signature (x-device-id/-ts/-sig over
//      METHOD\npath+query\nts\nhex(SHA256(body)), replay-guarded) via
//      authenticateDevice — revoked devices fail here with 401.
//   2. Household secret presentation, bound into a second signature:
//      `x-household-secret` is either a `kc3.` invite (carries householdId
//      + syncCode) or 64-hex syncCode + `x-household-id` UUID header;
//      `x-agent-sig` is the device Ed25519 signature over
//      `agent\nMETHOD\npath+query\nts\nhex(SHA256(syncCodeBytes))`.
//      Capturing the secret header alone does not replay (ts guard) and
//      forging the binding signature needs the device key.
//   3. Worker derives householdHash/kid from (syncCode, householdId) and
//      requires the device binding == derived hash (403
//      household-mismatch otherwise — the same answer for a wrong secret
//      and a wrong household, no oracle). The 64-hex hash alone still
//      grants nothing: it is never accepted as a credential here.
//
// WRITES seal new envelopes (fresh random envelope ids, server-stamped
// updatedAt strictly newer than the row's current clock) through the same
// LWW upsert as PUT /sync/:hash. Deletes are sealed tombstones, never
// transport deletes.
//
// Responses mirror worker.js: {status:"ok",data} / {status:"error",reason}.

import { authenticateDevice } from './deviceAuth.js';
import { getBinding } from './devices.js';
import { validateE2EPushBatch } from './e2e.js';
import { storeEnvelopes } from './envelopeStore.js';
import {
  decodeB64Strict,
  sha256Hex,
} from './agentCrypto.ts';
import {
  deriveHouseholdHash,
  deriveKid,
  parseKc3Invite,
  parseSyncCodeHex,
} from './agentIdentity.ts';
import {
  type Account,
  type BudgetCategory,
  type CategoryGroup,
  type Change,
  type MonthStructure,
  type Obj,
  type Payee,
  type PayeeAlias,
  type TombstoneMark,
  type Transaction,
  type TxSplit,
  UUID_RE,
  isInt,
  isObj,
  lowUuid,
  parseIsoDate,
  sealPayload,
  upUuid,
} from './agentPayload.ts';
import {
  type HouseholdState,
  HouseholdTooLargeError,
  computeSpent,
  invalidateStateCache,
  loadState,
  monthOfDate,
} from './agentState.ts';

const MAX_BODY_BYTES = 1_048_576;
const MONTH_KEY_RE = /^\d{4}-(0[1-9]|1[0-2])$/;
const KINDS = new Set(['banking', 'cash', 'creditCard']);
const SUBTYPES = new Set(['checking', 'savings', 'moneyMarket', 'other']);
const MATCHES = new Set(['exact', 'contains']);

interface Ctx {
  deviceId: string;
  syncCode: Uint8Array;
  householdId: string;
  householdHash: string;
  kid: string;
}

class HttpError extends Error {
  status: number;
  reason: string;
  constructor(status: number, reason: string) {
    super(reason);
    this.status = status;
    this.reason = reason;
  }
}

function fail(status: number, reason: string): never {
  throw new HttpError(status, reason);
}

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

const ok = (data: unknown, status = 200) => json({ status: 'ok', data }, status);
const err = (reason: string, status = 400) => json({ status: 'error', reason }, status);

// ---------------------------------------------------------------------------
// Auth

function routedPathAndQuery(req: Request): string {
  const url = new URL(req.url);
  let p = url.pathname.replace(/\/+$/, '') || '/';
  if (p === '/api' || p.startsWith('/api/')) p = p.slice(4) || '/';
  return p + url.search;
}

async function authenticateAgent(req: Request, env: { DB: unknown }): Promise<Ctx> {
  const auth = await authenticateDevice(req, env as never);
  if (!auth) fail(401, 'unauthorized');

  const secretHeader = req.headers.get('x-household-secret');
  if (!secretHeader) fail(401, 'unauthorized');
  let syncCode: Uint8Array | null = null;
  let householdId = '';
  if (secretHeader.startsWith('kc3.')) {
    const parsed = parseKc3Invite(secretHeader);
    if (!parsed) fail(401, 'unauthorized');
    syncCode = parsed.syncCode;
    householdId = parsed.householdId;
  } else {
    syncCode = parseSyncCodeHex(secretHeader.trim());
    const hid = req.headers.get('x-household-id') ?? '';
    if (!syncCode || !UUID_RE.test(hid)) fail(401, 'unauthorized');
    householdId = hid;
  }

  // Second signature binding the secret into this exact request.
  const ts = req.headers.get('x-device-ts') ?? '';
  const agentSigB64 = req.headers.get('x-agent-sig');
  const agentSig = agentSigB64 ? decodeB64Strict(agentSigB64) : null;
  if (!agentSig || agentSig.length !== 64) fail(401, 'unauthorized');
  const pub = decodeB64Strict((auth.row as { public_key: string }).public_key);
  if (!pub || pub.length !== 32) fail(401, 'unauthorized');
  let key: CryptoKey;
  try {
    key = await crypto.subtle.importKey('raw', pub, { name: 'Ed25519' }, false, ['verify']);
  } catch {
    fail(401, 'unauthorized');
  }
  const canonical = `agent\n${req.method.toUpperCase()}\n${routedPathAndQuery(req)}\n${ts}\n${await sha256Hex(syncCode as Uint8Array)}`;
  let verified = false;
  try {
    verified = await crypto.subtle.verify(
      { name: 'Ed25519' },
      key as CryptoKey,
      agentSig,
      new TextEncoder().encode(canonical),
    );
  } catch {
    verified = false;
  }
  if (!verified) fail(401, 'unauthorized');

  const householdHash = await deriveHouseholdHash(syncCode as Uint8Array, householdId);
  const binding = await getBinding(env.DB as never, auth.deviceId);
  if (binding !== householdHash) fail(403, 'household-mismatch');
  const kid = await deriveKid(syncCode as Uint8Array);
  return {
    deviceId: auth.deviceId,
    syncCode: syncCode as Uint8Array,
    householdId,
    householdHash,
    kid,
  };
}

// ---------------------------------------------------------------------------
// Validation helpers

function bodyObj(v: unknown): Obj {
  if (!isObj(v)) fail(400, 'invalid-payload');
  return v as Obj;
}

function optUuidField(body: Obj, key: string): string | undefined {
  const v = body[key];
  if (v === undefined) return undefined;
  if (typeof v !== 'string' || !UUID_RE.test(v)) fail(400, 'invalid-payload');
  return lowUuid(v);
}

function reqString(body: Obj, key: string): string {
  const v = body[key];
  if (typeof v !== 'string') fail(400, 'invalid-payload');
  return v;
}

function optString(body: Obj, key: string): string | undefined {
  const v = body[key];
  if (v === undefined) return undefined;
  if (typeof v !== 'string') fail(400, 'invalid-payload');
  return v;
}

function optBool(body: Obj, key: string, dflt: boolean): boolean {
  const v = body[key];
  if (v === undefined) return dflt;
  if (typeof v !== 'boolean') fail(400, 'invalid-payload');
  return v;
}

function optInt(body: Obj, key: string, dflt: number): number {
  const v = body[key];
  if (v === undefined) return dflt;
  if (!isInt(v)) fail(400, 'invalid-payload');
  return v;
}

function stampAfter(existingIso: string | undefined): string {
  const now = Date.now();
  const ex = existingIso ? Date.parse(existingIso) : 0;
  return new Date(Math.max(now, ex + 1)).toISOString();
}

function newId(body: Obj): string {
  const v = body['id'];
  if (v === undefined) return crypto.randomUUID();
  if (typeof v !== 'string' || !UUID_RE.test(v)) fail(400, 'invalid-payload');
  return lowUuid(v);
}

function normalizeColorHex(v: string): string | undefined {
  const s = v.replace(/^#/, '').toUpperCase();
  return /^[0-9A-F]{6}$/.test(s) ? s : undefined;
}

// ---------------------------------------------------------------------------
// Write path: seal + store through the shared LWW upsert

async function sealAndStore(
  env: { DB: unknown },
  ctx: Ctx,
  items: { monthKey: string; change: Change }[],
): Promise<string[]> {
  const updatedAt = new Date().toISOString();
  const envelopes = items.map(item => {
    const sealed = sealPayload(ctx.syncCode, item.monthKey, item.change);
    return {
      v: 1,
      alg: 'ChaChaPoly-256',
      kid: ctx.kid,
      householdHash: ctx.householdHash,
      id: upUuid(crypto.randomUUID()),
      entity: 'outbox',
      updatedAt,
      deviceId: upUuid(ctx.deviceId),
      deleted: false,
      nonce: sealed.nonce,
      ciphertext: sealed.ciphertext,
    };
  });
  const batch = validateE2EPushBatch(ctx.householdHash, envelopes);
  const stored = await storeEnvelopes(env.DB as never, ctx.householdHash, batch);
  invalidateStateCache(env.DB as object, ctx.householdHash);
  if (stored.length !== envelopes.length) fail(409, 'write-conflict');
  return stored;
}

async function freshState(env: { DB: unknown }, ctx: Ctx): Promise<HouseholdState> {
  return loadState(env.DB as never, ctx.householdHash, ctx.syncCode, { fresh: true });
}

async function readState(env: { DB: unknown }, ctx: Ctx): Promise<HouseholdState> {
  return loadState(env.DB as never, ctx.householdHash, ctx.syncCode);
}

// ---------------------------------------------------------------------------
// Entity body parsers (REST -> domain)

function parseAccountBody(body: Obj, base: Account | null): Account {
  const isCreate = base === null;
  const kind = body['kind'] !== undefined ? reqString(body, 'kind') : base?.kind;
  if (kind === undefined || !KINDS.has(kind)) fail(400, 'invalid-payload');
  const nickname = body['nickname'] !== undefined ? reqString(body, 'nickname') : base?.nickname;
  if (nickname === undefined) fail(400, 'invalid-payload');

  let institutionName = base?.institutionName ?? '';
  if (body['institutionName'] !== undefined) {
    institutionName = reqString(body, 'institutionName');
    // institutionName is immutable after creation (issue Phase 1).
    if (base && institutionName !== base.institutionName) fail(400, 'immutable-field');
  }

  let subtype: string | undefined = base?.subtype;
  if (body['subtype'] !== undefined) {
    const st = optString(body, 'subtype');
    if (st === undefined || !SUBTYPES.has(st)) fail(400, 'invalid-payload');
    subtype = st;
  }
  if (kind === 'banking') {
    if (subtype === undefined) fail(400, 'invalid-payload');
  } else {
    subtype = undefined;
    if (kind === 'cash') institutionName = base ? institutionName : '';
  }

  const account: Account = {
    id: base?.id ?? newId(body),
    kind,
    nickname,
    institutionName,
    startingBalance: body['startingBalance'] !== undefined ? optInt(body, 'startingBalance', 0) : (base?.startingBalance ?? 0),
    offBudget: optBool(body, 'offBudget', base?.offBudget ?? false),
    tombstone: optBool(body, 'tombstone', base?.tombstone ?? false),
    updatedAt: stampAfter(base?.updatedAt),
  };
  if (subtype !== undefined) account.subtype = subtype;
  if (body['closedAt'] !== undefined) {
    if (body['closedAt'] === null) {
      // explicit clear
    } else {
      const parsed = parseIsoDate(body['closedAt']);
      if (!parsed) fail(400, 'invalid-payload');
      account.closedAt = parsed;
    }
  } else if (base?.closedAt !== undefined) {
    account.closedAt = base.closedAt;
  }
  void isCreate;
  return account;
}

function parsePayeeBody(body: Obj, base: Payee | null): Payee {
  const name = body['name'] !== undefined ? reqString(body, 'name') : base?.name;
  if (name === undefined || name.trim() === '') fail(400, 'invalid-payload');
  const payee: Payee = {
    id: base?.id ?? newId(body),
    name,
    favorite: optBool(body, 'favorite', base?.favorite ?? false),
    tombstone: optBool(body, 'tombstone', base?.tombstone ?? false),
    updatedAt: stampAfter(base?.updatedAt),
  };
  if (body['defaultCategoryID'] === null) {
    // explicit clear
  } else {
    const dc = body['defaultCategoryID'] !== undefined ? optUuidField(body, 'defaultCategoryID') : base?.defaultCategoryID;
    if (dc !== undefined) payee.defaultCategoryID = dc;
  }
  if (body['mergedInto'] === null) {
    // explicit clear
  } else {
    const mi = body['mergedInto'] !== undefined ? optUuidField(body, 'mergedInto') : base?.mergedInto;
    if (mi !== undefined) payee.mergedInto = mi;
  }
  return payee;
}

function parseSplits(v: unknown): TxSplit[] {
  if (!Array.isArray(v)) fail(400, 'invalid-payload');
  return (v as unknown[]).map(s => {
    if (!isObj(s)) fail(400, 'invalid-payload');
    const split: TxSplit = {
      id: typeof s['id'] === 'string' && UUID_RE.test(s['id']) ? lowUuid(s['id']) : crypto.randomUUID(),
      amountCents: isInt(s['amountCents']) ? (s['amountCents'] as number) : fail(400, 'invalid-payload'),
      note: typeof s['note'] === 'string' ? s['note'] : '',
    };
    if (s['categoryID'] !== undefined && s['categoryID'] !== null) {
      if (typeof s['categoryID'] !== 'string' || !UUID_RE.test(s['categoryID'])) fail(400, 'invalid-payload');
      split.categoryID = lowUuid(s['categoryID']);
    }
    return split;
  });
}

function parseTransactionBody(body: Obj, base: Transaction | null): { tx: Transaction; monthKey: string } {
  const dateRaw = body['date'] !== undefined ? body['date'] : base?.date;
  const date = parseIsoDate(dateRaw);
  if (!date) fail(400, 'invalid-payload');
  const amountCents = body['amountCents'] !== undefined ? optInt(body, 'amountCents', 0) : base?.amountCents;
  if (amountCents === undefined) fail(400, 'invalid-payload');

  const tx: Transaction = {
    id: base?.id ?? newId(body),
    date,
    payee: body['payee'] !== undefined ? reqString(body, 'payee') : (base?.payee ?? ''),
    amountCents,
    note: body['note'] !== undefined ? optString(body, 'note') ?? '' : (base?.note ?? ''),
    cleared: optBool(body, 'cleared', base?.cleared ?? false),
    isOpeningBalance: optBool(body, 'isOpeningBalance', base?.isOpeningBalance ?? false),
    updatedAt: stampAfter(base?.updatedAt),
  };

  const clearable = ['categoryID', 'payeeID', 'accountID', 'transferID', 'transferAccountID'] as const;
  for (const key of clearable) {
    if (body[key] === null) continue; // explicit clear
    const v = body[key] !== undefined ? optUuidField(body, key) : base?.[key];
    if (v !== undefined) tx[key] = v;
  }
  if (body['checkNumber'] === null) {
    // clear
  } else if (body['checkNumber'] !== undefined) {
    const cn = optString(body, 'checkNumber');
    if (cn !== undefined) tx.checkNumber = cn.trim().slice(0, 32);
  } else if (base?.checkNumber !== undefined) {
    tx.checkNumber = base.checkNumber;
  }
  if (body['importedName'] === null) {
    // clear
  } else if (body['importedName'] !== undefined) {
    const im = optString(body, 'importedName');
    if (im !== undefined) tx.importedName = im;
  } else if (base?.importedName !== undefined) {
    tx.importedName = base.importedName;
  }
  if (body['deletedAt'] !== undefined && body['deletedAt'] !== null) {
    const parsed = parseIsoDate(body['deletedAt']);
    if (!parsed) fail(400, 'invalid-payload');
    tx.deletedAt = parsed;
  } else if (body['deletedAt'] === undefined && base?.deletedAt !== undefined) {
    tx.deletedAt = base.deletedAt;
  }

  if (body['splits'] !== undefined) {
    if (body['splits'] === null) {
      // explicit clear
    } else {
      tx.splits = parseSplits(body['splits']);
    }
  } else if (base?.splits !== undefined) {
    tx.splits = base.splits;
  }
  if (tx.splits && tx.splits.length > 0) {
    if (tx.isOpeningBalance) fail(400, 'invalid-splits');
    const sum = tx.splits.reduce((a, s) => a + s.amountCents, 0);
    if (sum !== tx.amountCents) fail(400, 'invalid-splits');
    // iOS forces parent categoryID nil when split (BudgetStore).
    delete tx.categoryID;
  }

  let monthKey = monthOfDate(date);
  if (body['monthKey'] !== undefined) {
    if (typeof body['monthKey'] !== 'string' || !MONTH_KEY_RE.test(body['monthKey'])) fail(400, 'invalid-payload');
    monthKey = body['monthKey'];
  }
  return { tx, monthKey };
}

function parseMarks(v: unknown): TombstoneMark[] {
  if (v === undefined) return [];
  if (!Array.isArray(v)) fail(400, 'invalid-payload');
  return (v as unknown[]).map(m => {
    if (typeof m === 'string' && UUID_RE.test(m)) {
      return { id: lowUuid(m), at: new Date().toISOString() };
    }
    if (isObj(m) && typeof m['id'] === 'string' && UUID_RE.test(m['id'])) {
      const parsed = parseIsoDate(m['at']);
      return { id: lowUuid(m['id']), at: parsed ?? new Date().toISOString() };
    }
    return fail(400, 'invalid-payload');
  });
}

function parseStructureBody(body: Obj, nowIso: string): MonthStructure {
  if (!Array.isArray(body['groups'])) fail(400, 'invalid-payload');
  const groups: CategoryGroup[] = (body['groups'] as unknown[]).map(g => {
    if (!isObj(g)) fail(400, 'invalid-payload');
    if (typeof g['id'] !== 'string' || !UUID_RE.test(g['id'])) fail(400, 'invalid-payload');
    if (typeof g['name'] !== 'string') fail(400, 'invalid-payload');
    const catsRaw = g['categories'] === undefined ? [] : g['categories'];
    if (!Array.isArray(catsRaw)) fail(400, 'invalid-payload');
    const categories: BudgetCategory[] = (catsRaw as unknown[]).map(c => {
      if (!isObj(c)) fail(400, 'invalid-payload');
      if (typeof c['id'] !== 'string' || !UUID_RE.test(c['id'])) fail(400, 'invalid-payload');
      if (typeof c['name'] !== 'string') fail(400, 'invalid-payload');
      const cat: BudgetCategory = {
        id: lowUuid(c['id']),
        name: c['name'],
        planned: isInt(c['planned']) ? (c['planned'] as number) : 0,
        spent: isInt(c['spent']) ? (c['spent'] as number) : 0,
        carryover: typeof c['carryover'] === 'boolean' ? c['carryover'] : false,
        isHidden: typeof c['isHidden'] === 'boolean' ? c['isHidden'] : false,
      };
      if (typeof c['goalDef'] === 'string') cat.goalDef = c['goalDef'];
      if (typeof c['emoji'] === 'string' && c['emoji'] !== '') cat.emoji = [...c['emoji']][0];
      if (typeof c['colorHex'] === 'string') {
        const norm = normalizeColorHex(c['colorHex']);
        if (norm !== undefined) cat.colorHex = norm;
      }
      return cat;
    });
    return { id: lowUuid(g['id']), name: g['name'] as string, categories };
  });
  return {
    groups,
    deletedGroupIDs: parseMarks(body['deletedGroupIDs']),
    deletedCategoryIDs: parseMarks(body['deletedCategoryIDs']),
    updatedAt: nowIso,
  };
}

function budgetView(state: HouseholdState, monthKey: string): Obj | null {
  const b = state.budgets.get(monthKey);
  if (!b) return null;
  const spent = computeSpent(state, monthKey);
  const structure = b.structure;
  const groups: CategoryGroup[] = structure
    ? structure.groups.map(g => ({
        ...g,
        categories: g.categories.map(c => ({ ...c, spent: spent.get(c.id) ?? 0 })),
      }))
    : [];
  return {
    monthKey,
    plannedIncome: b.plannedIncome,
    groups,
    deletedGroupIDs: structure?.deletedGroupIDs ?? [],
    deletedCategoryIDs: structure?.deletedCategoryIDs ?? [],
    structureUpdatedAt: structure?.updatedAt ?? null,
  };
}

// ---------------------------------------------------------------------------
// Route handlers

async function handleAccounts(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null,
): Promise<Response> {
  if (seg.length === 0) {
    if (method === 'GET') {
      const state = await readState(env, ctx);
      const accounts = [...state.accounts.values()]
        .filter(a => !a.tombstone)
        .sort((x, y) => x.nickname.localeCompare(y.nickname) || x.id.localeCompare(y.id));
      return ok({ accounts });
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      const account = parseAccountBody(bodyObj(body), null);
      const existing = state.accounts.get(account.id);
      if (existing && !existing.tombstone) fail(409, 'already-exists');
      account.updatedAt = stampAfter(existing?.updatedAt);
      await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
      return ok({ account }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (!UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (seg.length === 2 && seg[1] === 'close' && method === 'POST') {
    const state = await freshState(env, ctx);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const closedAt = parseIsoDate(bodyObj(body ?? {})['closedAt'] ?? new Date().toISOString()) ?? fail(400, 'invalid-payload');
    const account: Account = { ...existing, closedAt, updatedAt: stampAfter(existing.updatedAt) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    return ok({ account });
  }
  if (seg.length !== 1) fail(404, 'not-found');

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const account = state.accounts.get(lid);
    if (!account || account.tombstone) fail(404, 'not-found');
    return ok({ account });
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const account = parseAccountBody(b, existing);
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    return ok({ account });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const account: Account = {
      ...existing,
      tombstone: true,
      closedAt: existing.closedAt ?? new Date().toISOString(),
      updatedAt: stampAfter(existing.updatedAt),
    };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    return ok({ account });
  }
  return fail(405, 'method-not-allowed');
}

async function handlePayees(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null,
): Promise<Response> {
  if (seg.length === 0) {
    if (method === 'GET') {
      const state = await readState(env, ctx);
      const payees = [...state.payees.values()]
        .filter(p => !p.tombstone)
        .sort((x, y) => x.name.localeCompare(y.name) || x.id.localeCompare(y.id));
      return ok({ payees });
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      const payee = parsePayeeBody(bodyObj(body), null);
      const existing = state.payees.get(payee.id);
      if (existing && !existing.tombstone) fail(409, 'already-exists');
      payee.updatedAt = stampAfter(existing?.updatedAt);
      await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
      return ok({ payee }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (!UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (seg.length === 2 && seg[1] === 'merge' && method === 'POST') {
    const state = await freshState(env, ctx);
    const source = state.payees.get(lid);
    if (!source || source.tombstone) fail(404, 'not-found');
    const into = optUuidField(bodyObj(body), 'intoId') ?? fail(400, 'invalid-payload');
    if (into === lid) fail(400, 'invalid-payload');
    const target = state.payees.get(into);
    if (!target || target.tombstone) fail(404, 'not-found');
    const payee: Payee = { ...source, mergedInto: into, tombstone: true, updatedAt: stampAfter(source.updatedAt) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
    return ok({ payee });
  }
  if (seg.length !== 1) fail(404, 'not-found');

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const payee = state.payees.get(lid);
    if (!payee || payee.tombstone) fail(404, 'not-found');
    return ok({ payee });
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    const existing = state.payees.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const payee = parsePayeeBody(b, existing);
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
    return ok({ payee });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    const existing = state.payees.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const payee: Payee = { ...existing, tombstone: true, updatedAt: stampAfter(existing.updatedAt) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
    return ok({ payee });
  }
  return fail(405, 'method-not-allowed');
}

async function handleAliases(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null, query: URLSearchParams,
): Promise<Response> {
  if (seg.length === 0) {
    if (method === 'GET') {
      const state = await readState(env, ctx);
      const payeeID = query.get('payeeID');
      const aliases = [...state.aliases.values()]
        .filter(a => !a.tombstone && (payeeID === null || a.payeeID === lowUuid(payeeID)))
        .sort((x, y) => x.position - y.position || x.id.localeCompare(y.id));
      return ok({ aliases });
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      const b = bodyObj(body);
      const payeeID = optUuidField(b, 'payeeID') ?? fail(400, 'invalid-payload');
      const payee = state.payees.get(payeeID);
      if (!payee || payee.tombstone) fail(400, 'invalid-payee');
      const pattern = reqString(b, 'pattern');
      if (pattern === '') fail(400, 'invalid-payload');
      const match = b['match'] !== undefined ? reqString(b, 'match') : 'exact';
      if (!MATCHES.has(match)) fail(400, 'invalid-payload');
      const id = newId(b);
      const existing = state.aliases.get(id);
      if (existing && !existing.tombstone) fail(409, 'already-exists');
      const position = b['position'] !== undefined
        ? optInt(b, 'position', 0)
        : [...state.aliases.values()].filter(a => a.payeeID === payeeID && !a.tombstone).length;
      const alias: PayeeAlias = {
        id, payeeID, pattern, match, position,
        tombstone: false,
        updatedAt: stampAfter(existing?.updatedAt),
      };
      await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payeeAlias', alias } }]);
      return ok({ alias }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (seg.length !== 1 || !UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);
  if (method === 'GET') {
    const state = await readState(env, ctx);
    const alias = state.aliases.get(lid);
    if (!alias || alias.tombstone) fail(404, 'not-found');
    return ok({ alias });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    const existing = state.aliases.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const alias: PayeeAlias = { ...existing, tombstone: true, updatedAt: stampAfter(existing.updatedAt) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payeeAlias', alias } }]);
    return ok({ alias });
  }
  return fail(405, 'method-not-allowed');
}

function liveTx(state: HouseholdState, id: string): Transaction | null {
  const t = state.transactions.get(id);
  if (!t || t.deletedAt !== undefined) return null;
  return t;
}

async function handleTransactions(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null, query: URLSearchParams,
): Promise<Response> {
  if (seg.length === 0) {
    if (method === 'GET') {
      const month = query.get('month');
      if (month !== null && !MONTH_KEY_RE.test(month)) fail(400, 'invalid-payload');
      const accountID = query.get('accountID');
      const categoryID = query.get('categoryID');
      const payeeID = query.get('payeeID');
      let limit = 500;
      let offset = 0;
      if (query.get('limit') !== null) {
        if (!/^[0-9]+$/.test(query.get('limit') as string)) fail(400, 'invalid-payload');
        limit = Math.min(Number(query.get('limit')), 1000);
        if (limit < 1) fail(400, 'invalid-payload');
      }
      if (query.get('offset') !== null) {
        if (!/^[0-9]+$/.test(query.get('offset') as string)) fail(400, 'invalid-payload');
        offset = Number(query.get('offset'));
      }
      const state = await readState(env, ctx);
      const all = [...state.transactions.values()]
        .filter(t => t.deletedAt === undefined)
        .filter(t => month === null || (state.txMonth.get(t.id) ?? monthOfDate(t.date)) === month)
        .filter(t => accountID === null || t.accountID === lowUuid(accountID))
        .filter(t => categoryID === null || t.categoryID === lowUuid(categoryID) || (t.splits ?? []).some(s => s.categoryID === lowUuid(categoryID)))
        .filter(t => payeeID === null || t.payeeID === lowUuid(payeeID))
        .sort((x, y) => x.date.localeCompare(y.date) || x.id.localeCompare(y.id));
      return ok({ transactions: all.slice(offset, offset + limit), total: all.length, limit, offset });
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      const { tx, monthKey } = parseTransactionBody(bodyObj(body), null);
      const existing = state.transactions.get(tx.id);
      if (existing && existing.deletedAt === undefined) fail(409, 'already-exists');
      tx.updatedAt = stampAfter(existing?.updatedAt);
      await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'transaction', transaction: tx } }]);
      return ok({ transaction: tx }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (seg.length !== 1 || !UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const tx = liveTx(state, lid);
    if (!tx) fail(404, 'not-found');
    return ok({ transaction: tx });
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    const existing = liveTx(state, lid);
    if (!existing) fail(404, 'not-found');
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const { tx, monthKey } = parseTransactionBody(b, existing);
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'transaction', transaction: tx } }]);
    return ok({ transaction: tx });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    const existing = liveTx(state, lid);
    if (!existing) fail(404, 'not-found');
    const monthKey = state.txMonth.get(lid) ?? monthOfDate(existing.date);
    const at = stampAfter(existing.updatedAt);
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'deleteTransaction', id: lid, at } }]);
    return ok({ deleted: true, id: lid });
  }
  return fail(405, 'method-not-allowed');
}

async function handleBudgets(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null,
): Promise<Response> {
  if (seg.length < 1) fail(404, 'not-found');
  const monthKey = seg[0] as string;
  if (!MONTH_KEY_RE.test(monthKey)) fail(400, 'invalid-month');

  if (seg.length === 1) {
    if (method !== 'GET') fail(405, 'method-not-allowed');
    const state = await readState(env, ctx);
    const view = budgetView(state, monthKey);
    if (!view) fail(404, 'not-found');
    return ok({ budget: view });
  }

  const sub = seg[1] as string;
  if (method !== 'PUT') fail(405, 'method-not-allowed');

  if (sub === 'income') {
    const b = bodyObj(body);
    const cents = b['cents'] !== undefined ? optInt(b, 'cents', 0) : optInt(b, 'plannedIncome', Number.NaN);
    if (!isInt(cents)) fail(400, 'invalid-payload');
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'income', cents } }]);
    return ok({ monthKey, plannedIncome: cents });
  }
  if (sub === 'plan') {
    const b = bodyObj(body);
    const plans: { categoryID: string; cents: number }[] = [];
    if (Array.isArray(b['plans'])) {
      for (const p of b['plans'] as unknown[]) {
        if (!isObj(p)) fail(400, 'invalid-payload');
        const categoryID = optUuidField(p, 'categoryID') ?? fail(400, 'invalid-payload');
        if (!isInt(p['cents'])) fail(400, 'invalid-payload');
        plans.push({ categoryID, cents: p['cents'] as number });
      }
    } else {
      const categoryID = optUuidField(b, 'categoryID') ?? fail(400, 'invalid-payload');
      if (!isInt(b['cents'])) fail(400, 'invalid-payload');
      plans.push({ categoryID, cents: b['cents'] as number });
    }
    if (plans.length === 0) fail(400, 'invalid-payload');
    const state = await freshState(env, ctx);
    const view = budgetView(state, monthKey);
    const known = new Set<string>();
    if (view) {
      for (const g of view['groups'] as CategoryGroup[]) for (const c of g.categories) known.add(c.id);
    }
    for (const p of plans) if (!known.has(p.categoryID)) fail(400, 'unknown-category');
    await sealAndStore(env, ctx, plans.map(p => ({
      monthKey,
      change: { kind: 'plan', categoryID: p.categoryID, cents: p.cents } as Change,
    })));
    return ok({ monthKey, plans });
  }
  if (sub === 'cover') {
    const b = bodyObj(body);
    const from = optUuidField(b, 'from') ?? fail(400, 'invalid-payload');
    const to = optUuidField(b, 'to') ?? fail(400, 'invalid-payload');
    if (from === to || !isInt(b['cents']) || (b['cents'] as number) <= 0) fail(400, 'invalid-payload');
    const cents = b['cents'] as number;
    const state = await freshState(env, ctx);
    const view = budgetView(state, monthKey);
    if (view) {
      const known = new Set<string>();
      for (const g of view['groups'] as CategoryGroup[]) for (const c of g.categories) known.add(c.id);
      if (!known.has(from) || !known.has(to)) fail(400, 'unknown-category');
    }
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'cover', from, to, cents } }]);
    return ok({ monthKey, from, to, cents });
  }
  if (sub === 'structure') {
    const b = bodyObj(body);
    const state = await freshState(env, ctx);
    const existing = state.budgets.get(monthKey)?.structure;
    const structure = parseStructureBody(b, stampAfter(existing?.updatedAt));
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'structure', structure } }]);
    const after = await readState(env, ctx);
    return ok({ budget: budgetView(after, monthKey) });
  }
  return fail(404, 'not-found');
}

// ---------------------------------------------------------------------------
// Entry point (called from worker.js router for /agent/*)

export async function handleAgentRequest(
  req: Request,
  env: { DB: unknown },
  path: string,
): Promise<Response> {
  try {
    const declared = req.headers.get('content-length');
    if (declared !== null) {
      const n = Number(declared);
      if (Number.isFinite(n) && n > MAX_BODY_BYTES) return err('payload-too-large', 413);
    }
    const ctx = await authenticateAgent(req, env);
    const url = new URL(req.url);
    const method = req.method.toUpperCase();
    const seg = path.replace(/^\/agent\/?/, '').split('/').filter(s => s !== '');

    let body: Obj | null = null;
    if (method !== 'GET' && method !== 'DELETE') {
      const text = await req.text();
      if (new TextEncoder().encode(text).length > MAX_BODY_BYTES) return err('payload-too-large', 413);
      if (text.trim() !== '') {
        try {
          body = JSON.parse(text) as Obj;
        } catch {
          return err('invalid-payload', 400);
        }
      } else {
        body = {};
      }
    }

    if (seg[0] === 'accounts') return await handleAccounts(env, ctx, method, seg.slice(1), body);
    if (seg[0] === 'payees') return await handlePayees(env, ctx, method, seg.slice(1), body);
    if (seg[0] === 'payee-aliases') return await handleAliases(env, ctx, method, seg.slice(1), body, url.searchParams);
    if (seg[0] === 'transactions') return await handleTransactions(env, ctx, method, seg.slice(1), body, url.searchParams);
    if (seg[0] === 'budgets') return await handleBudgets(env, ctx, method, seg.slice(1), body);
    return err('not-found', 404);
  } catch (e) {
    if (e instanceof HouseholdTooLargeError) return err('household-too-large', 413);
    if (e instanceof HttpError) return err(e.reason, e.status);
    // Message-only logging per worker.js discipline: never log the error
    // object, request data, keys, or plaintext.
    console.log('Unhandled agent error: ' + String((e as Error)?.message ?? e).slice(0, 200));
    return err('internal-error', 500);
  }
}
