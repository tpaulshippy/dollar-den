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
  sha256,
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
  graphemeFirst,
  isInt,
  isObj,
  lowUuid,
  normalizeColorHex,
  parseCanonicalIso,
  parseIsoDate,
  sealPayload,
  splitsValid,
  upUuid,
} from './agentPayload.ts';
import {
  type HouseholdState,
  HouseholdTooLargeError,
  computeSpent,
  derivedPlannedIncome,
  fundCarryover,
  hasUndecryptable,
  isMonthClosed,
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
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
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

  const secretHeader = (req.headers.get('x-household-secret') ?? '').trim();
  if (!secretHeader) fail(401, 'unauthorized');
  let syncCode: Uint8Array | null = null;
  let householdId = '';
  if (secretHeader.startsWith('kc3.')) {
    const parsed = parseKc3Invite(secretHeader);
    if (!parsed) fail(401, 'unauthorized');
    syncCode = parsed.syncCode;
    householdId = parsed.householdId; // kc3 path keeps the invite string verbatim
  } else {
    syncCode = parseSyncCodeHex(secretHeader);
    const hid = req.headers.get('x-household-id') ?? '';
    if (!syncCode || !UUID_RE.test(hid)) fail(401, 'unauthorized');
    // Hex path: canonicalize to uppercase UUID before deriving the binding
    // hash, so a lowercase x-household-id presents the same household.
    householdId = upUuid(hid);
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

// Monotonic per-isolate stamp guard: every stamp is strictly newer than
// wall clock, every existing clock it succeeds, and every stamp this
// isolate has already issued — rapid successive writes in the same
// millisecond can never reuse (and thus lose LWW to) a clock.
// Per-household monotonic high-water marks (capped): a far-future clock
// in one household must not push every other household's stamps forward.
const lastStampByHousehold = new Map<string, number>();
const MAX_STAMP_HOUSEHOLDS = 1024;

function monotonicStamp(householdHash: string, ...existing: (string | undefined)[]): string {
  const key = householdHash || '';
  let t = Math.max(Date.now(), (lastStampByHousehold.get(key) ?? 0) + 1);
  for (const iso of existing) {
    if (iso === undefined) continue;
    const parsed = Date.parse(iso);
    if (!Number.isNaN(parsed)) t = Math.max(t, parsed + 1);
  }
  if (!lastStampByHousehold.has(key) && lastStampByHousehold.size >= MAX_STAMP_HOUSEHOLDS) {
    const oldest = lastStampByHousehold.keys().next().value;
    if (oldest !== undefined) lastStampByHousehold.delete(oldest);
  }
  lastStampByHousehold.set(key, t);
  return new Date(t).toISOString();
}

function stampAfter(existingIso: string | undefined, householdHash = ''): string {
  return monotonicStamp(householdHash, existingIso);
}

function stampAfter2(a: string | undefined, b: string | undefined, householdHash = ''): string {
  return monotonicStamp(householdHash, a, b);
}

function uuidFromBytes16(bytes: Uint8Array): string {
  const hex = [...bytes].map(b => b.toString(16).padStart(2, '0')).join('').toUpperCase();
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

function newId(body: Obj): string {
  const v = body['id'];
  if (v === undefined) return crypto.randomUUID();
  if (typeof v !== 'string' || !UUID_RE.test(v)) fail(400, 'invalid-payload');
  return lowUuid(v);
}

// normalizeColorHex: imported from agentPayload.ts above (contract const).

// ---------------------------------------------------------------------------
// In-isolate fixed-window rate limit (120/min per ip:deviceId), checked in
// handleAgentRequest BEFORE authentication. Duplicate tiny clientIp helper
// mirroring devices.js.
// ---------------------------------------------------------------------------

function clientIp(req: Request): string {
  return (
    req.headers.get('cf-connecting-ip') ||
    req.headers.get('x-forwarded-for')?.split(',')[0]?.trim() ||
    'unknown'
  );
}

const RATE_LIMIT_PER_MIN = 120;
const RATE_WINDOW_MS = 60_000;
const rateBuckets = new Map<string, { count: number; windowStart: number }>();

const RATE_LIMIT_MAX_KEYS = 2000;

function rateLimitExceeded(req: Request): boolean {
  // Only UUID-shaped device ids key a bucket: arbitrary unshaped values
  // (which cannot authenticate anyway) share the empty-device bucket
  // instead of growing the map with attacker-chosen keys.
  const deviceId = req.headers.get('x-device-id') ?? '';
  const key = `${clientIp(req)}:${UUID_RE.test(deviceId) ? deviceId : ''}`;
  const now = Date.now();
  const bucket = rateBuckets.get(key);
  if (!bucket || now - bucket.windowStart >= RATE_WINDOW_MS) {
    if (!bucket && rateBuckets.size >= RATE_LIMIT_MAX_KEYS) {
      // Opportunistic prune of expired windows on insert, then evict
      // oldest-inserted keys (Map iteration order) to stay capped.
      for (const [k, v] of rateBuckets) {
        if (now - v.windowStart >= RATE_WINDOW_MS) rateBuckets.delete(k);
      }
      while (rateBuckets.size >= RATE_LIMIT_MAX_KEYS) {
        const oldest = rateBuckets.keys().next().value;
        if (oldest === undefined) break;
        rateBuckets.delete(oldest);
      }
    }
    rateBuckets.set(key, { count: 1, windowStart: now });
    return false;
  }
  bucket.count += 1;
  return bucket.count > RATE_LIMIT_PER_MIN;
}

// ---------------------------------------------------------------------------
// Write-path guards
// ---------------------------------------------------------------------------

function assertWritableState(state: HouseholdState): void {
  if (hasUndecryptable(state)) fail(409, 'undecryptable-state');
}

// Reads stay available on a partially-undecryptable household but are
// flagged: `degraded:true` is added to the data payload (only then) so
// callers know the view may be missing envelopes. Writes are refused
// outright above until the missing rows become decryptable again.
function withDegraded<T extends object>(state: HouseholdState, data: T): T & { degraded?: boolean } {
  return hasUndecryptable(state) ? { ...data, degraded: true } : data;
}

function assertMonthOpen(state: HouseholdState, monthKey: string): void {
  if (monthKey !== '' && isMonthClosed(state, monthKey)) fail(409, 'month-closed');
}

// ---------------------------------------------------------------------------
// Write path: seal + store through the shared LWW upsert

const SEAL_BATCH_SIZE = 500;

async function sealAndStore(
  env: { DB: unknown },
  ctx: Ctx,
  // envelopeId (cover opId idempotency): re-sealing the identical
  // content under the identical envelope id upserts the same stored
  // row, so a retried operation applies once.
  items: { monthKey: string; change: Change; envelopeId?: string }[],
): Promise<string[]> {
  if (items.length === 0) fail(400, 'invalid-payload');
  const storedAll: string[] = [];
  for (let off = 0; off < items.length; off += SEAL_BATCH_SIZE) {
    const chunk = items.slice(off, off + SEAL_BATCH_SIZE);
    const updatedAt = new Date().toISOString();
    const envelopes = chunk.map(item => {
      const sealed = sealPayload(ctx.syncCode, item.monthKey, item.change);
      return {
        v: 1,
        alg: 'ChaChaPoly-256',
        kid: ctx.kid,
        householdHash: ctx.householdHash,
        id: item.envelopeId !== undefined ? upUuid(item.envelopeId) : upUuid(crypto.randomUUID()),
        entity: 'outbox',
        updatedAt,
        deviceId: upUuid(ctx.deviceId),
        deleted: false,
        nonce: sealed.nonce,
        ciphertext: sealed.ciphertext,
      };
    });
    let stored: string[];
    try {
      const batch = validateE2EPushBatch(ctx.householdHash, envelopes);
      stored = await storeEnvelopes(env.DB as never, ctx.householdHash, batch);
    } catch (e) {
      // e2e.js validator throws plain {status, message} objects.
      const s = (e as { status?: unknown } | null)?.status;
      const m = (e as { message?: unknown } | null)?.message;
      if (typeof s === 'number' && typeof m === 'string') fail(s, m);
      throw e;
    }
    // No cache invalidation needed: the watermark loader fetches our
    // own just-stored rows incrementally on the verify reload.
    if (stored.length !== envelopes.length) fail(409, 'write-conflict');
    storedAll.push(...stored);
  }
  return storedAll;
}

async function freshState(env: { DB: unknown }, ctx: Ctx): Promise<HouseholdState> {
  return loadState(env.DB as never, ctx.householdHash, ctx.syncCode, { fresh: true });
}

async function readState(env: { DB: unknown }, ctx: Ctx): Promise<HouseholdState> {
  return loadState(env.DB as never, ctx.householdHash, ctx.syncCode);
}

// Post-seal verification: reload state and compare the winning row's
// CONTENT against what we sent (not just its clock — a concurrent
// future-clocked iOS write can win materialization with different
// content despite the envelope-stamp outcome). A mismatch surfaces 409
// write-conflict with the current row/view. A reload that trips the
// household-size cap treats the write as verified (it landed; the
// fresh-state load at handler start already passed the cap) and hands
// back the caller's fallback state for response shaping.
async function verifyOrConflict(
  env: { DB: unknown },
  ctx: Ctx,
  verify: (state: HouseholdState) => { ok: boolean; current: unknown },
  fallbackState?: HouseholdState,
): Promise<{ state: HouseholdState | null; conflict: Response | null }> {
  let state: HouseholdState;
  try {
    state = await readState(env, ctx);
  } catch (e) {
    if (e instanceof HouseholdTooLargeError) {
      return { state: fallbackState ?? null, conflict: null };
    }
    throw e;
  }
  const result = verify(state);
  if (result.ok) return { state, conflict: null };
  return {
    state,
    conflict: json(
      { status: 'error', reason: 'write-conflict', data: { current: result.current ?? null } },
      409,
    ),
  };
}

// Small stable stringify (object keys sorted recursively) for comparing
// nested split arrays content-wise regardless of wire key order.
function stableStringify(v: unknown): string {
  if (v === null || typeof v !== 'object') return JSON.stringify(v) ?? 'null';
  if (Array.isArray(v)) return `[${v.map(stableStringify).join(',')}]`;
  const o = v as Obj;
  const parts = Object.keys(o).sort().map(k => `${JSON.stringify(k)}:${stableStringify(o[k])}`);
  return `{${parts.join(',')}}`;
}

function splitsKey(splits: TxSplit[] | undefined): string {
  return stableStringify((splits ?? []).map(s => ({
    amountCents: s.amountCents,
    categoryID: s.categoryID ?? null,
    id: s.id,
    note: s.note,
  })));
}

function accountMatches(sent: Account, row: Account | undefined): boolean {
  return row !== undefined
    && row.kind === sent.kind
    && row.subtype === sent.subtype
    && row.nickname === sent.nickname
    && row.institutionName === sent.institutionName
    && row.startingBalance === sent.startingBalance
    && row.offBudget === sent.offBudget
    && row.tombstone === sent.tombstone
    && row.closedAt === sent.closedAt;
}

function payeeMatches(sent: Payee, row: Payee | undefined): boolean {
  return row !== undefined
    && row.name === sent.name
    && row.favorite === sent.favorite
    && row.tombstone === sent.tombstone
    && row.defaultCategoryID === sent.defaultCategoryID
    && row.mergedInto === sent.mergedInto;
}

function aliasMatches(sent: PayeeAlias, row: PayeeAlias | undefined): boolean {
  return row !== undefined
    && row.payeeID === sent.payeeID
    && row.pattern === sent.pattern
    && row.match === sent.match
    && row.position === sent.position
    && row.tombstone === sent.tombstone;
}

// Transaction content compare. payee/payeeID are compared only when the
// sent row carries a payeeID: for text-only rows materialization
// synthesizes the link (deterministic payee + canonical name), so the
// winning row legitimately differs there. A sent payeeID survives
// synthesis verbatim; the display string is compared trimmed because
// the linked-name fast path may canonicalize padding.
function txMatches(sent: Transaction, row: Transaction | undefined): boolean {
  if (row === undefined) return false;
  if (
    sent.payeeID !== undefined
    && (row.payeeID !== sent.payeeID || row.payee.trim() !== sent.payee.trim())
  ) {
    return false;
  }
  return row.date === sent.date
    && row.amountCents === sent.amountCents
    && row.note === sent.note
    && row.cleared === sent.cleared
    && row.isOpeningBalance === sent.isOpeningBalance
    && row.categoryID === sent.categoryID
    && row.accountID === sent.accountID
    && row.transferID === sent.transferID
    && row.transferAccountID === sent.transferAccountID
    && row.checkNumber === sent.checkNumber
    && row.deletedAt === sent.deletedAt
    && splitsKey(row.splits) === splitsKey(sent.splits);
}

// Account balance (agent approximation): startingBalance minus every
// non-opening ALIVE transaction on the account (trashed rows excluded,
// matching iOS `currentBalance`; expunged rows are absent from the map
// and likewise do not count). Splits are NOT sliced here: the parent
// amountCents total is subtracted regardless, unlike the iOS month-local
// income-slice abs rule. Documented simplification. (Budget `spent`
// likewise excludes trashed/expunged rows — deleted is gone there too.)
function accountBalance(state: HouseholdState, accountId: string): number {
  const acct = state.accounts.get(accountId);
  if (!acct) return 0;
  let balance = acct.startingBalance;
  for (const tx of state.transactions.values()) {
    if (tx.accountID !== accountId || tx.isOpeningBalance || tx.deletedAt) continue;
    balance -= tx.amountCents;
  }
  return balance;
}

function assertNicknameFree(state: HouseholdState, nickname: string, selfId: string): void {
  const needle = nickname.trim().toLowerCase();
  for (const a of state.accounts.values()) {
    if (a.tombstone || a.id === selfId) continue;
    if (a.nickname.trim().toLowerCase() === needle) fail(409, 'already-exists');
  }
}

// Follow mergedInto forwarding from `intoId` to the live winner payee
// (at most 16 hops). Cycles and over-long chains are client errors
// (400); a chain ending at an absent payee or a final tombstone with
// no forward (404) means there is no live target to merge into.
function resolveMergeTarget(state: HouseholdState, intoId: string, sourceId: string): Payee {
  let currentId = intoId;
  const seen = new Set<string>();
  for (let hops = 0; ; hops += 1) {
    if (seen.has(currentId) || hops > 16) fail(400, 'invalid-payload');
    seen.add(currentId);
    const row = state.payees.get(currentId);
    if (!row) fail(404, 'not-found');
    const current = row as Payee;
    if (!current.tombstone) {
      if (current.id === sourceId) fail(400, 'invalid-payload');
      return current;
    }
    if (current.mergedInto === undefined) fail(404, 'not-found');
    currentId = current.mergedInto as string;
  }
}

// ---------------------------------------------------------------------------
// Entity body parsers (REST -> domain)

function parseAccountBody(body: Obj, base: Account | null, householdHash = ''): Account {
  const isCreate = base === null;
  const kind = body['kind'] !== undefined ? reqString(body, 'kind') : base?.kind;
  if (kind === undefined || !KINDS.has(kind)) fail(400, 'invalid-payload');
  const nickname = (body['nickname'] !== undefined ? reqString(body, 'nickname') : base?.nickname)?.trim();
  if (nickname === undefined || nickname === '') fail(400, 'invalid-payload');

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
    // Cash never carries an institution (after the immutable-field check).
    if (kind === 'cash') institutionName = '';
  }

  const account: Account = {
    id: base?.id ?? newId(body),
    kind,
    nickname,
    institutionName,
    startingBalance: body['startingBalance'] !== undefined ? optInt(body, 'startingBalance', 0) : (base?.startingBalance ?? 0),
    offBudget: optBool(body, 'offBudget', base?.offBudget ?? false),
    tombstone: optBool(body, 'tombstone', base?.tombstone ?? false),
    updatedAt: stampAfter(base?.updatedAt, householdHash),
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

function parsePayeeBody(body: Obj, base: Payee | null, householdHash = ''): Payee {
  const name = (body['name'] !== undefined ? reqString(body, 'name') : base?.name)?.trim();
  if (name === undefined || name === '') fail(400, 'invalid-payload');
  const payee: Payee = {
    id: base?.id ?? newId(body),
    name,
    favorite: optBool(body, 'favorite', base?.favorite ?? false),
    tombstone: optBool(body, 'tombstone', base?.tombstone ?? false),
    updatedAt: stampAfter(base?.updatedAt, householdHash),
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
    if (s['id'] !== undefined && (typeof s['id'] !== 'string' || !UUID_RE.test(s['id']))) {
      fail(400, 'invalid-payload');
    }
    if (s['note'] !== undefined && typeof s['note'] !== 'string') fail(400, 'invalid-payload');
    if (!isInt(s['amountCents'])) fail(400, 'invalid-payload');
    const split: TxSplit = {
      id: s['id'] !== undefined ? lowUuid(s['id'] as string) : crypto.randomUUID(),
      amountCents: s['amountCents'] as number,
      note: typeof s['note'] === 'string' ? s['note'] : '',
    };
    if (s['categoryID'] !== undefined && s['categoryID'] !== null) {
      if (typeof s['categoryID'] !== 'string' || !UUID_RE.test(s['categoryID'])) fail(400, 'invalid-payload');
      split.categoryID = lowUuid(s['categoryID']);
    }
    return split;
  });
}

function parseTransactionBody(
  body: Obj,
  base: Transaction | null,
  existingMonthKey?: string,
  householdHash = '',
): { tx: Transaction; monthKey: string } {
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
    updatedAt: stampAfter(base?.updatedAt, householdHash),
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
    // Trim, cap at 32 code points, trim again (the cap can expose a
    // trailing space), omit when nothing remains — mirroring iOS.
    const capped = [...(cn?.trim() ?? '')].slice(0, 32).join('').trim();
    if (capped !== '') tx.checkNumber = capped;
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
      const parsed = parseSplits(body['splits']);
      if (parsed.length > 0) tx.splits = parsed; // empty array = clear (unset)
    }
  } else if (base?.splits !== undefined && base.splits.length > 0) {
    tx.splits = base.splits;
  }
  if (tx.splits && tx.splits.length > 0) {
    if (!splitsValid(tx.splits, tx.amountCents, {
      isOpeningBalance: tx.isOpeningBalance,
      hasTransfer: tx.transferID !== undefined,
    })) {
      fail(400, 'invalid-splits');
    }
    // iOS forces parent categoryID nil when split (BudgetStore).
    delete tx.categoryID;
  }

  let monthKey: string;
  if (base !== null) {
    // PATCH: the row never moves months. existingMonthKey is required.
    if (existingMonthKey === undefined) fail(400, 'invalid-payload');
    if (body['monthKey'] !== undefined && body['monthKey'] !== existingMonthKey) {
      fail(400, 'invalid-payload');
    }
    monthKey = existingMonthKey;
  } else {
    monthKey = monthOfDate(date);
    if (body['monthKey'] !== undefined) {
      if (typeof body['monthKey'] !== 'string' || !MONTH_KEY_RE.test(body['monthKey'])) fail(400, 'invalid-payload');
      monthKey = body['monthKey'];
    }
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
      if (m['at'] === undefined) {
        return { id: lowUuid(m['id']), at: new Date().toISOString() };
      }
      // A present-but-unparseable (non-canonical) `at` is a client error,
      // never silently replaced with "now" (which would forge a fresh
      // tombstone clock).
      const parsed = parseCanonicalIso(m['at']);
      if (parsed === null) fail(400, 'invalid-payload');
      return { id: lowUuid(m['id']), at: parsed as string };
    }
    return fail(400, 'invalid-payload');
  });
}

