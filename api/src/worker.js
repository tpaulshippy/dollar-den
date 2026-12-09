// Dollar Den Worker: blind E2E sync + household-bound device enrollment.
//
// Serves ONLY:
//   GET  /health
//   GET  /metrics
//   POST /devices
//   POST /devices/:id/revoke
//   POST /sync/:hash/invites
//   GET  /sync/:hash/devices
//   GET  /sync/:hash
//   PUT  /sync/:hash
// DELETE /sync/:hash is gone (410: tombstone via PUT instead).
//
// No Actual compat: no /account/*, /email/*, no proto/sync/auth/email,
// no R2 bindings, no JWT/session secrets. Zero dependencies.

import { authenticateDevice } from './deviceAuth.js';
import { createInvite, enrollDevice, getBinding, listDevices, revokeDevice } from './devices.js';
import { E2E_HASH_RE, validateE2EPushBatch } from './e2e.js';

export const VERSION = '0.1.0';

// v2 envelope body cap (1 MiB, byte-based): PUT rejects a larger
// declared Content-Length BEFORE authenticateDevice reads the body, then
// re-checks the actual byte length after reading (a lying header must not
// slip a huge body through). DELETE is gone (410) and reads no body.
const E2E_MAX_BODY_BYTES = 1_048_576;
// D1 batch chunk size for v2 envelope upserts.
const E2E_UPSERT_CHUNK = 100;

const metrics = {
  startTime: Date.now(),
  e2eGets: 0,
  e2ePuts: 0,
  e2eEnvelopesStored: 0,
  deviceEnrollments: 0,
};

export function resetMetrics() {
  metrics.startTime = Date.now();
  metrics.e2eGets = 0;
  metrics.e2ePuts = 0;
  metrics.e2eEnvelopesStored = 0;
  metrics.deviceEnrollments = 0;
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

// Crash-guard logging: message-only, bounded, site-tagged. The client
// already gets a generic internal-error, so `e` never leaves the server;
// D1 errors use bound params (no inlined values), but the full error object
// can still carry driver internals — log only String(e.message ?? e),
// sliced to 200 chars, with a per-site tag so `wrangler tail` shows where
// it fired. Never log request-derived fields (hash/body/key) here.
function logUnhandled(site, e) {
  console.log('Unhandled worker error ' + site + ': ' + String(e?.message ?? e).slice(0, 200));
}

const ok = data => json({ status: 'ok', data });
const err = (reason, status = 400, extra) =>
  json({ status: 'error', reason, ...extra }, status);
// --- /devices + /sync (blind E2E sync + household-bound device enrollment) ---
//
// The server is blind: envelopes are opaque (header JSON + nonce +
// ciphertext). Reads are open (the 64-hex household hash is the capability);
// writes require a device signature AND a household binding: enrollment
// records device_households.household_hash and PUT rejects a signed
// device whose binding != the :hash path param (403). DELETE is gone (410).
// Invites are single-use server codes minted by a bound device
// (POST /sync/:hash/invites); the first device claims a household openly
// and later joins/switches consume an invite. A bound device can also
// list the household's enrolled devices (signed GET /sync/:hash/devices).
// There are no other routes: Actual-compat /account/* and /email/* were
// deleted.

// Declared-length pre-check for v2 write handlers: reject an oversized
// Content-Length with 413 BEFORE authenticateDevice reads the body. An
// unparseable header is ignored here -- the post-read byte check below
// measures the truth (a lying header must not slip a huge body through).
function e2eDeclaredTooLarge(req) {
  const declared = req.headers.get('content-length');
  if (declared == null) return false;
  const n = Number(declared);
  return Number.isFinite(n) && n > E2E_MAX_BODY_BYTES;
}

async function handleE2EGet(req, env, hash) {
  const url = new URL(req.url);
  const afterSeqRaw = url.searchParams.get('afterSeq');
  const limitRaw = url.searchParams.get('limit');
  let limit = 500;
  if (limitRaw !== null) {
    if (!/^[0-9]+$/.test(limitRaw)) return err('invalid-limit', 400);
    limit = Number(limitRaw);
    if (!Number.isSafeInteger(limit) || limit < 1) {
      return err('invalid-limit', 400);
    }
    if (limit > 1000) limit = 1000;
  }
  let rows;
  // Seq cursor requested (null when the legacy `since` path runs): echoed
  // back as lastSeq on an empty page so the client keeps its cursor instead
  // of rewinding to 0 and re-downloading the bucket.
  let afterSeq = null;
  if (afterSeqRaw !== null) {
    // Seq cursor path: paginate by SQLite rowid (no schema change). When
    // both are present afterSeq wins and `since` is ignored.
    if (!/^[0-9]+$/.test(afterSeqRaw)) return err('invalid-afterSeq', 400);
    afterSeq = Number(afterSeqRaw);
    if (!Number.isSafeInteger(afterSeq)) return err('invalid-afterSeq', 400);
    rows =
      (
        await env.DB.prepare(
          `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
           WHERE household_hash = ? AND rowid > ? ORDER BY rowid ASC LIMIT ?`,
        )
          .bind(hash, afterSeq, limit)
          .all()
      ).results ?? [];
  } else {
    // Legacy cursor path: envelopes with updatedAt > since, ordered.
    const since = url.searchParams.get('since');
    if (since !== null && Number.isNaN(Date.parse(since))) {
      return err('invalid-since', 400);
    }
    rows =
      (
        await env.DB.prepare(
          since === null
            ? `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
               WHERE household_hash = ? ORDER BY rowid ASC LIMIT ?`
            : `SELECT rowid, header, nonce, ciphertext FROM e2e_envelopes
               WHERE household_hash = ? AND updated_at > ?
               ORDER BY rowid ASC LIMIT ?`,
        )
          .bind(...(since === null ? [hash, limit] : [hash, since, limit]))
          .all()
      ).results ?? [];
  }
  // Blind read: the 64-hex household hash is the capability (no logging of
  // hashes, envelope bodies, or keys anywhere on this path). Rows arrive
  // ORDER BY rowid ASC, so the last row carries the max rowid.
  const envelopes = rows.map(r => ({
    ...JSON.parse(r.header),
    nonce: r.nonce,
    ciphertext: r.ciphertext,
  }));
  return ok({
    envelopes,
    lastSeq: rows.length > 0 ? Number(rows[rows.length - 1].rowid) : (afterSeq ?? 0),
    hasMore: rows.length === limit,
  });
}

async function handleE2EPut(req, env, hash) {
  if (e2eDeclaredTooLarge(req)) return err('batch-too-large', 413);
  const auth = await authenticateDevice(req, env);
  if (!auth) return err('unauthorized', 401);
  // Household binding: a device enrolled for household A can never write
  // household B, even when it learns B's hash (GET is capability-open, so
  // hash disclosure must not imply write access). Legacy devices enrolled
  // before the binding migration have no row and are rejected until they
  // re-enroll (same deviceId, no invite needed on an empty re-claim).
  if ((await getBinding(env.DB, auth.deviceId)) !== hash) {
    return err('household-mismatch', 403);
  }
  const buf = new Uint8Array(await req.arrayBuffer());
  if (buf.length > E2E_MAX_BODY_BYTES) return err('batch-too-large', 413);
  let raw;
  try {
    raw = JSON.parse(new TextDecoder().decode(buf) || '[]');
  } catch {
    return err('invalid-payload');
  }
  let batch;
  try {
    batch = validateE2EPushBatch(hash, raw);
  } catch (e) {
    return err(e.message || 'invalid-envelope', e.status || 400);
  }
  // Atomic LWW upsert: one statement per envelope -- the WHERE guard keeps a
  // strictly older write from clobbering a newer stored row even when two
  // PUTs interleave (no read-then-write race). Guard-blocked statements
  // report meta.changes === 0 and their ids are NOT stored (stale, lost).
  // The upsert also reassigns rowid to MAX(rowid)+1 on every effective
  // write: without this, an in-place update keeps its old rowid and stays
  // hidden past an `afterSeq` cursor that already paged past it, so a
  // device would keep the stale version forever. (A plain DELETE+INSERT
  // cannot guarantee this: SQLite reuses rowid 1 when the table is empty.)
  // Atomicity is per statement: a 500-envelope PUT commits as ≤5 separate
  // batch transactions, so a mid-request failure can leave partial `stored`
  // (truthfully reported per batch for client reconciliation). Concurrent
  // different-id PUTs can theoretically collide on the same MAX+1 rowid;
  // the loser 500s its batch and the client retries with a fresh ts.
  const stmts = batch.map(item => {
    const header = JSON.stringify({
      v: item.v,
      alg: item.alg,
      kid: item.kid,
      householdHash: item.householdHash,
      id: item.id,
      entity: item.entity,
      updatedAt: item.updatedAt,
      deviceId: item.deviceId,
      deleted: item.deleted,
    });
    return env.DB.prepare(
      `INSERT INTO e2e_envelopes
         (household_hash, id, updated_at, device_id, deleted, header, nonce, ciphertext)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT (household_hash, id) DO UPDATE SET
         rowid = (SELECT COALESCE(MAX(rowid), 0) + 1 FROM e2e_envelopes),
         updated_at = excluded.updated_at, device_id = excluded.device_id,
         deleted = excluded.deleted, header = excluded.header,
         nonce = excluded.nonce, ciphertext = excluded.ciphertext
       WHERE excluded.updated_at >= e2e_envelopes.updated_at`,
    ).bind(
      hash,
      item.id,
      item.updatedAt,
      item.deviceId,
      item.deleted ? 1 : 0,
      header,
      item.nonce,
      item.ciphertext,
    );
  });
  const stored = [];
  for (let i = 0; i < stmts.length; i += E2E_UPSERT_CHUNK) {
    const results = await env.DB.batch(stmts.slice(i, i + E2E_UPSERT_CHUNK));
    results.forEach((r, j) => {
      if ((r.meta?.changes ?? 0) === 1) stored.push(batch[i + j].id);
    });
  }
  return ok({ stored });
}

async function handleE2EDelete() {
  // Removed: a one-call bucket wipe authenticated only as "any enrolled
  // device" let any enrolled device (enrollment is open) wipe any household
  // whose 64-hex hash it knew. Wipe via per-envelope tombstones instead:
  // PUT [{...deleted:true}] with a newer updatedAt, which the LWW guard
  // scopes per id and keeps auditable. Kept as an explicit 410 (not 404) so
  // old clients fail closed with a searchable reason instead of silently
  // assuming the bucket was wiped.
  return err('gone-tombstone-via-put', 410);
}

// --- health / metrics ---

async function handleHealth() {
  return ok({ version: VERSION, time: new Date().toISOString() });
}

async function handleMetrics() {
  return ok({
    version: VERSION,
    uptimeMs: Date.now() - metrics.startTime,
    e2eGets: metrics.e2eGets,
    e2ePuts: metrics.e2ePuts,
    e2eEnvelopesStored: metrics.e2eEnvelopesStored,
    deviceEnrollments: metrics.deviceEnrollments,
  });
}

// --- router ---

// Auth rides on signed device headers, never cookies, so a wildcard origin
// is safe and lets a browser-hosted client call the worker cross-origin.
const CORS_ALLOW_HEADERS = [
  'Content-Type',
  'X-DEVICE-ID',
  'X-DEVICE-TS',
  'X-DEVICE-SIG',
].join(', ');

function withCors(res) {
  res.headers.set('Access-Control-Allow-Origin', '*');
  return res;
}

function corsPreflight() {
  return new Response(null, {
    status: 204,
    headers: {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': CORS_ALLOW_HEADERS,
      'Access-Control-Max-Age': '86400',
    },
  });
}

export async function handleRequest(req, env) {
  const url = new URL(req.url);
  let path = url.pathname.replace(/\/+$/, '') || '/';
  // Custom-domain prefix: the worker is routed at dollarden.app/api/*, so
  // strip one leading /api segment before routing. Root-path behavior is
  // unchanged (tests, wrangler dev, localhost clients unaffected). Only an
  // exact /api segment matches -- /apixyz is left alone.
  if (path === '/api' || path.startsWith('/api/')) {
    path = path.slice(4) || '/';
  }
  const method = req.method.toUpperCase();

  if (method === 'OPTIONS') return corsPreflight();

  if (method === 'GET' && path === '/health') {
    return withCors(await handleHealth());
  }
  if (method === 'GET' && path === '/metrics') {
    return withCors(await handleMetrics());
  }

  // Blind E2E sync + device enrollment routes. Param
  // segments need prefix matching.
  if (method === 'POST' && path === '/devices') {
    try {
      const res = await enrollDevice(req, env);
      if (res.status === 200 || res.status === 201) metrics.deviceEnrollments += 1;
      return withCors(res);
    } catch (e) {
      logUnhandled('enroll', e);
      return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
    }
  }
  const revokeMatch = /^\/devices\/([^/]+)\/revoke$/.exec(path);
  if (revokeMatch) {
    if (method !== 'POST') {
      return withCors(err('method-not-allowed', 405));
    }
    try {
      return withCors(await revokeDevice(req, env, revokeMatch[1]));
    } catch (e) {
      logUnhandled('revoke', e);
      return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
    }
  }
  const syncMatch = /^\/sync\/([^/]+)$/.exec(path);
  const devicesMatch = /^\/sync\/([^/]+)\/devices$/.exec(path);
  const inviteMatch = /^\/sync\/([^/]+)\/invites$/.exec(path);
  if (devicesMatch) {
    // Enrolled-device list: validate the hash shape before auth (same
    // order as the invite routes below).
    if (method !== 'GET') {
      return withCors(err('method-not-allowed', 405));
    }
    if (!E2E_HASH_RE.test(devicesMatch[1])) {
      return withCors(err('invalid-household-hash', 400));
    }
    try {
      return withCors(await listDevices(req, env, devicesMatch[1]));
    } catch (e) {
      logUnhandled('devices-list', e);
      return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
    }
  }
  if (inviteMatch) {
    // Invite minting is a sub-route of the sync bucket: validate the hash
    // shape before auth (same order as the bucket routes below).
    if (method !== 'POST') {
      return withCors(err('method-not-allowed', 405));
    }
    if (!E2E_HASH_RE.test(inviteMatch[1])) {
      return withCors(err('invalid-household-hash', 400));
    }
    try {
      return withCors(await createInvite(req, env, inviteMatch[1]));
    } catch (e) {
      logUnhandled('invite', e);
      return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
    }
  }
  if (syncMatch) {
    const hash = syncMatch[1];
    const allowed = method === 'GET' || method === 'PUT' || method === 'DELETE';
    if (!allowed) {
      return withCors(err('method-not-allowed', 405));
    }
    if (!E2E_HASH_RE.test(hash)) {
      return withCors(err('invalid-household-hash', 400));
    }
    try {
      if (method === 'GET') {
        metrics.e2eGets += 1;
        return withCors(await handleE2EGet(req, env, hash));
      }
      if (method === 'PUT') {
        metrics.e2ePuts += 1;
        const res = await handleE2EPut(req, env, hash);
        if (res.status === 200) {
          try {
            const clone = res.clone();
            const body = await clone.json();
            metrics.e2eEnvelopesStored += body?.data?.stored?.length ?? 0;
          } catch {
            // Non-JSON (should not happen): leave the counter alone.
          }
        }
        return withCors(res);
      }
      return withCors(await handleE2EDelete());
    } catch (e) {
      logUnhandled('sync', e);
      return withCors(json({ status: 'error', reason: 'internal-error' }, 500));
    }
  }
  const knownPaths = ['/health', '/metrics', '/devices'];
  const pathExists =
    knownPaths.includes(path) || syncMatch !== null || devicesMatch !== null || inviteMatch !== null || revokeMatch !== null;
  return withCors(
    err(pathExists ? 'method-not-allowed' : 'not-found', pathExists ? 405 : 404),
  );
}

export default {
  async fetch(req, env) {
    return handleRequest(req, env);
  },
};