function mergeMarks(existing: TombstoneMark[], incoming: TombstoneMark[]): TombstoneMark[] {
  const byId = new Map<string, TombstoneMark>();
  for (const m of [...existing, ...incoming]) {
    const cur = byId.get(m.id);
    if (!cur || m.at > cur.at) byId.set(m.id, m);
  }
  return [...byId.values()];
}

function parseStructureBody(body: Obj, nowIso: string): MonthStructure {
  if (!Array.isArray(body['groups'])) fail(400, 'invalid-payload');
  const groupIds = new Set<string>();
  const categoryIds = new Set<string>();
  const groups: CategoryGroup[] = (body['groups'] as unknown[]).map(g => {
    if (!isObj(g)) fail(400, 'invalid-payload');
    if (typeof g['id'] !== 'string' || !UUID_RE.test(g['id'])) fail(400, 'invalid-payload');
    if (typeof g['name'] !== 'string' || g['name'].trim() === '') fail(400, 'invalid-payload');
    const gid = lowUuid(g['id']);
    if (groupIds.has(gid)) fail(400, 'invalid-payload');
    groupIds.add(gid);
    const catsRaw = g['categories'] === undefined ? [] : g['categories'];
    if (!Array.isArray(catsRaw)) fail(400, 'invalid-payload');
    const categories: BudgetCategory[] = (catsRaw as unknown[]).map(c => {
      if (!isObj(c)) fail(400, 'invalid-payload');
      if (typeof c['id'] !== 'string' || !UUID_RE.test(c['id'])) fail(400, 'invalid-payload');
      if (typeof c['name'] !== 'string' || c['name'].trim() === '') fail(400, 'invalid-payload');
      if (c['planned'] !== undefined && !isInt(c['planned'])) fail(400, 'invalid-payload');
      if (c['spent'] !== undefined && !isInt(c['spent'])) fail(400, 'invalid-payload');
      if (c['carryover'] !== undefined && typeof c['carryover'] !== 'boolean') fail(400, 'invalid-payload');
      if (c['isHidden'] !== undefined && typeof c['isHidden'] !== 'boolean') fail(400, 'invalid-payload');
      if (c['goalDef'] !== undefined && typeof c['goalDef'] !== 'string') fail(400, 'invalid-payload');
      if (c['emoji'] !== undefined && typeof c['emoji'] !== 'string') fail(400, 'invalid-payload');
      const cid = lowUuid(c['id']);
      if (categoryIds.has(cid)) fail(400, 'invalid-payload');
      categoryIds.add(cid);
      const cat: BudgetCategory = {
        id: cid,
        name: c['name'],
        planned: isInt(c['planned']) ? (c['planned'] as number) : 0,
        spent: isInt(c['spent']) ? (c['spent'] as number) : 0,
        carryover: typeof c['carryover'] === 'boolean' ? c['carryover'] : false,
        isHidden: typeof c['isHidden'] === 'boolean' ? c['isHidden'] : false,
      };
      if (typeof c['goalDef'] === 'string') cat.goalDef = c['goalDef'];
      if (typeof c['emoji'] === 'string' && c['emoji'] !== '') {
        const gf = graphemeFirst(c['emoji']);
        if (gf) cat.emoji = gf;
      }
      if (c['colorHex'] !== undefined && typeof c['colorHex'] !== 'string') fail(400, 'invalid-payload');
      if (typeof c['colorHex'] === 'string') {
        const norm = normalizeColorHex(c['colorHex']);
        if (norm !== undefined) cat.colorHex = norm;
      }
      return cat;
    });
    return { id: gid, name: g['name'] as string, categories };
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
        categories: g.categories.map(c => ({
          ...c,
          spent: spent.get(c.id) ?? 0,
          carryover: c.carryover || fundCarryover(state, monthKey, c.id),
        })),
      }))
    : [];
  return {
    monthKey,
    plannedIncome: derivedPlannedIncome(state, monthKey, b.plannedIncome),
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
      return ok(withDegraded(state, { accounts }));
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      assertWritableState(state);
      const account = parseAccountBody(bodyObj(body), null, ctx.householdHash);
      const existing = state.accounts.get(account.id);
      if (existing && !existing.tombstone) fail(409, 'already-exists');
      assertNicknameFree(state, account.nickname, account.id);
      account.updatedAt = stampAfter(existing?.updatedAt, ctx.householdHash);
      // iOS addAccount always appends the opening-balance transaction in the
      // same outbox batch (BudgetStore.addAccount), even at zero: mirror it.
      const b = bodyObj(body);
      let openingMonth = monthOfDate(account.updatedAt);
      if (b['monthKey'] !== undefined) {
        if (typeof b['monthKey'] !== 'string' || !MONTH_KEY_RE.test(b['monthKey'])) fail(400, 'invalid-payload');
        openingMonth = b['monthKey'];
      }
      assertMonthOpen(state, openingMonth);
      const openingTx: Transaction = {
        id: crypto.randomUUID(),
        date: account.updatedAt,
        payee: account.nickname,
        amountCents: account.startingBalance,
        note: 'Starting balance',
        // Opening markers are always cleared on iOS (Models.swift
        // normalization); mirror that so agent reads match the register.
        cleared: true,
        isOpeningBalance: true,
        updatedAt: account.updatedAt,
        accountID: account.id,
      };
      const openingTxId = openingTx.id;
      await sealAndStore(env, ctx, [
        { monthKey: '', change: { kind: 'account', account } },
        { monthKey: openingMonth, change: { kind: 'transaction', transaction: openingTx } },
      ]);
      const { conflict } = await verifyOrConflict(env, ctx, s => {
        const row = s.accounts.get(account.id);
        return {
          // The opening-balance transaction must have landed alongside
          // the account (iOS seals them in one batch).
          ok: accountMatches(account, row) && s.transactions.has(openingTxId),
          current: row ?? null,
        };
      });
      if (conflict) return conflict;
      return ok({ account }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (!UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (seg.length === 2 && seg[1] === 'close' && method === 'POST') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    if (accountBalance(state, lid) !== 0) fail(400, 'nonzero-balance');
    const closedAt = parseIsoDate(bodyObj(body ?? {})['closedAt'] ?? new Date().toISOString()) ?? fail(400, 'invalid-payload');
    const account: Account = { ...existing, closedAt, updatedAt: stampAfter(existing.updatedAt, ctx.householdHash) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.accounts.get(account.id);
      return { ok: accountMatches(account, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ account });
  }
  if (seg.length !== 1) fail(404, 'not-found');

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const account = state.accounts.get(lid);
    if (!account || account.tombstone) fail(404, 'not-found');
    return ok(withDegraded(state, { account }));
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const account = parseAccountBody(b, existing, ctx.householdHash);
    assertNicknameFree(state, account.nickname, lid);
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.accounts.get(account.id);
      return { ok: accountMatches(account, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ account });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.accounts.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    if (accountBalance(state, lid) !== 0) fail(400, 'nonzero-balance');
    const account: Account = {
      ...existing,
      tombstone: true,
      closedAt: existing.closedAt ?? new Date().toISOString(),
      updatedAt: stampAfter(existing.updatedAt, ctx.householdHash),
    };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'account', account } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.accounts.get(account.id);
      return { ok: accountMatches(account, row), current: row ?? null };
    });
    if (conflict) return conflict;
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
      return ok(withDegraded(state, { payees }));
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      assertWritableState(state);
      const payee = parsePayeeBody(bodyObj(body), null, ctx.householdHash);
      const existing = state.payees.get(payee.id);
      if (existing && !existing.tombstone) fail(409, 'already-exists');
      payee.updatedAt = stampAfter(existing?.updatedAt, ctx.householdHash);
      await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
      const { conflict } = await verifyOrConflict(env, ctx, s => {
        const row = s.payees.get(payee.id);
        return { ok: payeeMatches(payee, row), current: row ?? null };
      });
      if (conflict) return conflict;
      return ok({ payee }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (!UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (seg.length === 2 && seg[1] === 'merge' && method === 'POST') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const source = state.payees.get(lid);
    if (!source || source.tombstone) fail(404, 'not-found');
    const into = optUuidField(bodyObj(body), 'intoId') ?? fail(400, 'invalid-payload');
    if (into === lid) fail(400, 'invalid-payload');
    // Follow mergedInto forwarding to the live winner: merging into an
    // already-merged payee means merging into its winner.
    const target = resolveMergeTarget(state, into, lid);
    const resolvedId = target.id;
    const items: { monthKey: string; change: Change }[] = [];
    const movedTxIds: string[] = [];
    let reassignedTransactions = 0;
    for (const tx of state.transactions.values()) {
      if (tx.payeeID !== lid) continue;
      const txMonth = state.txMonth.get(tx.id) ?? monthOfDate(tx.date);
      // Reassigning a transaction out of a closed month would rewrite
      // closed history: refuse the whole merge before sealing.
      if (isMonthClosed(state, txMonth)) fail(409, 'month-closed');
      const moved: Transaction = {
        ...tx,
        payeeID: resolvedId,
        payee: target.name,
        updatedAt: stampAfter(tx.updatedAt, ctx.householdHash),
      };
      items.push({
        monthKey: txMonth,
        change: { kind: 'transaction', transaction: moved },
      });
      movedTxIds.push(tx.id);
      reassignedTransactions += 1;
    }
    let reassignedAliases = 0;
    const movedAliasIds: string[] = [];
    for (const alias of state.aliases.values()) {
      if (alias.tombstone || alias.payeeID !== lid) continue;
      const moved: PayeeAlias = { ...alias, payeeID: resolvedId, updatedAt: stampAfter(alias.updatedAt, ctx.householdHash) };
      items.push({ monthKey: '', change: { kind: 'payeeAlias', alias: moved } });
      movedAliasIds.push(alias.id);
      reassignedAliases += 1;
    }
    const payee: Payee = { ...source, mergedInto: resolvedId, tombstone: true, updatedAt: stampAfter(source.updatedAt, ctx.householdHash) };
    items.push({ monthKey: '', change: { kind: 'payee', payee } });
    await sealAndStore(env, ctx, items);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const loser = s.payees.get(lid);
      const verified = loser !== undefined
        && loser.mergedInto === resolvedId
        && loser.tombstone
        && movedTxIds.every(id => s.transactions.get(id)?.payeeID === resolvedId)
        && movedAliasIds.every(id => s.aliases.get(id)?.payeeID === resolvedId);
      return { ok: verified, current: loser ?? null };
    });
    if (conflict) return conflict;
    return ok({ payee, reassignedTransactions, reassignedAliases });
  }
  if (seg.length !== 1) fail(404, 'not-found');

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const payee = state.payees.get(lid);
    if (!payee || payee.tombstone) fail(404, 'not-found');
    return ok(withDegraded(state, { payee }));
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.payees.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const payee = parsePayeeBody(b, existing, ctx.householdHash);
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.payees.get(payee.id);
      return { ok: payeeMatches(payee, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ payee });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.payees.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const payee: Payee = { ...existing, tombstone: true, updatedAt: stampAfter(existing.updatedAt, ctx.householdHash) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payee', payee } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.payees.get(payee.id);
      return { ok: payeeMatches(payee, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ payee });
  }
  return fail(405, 'method-not-allowed');
}

async function handleAliases(
  env: { DB: unknown }, ctx: Ctx, method: string, seg: string[], body: Obj | null, query: URLSearchParams,
): Promise<Response> {
  if (seg.length === 0) {
    if (method === 'GET') {
      const payeeID = query.get('payeeID');
      if (payeeID !== null && !UUID_RE.test(payeeID)) fail(400, 'invalid-payload');
      const state = await readState(env, ctx);
      const aliases = [...state.aliases.values()]
        .filter(a => !a.tombstone && (payeeID === null || a.payeeID === lowUuid(payeeID)))
        .sort((x, y) => x.position - y.position || x.id.localeCompare(y.id));
      return ok(withDegraded(state, { aliases }));
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      assertWritableState(state);
      const b = bodyObj(body);
      const payeeID = optUuidField(b, 'payeeID') ?? fail(400, 'invalid-payload');
      const payee = state.payees.get(payeeID);
      if (!payee || payee.tombstone) fail(400, 'invalid-payee');
      const pattern = reqString(b, 'pattern').trim();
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
        updatedAt: stampAfter(existing?.updatedAt, ctx.householdHash),
      };
      await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payeeAlias', alias } }]);
      const { conflict } = await verifyOrConflict(env, ctx, s => {
        const row = s.aliases.get(alias.id);
        return { ok: aliasMatches(alias, row), current: row ?? null };
      });
      if (conflict) return conflict;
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
    return ok(withDegraded(state, { alias }));
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = state.aliases.get(lid);
    if (!existing || existing.tombstone) fail(404, 'not-found');
    const alias: PayeeAlias = { ...existing, tombstone: true, updatedAt: stampAfter(existing.updatedAt, ctx.householdHash) };
    await sealAndStore(env, ctx, [{ monthKey: '', change: { kind: 'payeeAlias', alias } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.aliases.get(alias.id);
      return { ok: aliasMatches(alias, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ alias });
  }
  return fail(405, 'method-not-allowed');
}

function rawTx(state: HouseholdState, id: string): Transaction | null {
  // Raw row incl. trashed (deletedAt set); expunged rows are absent.
  return state.transactions.get(id) ?? null;
}

function txMonthOf(state: HouseholdState, tx: Transaction): string {
  return state.txMonth.get(tx.id) ?? monthOfDate(tx.date);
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
      if (accountID !== null && !UUID_RE.test(accountID)) fail(400, 'invalid-payload');
      if (categoryID !== null && !UUID_RE.test(categoryID)) fail(400, 'invalid-payload');
      if (payeeID !== null && !UUID_RE.test(payeeID)) fail(400, 'invalid-payload');
      const trash = query.get('trash');
      if (trash !== null && trash !== 'include' && trash !== 'only') fail(400, 'invalid-payload');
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
        .filter(t => trash === 'include' || (trash === 'only' ? t.deletedAt !== undefined : t.deletedAt === undefined))
        .filter(t => month === null || (state.txMonth.get(t.id) ?? monthOfDate(t.date)) === month)
        .filter(t => accountID === null || t.accountID === lowUuid(accountID))
        .filter(t => categoryID === null || t.categoryID === lowUuid(categoryID) || (t.splits ?? []).some(s => s.categoryID === lowUuid(categoryID)))
        .filter(t => payeeID === null || t.payeeID === lowUuid(payeeID))
        .sort((x, y) => x.date.localeCompare(y.date) || x.id.localeCompare(y.id));
      return ok(withDegraded(state, { transactions: all.slice(offset, offset + limit), total: all.length, limit, offset }));
    }
    if (method === 'POST') {
      const state = await freshState(env, ctx);
      assertWritableState(state);
      const { tx, monthKey } = parseTransactionBody(bodyObj(body), null, undefined, ctx.householdHash);
      assertMonthOpen(state, monthKey);
      const existing = state.transactions.get(tx.id);
      if (existing && existing.deletedAt === undefined) fail(409, 'already-exists');
      tx.updatedAt = stampAfter2(existing?.updatedAt, state.txTombstones.get(tx.id), ctx.householdHash);
      await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'transaction', transaction: tx } }]);
      const { conflict } = await verifyOrConflict(env, ctx, s => {
        const row = s.transactions.get(tx.id);
        return { ok: txMatches(tx, row), current: row ?? null };
      });
      if (conflict) return conflict;
      return ok({ transaction: tx }, 201);
    }
    fail(405, 'method-not-allowed');
  }
  const id = seg[0] as string;
  if (seg.length !== 1 || !UUID_RE.test(id)) fail(404, 'not-found');
  const lid = lowUuid(id);

  if (method === 'GET') {
    const state = await readState(env, ctx);
    const tx = rawTx(state, lid);
    if (!tx) fail(404, 'not-found');
    return ok(withDegraded(state, { transaction: tx }));
  }
  if (method === 'PATCH') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = rawTx(state, lid);
    if (!existing) fail(404, 'not-found');
    const existingMonthKey = txMonthOf(state, existing);
    const b = bodyObj(body);
    if (b['id'] !== undefined && (typeof b['id'] !== 'string' || lowUuid(b['id']) !== lid)) fail(400, 'invalid-payload');
    const { tx, monthKey } = parseTransactionBody(b, existing, existingMonthKey, ctx.householdHash);
    assertMonthOpen(state, monthKey);
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'transaction', transaction: tx } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => {
      const row = s.transactions.get(tx.id);
      return { ok: txMatches(tx, row), current: row ?? null };
    });
    if (conflict) return conflict;
    return ok({ transaction: tx });
  }
  if (method === 'DELETE') {
    const state = await freshState(env, ctx);
    assertWritableState(state);
    const existing = rawTx(state, lid);
    if (!existing) fail(404, 'not-found');
    const monthKey = txMonthOf(state, existing);
    assertMonthOpen(state, monthKey);
    const at = stampAfter(existing.updatedAt, ctx.householdHash);
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'deleteTransaction', id: lid, at } }]);
    const { conflict } = await verifyOrConflict(env, ctx, s => ({
      ok: !s.transactions.has(lid) && s.txTombstones.get(lid) === at,
      current: s.transactions.get(lid) ?? null,
    }));
    if (conflict) return conflict;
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
    const entry = state.budgets.get(monthKey);
    if (!entry) fail(404, 'not-found');
    if (!entry.structure) fail(404, 'structure-unknown');
    const view = budgetView(state, monthKey);
    if (!view) fail(404, 'not-found');
    return ok(withDegraded(state, { budget: view }));
  }

  const sub = seg[1] as string;
  if (method !== 'PUT') fail(405, 'method-not-allowed');

  if (sub === 'income') {
    const b = bodyObj(body);
    const cents = b['cents'] !== undefined ? optInt(b, 'cents', 0) : optInt(b, 'plannedIncome', Number.NaN);
    if (!isInt(cents)) fail(400, 'invalid-payload');
    const state = await freshState(env, ctx);
    assertWritableState(state);
    assertMonthOpen(state, monthKey);
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'income', cents } }]);
    const { state: after, conflict } = await verifyOrConflict(env, ctx, s => {
      const afterView = budgetView(s, monthKey);
      const afterScalar = s.budgets.get(monthKey)?.plannedIncome;
      // The scalar is invisible in the derived view while expectation
      // rows exist for the month (derived sum wins by construction), so
      // either the scalar landed exactly or expectations cover it.
      const expectationsExist = [...s.expectations.values()].some(e => e.monthKey === monthKey);
      return { ok: expectationsExist || afterScalar === cents, current: afterView };
    }, state);
    if (conflict) return conflict;
    return ok({ budget: budgetView(after ?? state, monthKey) });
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
    if (plans.length > 500) fail(413, 'batch-too-large');
    // Duplicate categoryID entries: last wins (one sealed op per category),
    // so post-seal verification against the final planned value holds.
    const dedupedPlans = [...new Map(plans.map(p => [p.categoryID, p])).values()];
    plans.length = 0;
    plans.push(...dedupedPlans);
    const state = await freshState(env, ctx);
    assertWritableState(state);
    assertMonthOpen(state, monthKey);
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
    const { state: after, conflict } = await verifyOrConflict(env, ctx, s => {
      const afterView = budgetView(s, monthKey);
      if (!afterView) return { ok: false, current: null };
      const planned = new Map<string, number>();
      for (const g of afterView['groups'] as CategoryGroup[]) {
        for (const c of g.categories) planned.set(c.id, c.planned);
      }
      return {
        ok: plans.every(p => planned.get(p.categoryID) === p.cents),
        current: afterView,
      };
    }, state);
    if (conflict) return conflict;
    return ok({ budget: budgetView(after ?? state, monthKey) });
  }
  if (sub === 'cover') {
    const b = bodyObj(body);
    const from = optUuidField(b, 'from') ?? fail(400, 'invalid-payload');
    const to = optUuidField(b, 'to') ?? fail(400, 'invalid-payload');
    if (from === to || !isInt(b['cents']) || (b['cents'] as number) <= 0) fail(400, 'invalid-payload');
    const cents = b['cents'] as number;
    // Optional client opId makes the cover idempotent: the envelope id
    // is derived deterministically from the operation, so a retry
    // re-seals the identical envelope (same id + content), the store
    // keeps one row, and clients dedupe by that id.
    let envelopeId: string | undefined;
    if (b['opId'] !== undefined) {
      if (typeof b['opId'] !== 'string' || b['opId'].length === 0 || b['opId'].length > 128) fail(400, 'invalid-payload');
      const digest = await sha256(new TextEncoder().encode(
        `${ctx.householdHash}:${monthKey}:${from}:${to}:${cents}:${b['opId'] as string}`,
      ));
      const bytes = digest.slice(0, 16);
      bytes[6] = ((bytes[6] ?? 0) & 0x0f) | 0x40;
      bytes[8] = ((bytes[8] ?? 0) & 0x3f) | 0x80;
      envelopeId = uuidFromBytes16(bytes);
    }
    const state = await freshState(env, ctx);
    assertWritableState(state);
    assertMonthOpen(state, monthKey);
    const view = budgetView(state, monthKey);
    if (!view) fail(400, 'unknown-category');
    const plannedBefore = new Map<string, number>();
    for (const g of view['groups'] as CategoryGroup[]) {
      for (const c of g.categories) plannedBefore.set(c.id, c.planned);
    }
    if (!plannedBefore.has(from) || !plannedBefore.has(to)) fail(400, 'unknown-category');
    const fromPlannedBefore = plannedBefore.get(from) as number;
    const toPlannedBefore = plannedBefore.get(to) as number;
    // Expected clamp, mirrored from the materializer on the BEFORE
    // state: min(cents, source remaining, target hole).
    const spentBefore = computeSpent(state, monthKey);
    const expectedMove = Math.min(
      cents,
      Math.max(0, fromPlannedBefore - (spentBefore.get(from) ?? 0)),
      Math.max(0, (spentBefore.get(to) ?? 0) - toPlannedBefore),
    );
    // opId retry short-circuit: if this exact operation already landed
    // (deterministic envelope id present in the store), do NOT seal
    // again — re-sealing would re-sequence the cover and double-move on
    // watermark/iOS views. Return the current budget as-is.
    if (envelopeId !== undefined) {
      const existing = await (env.DB as never as {
        prepare(s: string): { bind(...a: unknown[]): { first(): Promise<unknown> } };
      }).prepare('SELECT id FROM e2e_envelopes WHERE household_hash = ? AND id = ?')
        .bind(ctx.householdHash, envelopeId)
        .first();
      if (existing) return ok({ budget: budgetView(state, monthKey) });
    }
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'cover', from, to, cents }, envelopeId }]);
    const { state: after, conflict } = await verifyOrConflict(env, ctx, s => {
      const afterView = budgetView(s, monthKey);
      const planned = new Map<string, number>();
      if (afterView) {
        for (const g of afterView['groups'] as CategoryGroup[]) {
          for (const c of g.categories) planned.set(c.id, c.planned);
        }
      }
      const movedAsExpected = planned.get(from) === fromPlannedBefore - expectedMove
        && planned.get(to) === toPlannedBefore + expectedMove;
      // Idempotent opId retry: the identical envelope is stored once, so
      // the retry replays the single original application — planned
      // values are unchanged from the pre-retry state, not moved again.
      const dedupedRetry = envelopeId !== undefined
        && planned.get(from) === fromPlannedBefore
        && planned.get(to) === toPlannedBefore;
      return { ok: movedAsExpected || dedupedRetry, current: afterView };
    }, state);
    if (conflict) return conflict;
    return ok({ budget: budgetView(after ?? state, monthKey) });
  }
  if (sub === 'structure') {
    const b = bodyObj(body);
    const state = await freshState(env, ctx);
    assertWritableState(state);
    assertMonthOpen(state, monthKey);
    const entry = state.budgets.get(monthKey);
    const existing = entry?.structure;
    const structure = parseStructureBody(b, stampAfter(entry?.structureVersion || existing?.updatedAt, ctx.householdHash));
    // Union tombstone marks: a PUT must never resurrect marks the stored
    // structure already carries (dedupe by id, keep the later `at`).
    structure.deletedGroupIDs = mergeMarks(existing?.deletedGroupIDs ?? [], structure.deletedGroupIDs);
    structure.deletedCategoryIDs = mergeMarks(existing?.deletedCategoryIDs ?? [], structure.deletedCategoryIDs);
    const sentStructure = structure;
    await sealAndStore(env, ctx, [{ monthKey, change: { kind: 'structure', structure } }]);
    const { state: after, conflict } = await verifyOrConflict(env, ctx, s => ({
      ok: s.budgets.get(monthKey)?.structure?.updatedAt === sentStructure.updatedAt,
      current: budgetView(s, monthKey),
    }), state);
    if (conflict) return conflict;
    return ok({ budget: budgetView(after ?? state, monthKey) });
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
    if (rateLimitExceeded(req)) return err('too-many-requests', 429);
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
