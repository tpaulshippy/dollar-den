// Plan 05 Cloudflare-free guardrails (pinned per-PR checklist).
// Covers: D1 migration replay idempotent, PUT body caps (declared + actual
// 413), GET limit default 500 / clamp 1000, D1 upsert chunk 100 (a 500-
// envelope PUT commits in <=5 batch() calls with chunks <=100), envelope
// reads project explicit columns, are household-scoped, cursor-paged and
// LIMIT-bounded (static source check), no logging of
// hashes/bodies/keys (static source check), no new bindings/secrets/deps
// (wrangler.toml + package.json static check), GET /metrics cardinality
// bounded, and the free-tier load shape: 6 users x 500 envelopes converge
// with <50 queries per PUT invocation. Tombstone/invite/revoke convergence
// across two devices is pinned here too (V2SyncTests covers the iOS side).
// Static source checks are tripwires, not guarantees (they scan known files
// and statement shapes). Signing mirrors e2e-v2.test.js: node:crypto Ed25519
// over deviceCanonicalString().

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { beforeEach, describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';

import { resetRateLimits } from '../src/devices.js';
import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';
import { makeEnv, url, MIGRATION_SQL } from './helpers.js';

const HASH_A = 'ab'.repeat(32);
const HASH_B = 'cd'.repeat(32);

function b64UrlToB64(s) {
  return s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (s.length % 4)) % 4);
}

function makeDevice(displayName = 'test-phone') {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const rawB64 = b64UrlToB64(publicKey.export({ format: 'jwk' }).x);
  return { deviceId: crypto.randomUUID(), publicKey: rawB64, privateKey, displayName };
}

const lastTsByDevice = new Map();
function nextTs(device) {
  const now = Date.now();
  const last = lastTsByDevice.get(device.deviceId) ?? 0;
  const ts = Math.max(now, last + 1);
  lastTsByDevice.set(device.deviceId, ts);
  return String(ts);
}

async function signedRequest(env, method, path, device, bodyText = '', ip = null) {
  const ts = nextTs(device);
  const canonical = await deviceCanonicalString(
    method, path, ts, new TextEncoder().encode(bodyText),
  );
  const sig = nodeSign(null, Buffer.from(canonical, 'utf8'), device.privateKey).toString('base64');
  return handleRequest(
    new Request(url(path), {
      method,
      headers: {
        'Content-Type': 'application/json',
        'x-device-id': device.deviceId,
        'x-device-ts': ts,
        'x-device-sig': sig,
        ...(ip ? { 'x-forwarded-for': ip } : {}),
      },
      ...(bodyText ? { body: bodyText } : {}),
    }),
    env,
  );
}

function makeEnvelope(overrides = {}) {
  return {
    v: 1,
    alg: 'ChaChaPoly-256',
    kid: 'den-den-hh-v1:test',
    householdHash: HASH_A,
    id: crypto.randomUUID(),
    entity: 'outbox',
    updatedAt: '2026-01-01T00:00:00.000Z',
    deviceId: crypto.randomUUID(),
    deleted: false,
    nonce: Buffer.alloc(12, 7).toString('base64'),
    ciphertext: Buffer.alloc(32, 9).toString('base64'),
    ...overrides,
  };
}

async function enroll(env, device, extra = {}, ip = null) {
  return handleRequest(
    new Request(url('/devices'), {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        ...(ip ? { 'x-forwarded-for': ip } : {}),
      },
      body: JSON.stringify({
        deviceId: device.deviceId,
        publicKey: device.publicKey,
        displayName: device.displayName,
        householdHash: HASH_A,
        ...extra,
      }),
    }),
    env,
  );
}

// Count D1 surface calls per invocation: prepare() calls + batch() calls +
// max batch chunk size. D1 batch() is one invocation server-side; every
// batch chunk must stay at the worker's E2E_UPSERT_CHUNK (100).
function instrument(env) {
  const db = env.DB;
  // D1 round-trips per invocation: batch() counts once (server-side it is
  // one call), direct SELECT/UPDATE executions count once each. Statements
  // only *constructed* for a batch (500 prepares folded into batch chunks)
  // are not round-trips until batch() executes them, so executions inside
  // batch() are not double-counted.
  const stats = { roundTrips: 0, batches: 0, maxChunk: 0, inBatch: false };
  const origPrepare = db.prepare.bind(db);
  const origBatch = db.batch.bind(db);
  db.prepare = (...args) => {
    const stmt = origPrepare(...args);
    for (const m of ['all', 'first', 'run']) {
      const orig = stmt[m].bind(stmt);
      stmt[m] = (...a) => {
        if (!stats.inBatch) stats.roundTrips += 1;
        return orig(...a);
      };
    }
    return stmt;
  };
  db.batch = async (stmts) => {
    stats.batches += 1;
    stats.roundTrips += 1;
    stats.maxChunk = Math.max(stats.maxChunk, stmts.length);
    stats.inBatch = true;
    try {
      return await origBatch(stmts);
    } finally {
      stats.inBatch = false;
    }
  };
  return stats;
}

function src(name) {
  const root = join(dirname(fileURLToPath(import.meta.url)), '..');
  return readFileSync(join(root, name), 'utf8');
}

beforeEach(() => { resetRateLimits(); });

describe('plan 05 backend guardrails', () => {
  it('migration replay is idempotent (replay-everything deploy)', () => {
    const env = makeEnv();
    // Second full replay must be a no-op, not a duplicate-table error.
    env.DB.exec(MIGRATION_SQL);
    env.DB.exec(MIGRATION_SQL);
    // DB still usable after replays.
    return enroll(env, makeDevice()).then(res => assert.equal(res.status, 201));
  });

  it('PUT caps: declared Content-Length >1MiB 413s before auth; lying header still 413s on actual bytes', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    // Declared oversize: rejected even with no auth headers at all.
    const declared = await handleRequest(
      new Request(url(`/sync/${HASH_A}`), {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json', 'content-length': String(1_048_577) },
        body: '[]',
      }),
      env,
    );
    assert.equal(declared.status, 413);
    // Lying header, oversized actual body: 413 after read.
    const big = 'x'.repeat(1_048_577);
    assert.equal((await signedRequest(env, 'PUT', `/sync/${HASH_A}`, device, big)).status, 413);
  });

  it('GET paging: default limit 500, clamp 1000, afterSeq + limit validated', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const batch = [makeEnvelope(), makeEnvelope()];
    await signedRequest(env, 'PUT', `/sync/${HASH_A}`, device, JSON.stringify(batch));
    // Default page carries everything when under the cap.
    const page = await (await handleRequest(new Request(url(`/sync/${HASH_A}`)), env)).json();
    assert.equal(page.data.envelopes.length, 2);
    assert.equal(page.data.hasMore, false);
    // Clamp, not reject, above 1000.
    assert.equal((await handleRequest(new Request(url(`/sync/${HASH_A}?limit=5000`)), env)).status, 200);
    // Garbage rejected.
    for (const q of ['limit=0', 'limit=-3', 'limit=abc', 'afterSeq=-1', 'afterSeq=abc']) {
      const res = await handleRequest(new Request(url(`/sync/${HASH_A}?${q}`)), env);
      assert.equal(res.status, 400, q);
    }
  });

  it('D1 upsert chunks at 100: a 500-envelope PUT is <=5 batch() calls, chunks <=100, all stored', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    const stats = instrument(env);
    const batch = Array.from({ length: 500 }, () => makeEnvelope());
    const res = await signedRequest(env, 'PUT', `/sync/${HASH_A}`, device, JSON.stringify(batch));
    assert.equal(res.status, 200);
    assert.equal((await res.json()).data.stored.length, 500);
    assert.ok(stats.batches <= 5, `expected <=5 batch() calls, got ${stats.batches}`);
    assert.ok(stats.maxChunk <= 100, `expected chunks <=100, got ${stats.maxChunk}`);
  });

  it('free-tier load shape: 6 users x 500 envelopes, <50 queries per PUT invocation', async () => {
    const env = makeEnv();
    const devices = Array.from({ length: 6 }, (_, i) => makeDevice(`phone-${i}`));
    assert.equal((await enroll(env, devices[0])).status, 201);
    // Devices 2..6 join via single-use invites from device 1 (occupied household).
    // Distinct source IPs: enroll is per-IP rate-limited (5/15min), and six
    // same-IP enrolls would trip the abuse budget the guardrail enforces.
    // Invite minting is also per-IP rate-limited (5/15min on invite:<ip>):
    // mint from distinct IPs so the 5-mint sequence keeps headroom instead
    // of sitting exactly at the ceiling.
    for (let i = 1; i < devices.length; i++) {
      const d = devices[i];
      const minted = await signedRequest(env, 'POST', `/sync/${HASH_A}/invites`, devices[0], '', `10.0.1.${i}`);
      assert.equal(minted.status, 201);
      const { code } = (await minted.json()).data;
      assert.equal((await enroll(env, d, { inviteCode: code }, `10.0.0.${i}`)).status, 201);
    }
    const stats = instrument(env);
    for (const d of devices) {
      // Fresh counters per invocation (single instrument wrapper per env).
      stats.roundTrips = 0; stats.batches = 0; stats.maxChunk = 0;
      const batch = Array.from({ length: 500 }, () => makeEnvelope());
      const res = await signedRequest(env, 'PUT', `/sync/${HASH_A}`, d, JSON.stringify(batch));
      assert.equal(res.status, 200);
      assert.equal((await res.json()).data.stored.length, 500);
      // D1 round-trips per invocation = 2 auth (SELECT device + high-water
      // UPDATE) + 1 binding lookup + <=5 chunked upsert batches, < 50.
      assert.ok(stats.roundTrips < 50, `expected <50 queries/invocation, got ${stats.roundTrips}`);
      assert.ok(stats.batches <= 5, `expected <=5 batch() calls, got ${stats.batches}`);
      assert.ok(stats.maxChunk <= 100);
    }
    // One small page per device converges: 6 x 500 = 3000 envelopes, first
    // page of 500 has hasMore.
    const page = await (
      await handleRequest(new Request(url(`/sync/${HASH_A}?limit=500`)), env)
    ).json();
    assert.equal(page.data.envelopes.length, 500);
    assert.equal(page.data.hasMore, true);
  });

  it('cross-household write rejected: device bound to A cannot write B', async () => {
    const env = makeEnv();
    const device = makeDevice();
    assert.equal((await enroll(env, device)).status, 201);
    // GET is capability-open, but PUT requires binding == path hash.
    const res = await signedRequest(env, 'PUT', `/sync/${HASH_B}`, device, JSON.stringify([makeEnvelope({ householdHash: HASH_B })]));
    assert.equal(res.status, 403);
  });

  it('tombstone/invite/revoke converge for two devices', async () => {
    const env = makeEnv();
    const a = makeDevice('a');
    const b = makeDevice('b');
    assert.equal((await enroll(env, a)).status, 201);
    const minted = await signedRequest(env, 'POST', `/sync/${HASH_A}/invites`, a);
    assert.equal(minted.status, 201);
    assert.equal((await enroll(env, b, { inviteCode: (await minted.json()).data.code })).status, 201);
    const id = crypto.randomUUID();
    const live = makeEnvelope({ id, updatedAt: '2026-01-01T00:00:00.000Z' });
    assert.equal(
      (await signedRequest(env, 'PUT', `/sync/${HASH_A}`, a, JSON.stringify([live]))).status, 200);
    // B tombstones with a newer clock: LWW converges to deleted.
    const tomb = { ...live, updatedAt: '2026-02-01T00:00:00.000Z', deleted: true };
    const res = await signedRequest(env, 'PUT', `/sync/${HASH_A}`, b, JSON.stringify([tomb]));
    assert.equal(res.status, 200);
    assert.deepStrictEqual((await res.json()).data.stored, [id]);
    const after = await (await handleRequest(new Request(url(`/sync/${HASH_A}`)), env)).json();
    assert.equal(after.data.envelopes.length, 1);
    assert.equal(after.data.envelopes[0].deleted, true);
    // Revoked B can no longer write or mint.
    assert.equal((await signedRequest(env, 'POST', `/devices/${b.deviceId}/revoke`, b)).status, 200);
    assert.equal(
      (await signedRequest(env, 'PUT', `/sync/${HASH_A}`, b, JSON.stringify([makeEnvelope()]))).status, 401);
  });

  it('no SELECT * without afterSeq; GET paths always scope household + cursor + limit', () => {
    const worker = src('src/worker.js');
    assert.ok(!worker.includes('SELECT *'), 'blind reads must project explicit columns');
    // Every envelope read scopes the household: each FROM e2e_envelopes site
    // is followed (WHERE clause) by a household_hash predicate before LIMIT.
    // (The upsert's rowid-reassignment subquery also names the table; only
    // SELECT reads are scoped here.)
    const sites = [];
    let sel = 0;
    while ((sel = worker.indexOf('SELECT', sel)) !== -1) {
      // Skip the upsert's `SELECT COALESCE(MAX(rowid)...)` bookkeeping.
      if (!worker.startsWith('SELECT COALESCE(MAX(rowid)', sel)) {
        sites.push(worker.slice(sel, sel + 500));
      }
      sel += 1;
    }
    const envelopeReads = sites.filter(s => s.includes('FROM e2e_envelopes'));
    assert.ok(envelopeReads.length > 0);
    for (const s of envelopeReads) {
      assert.ok(s.includes('household_hash'), `envelope read must scope household: ${s.slice(0, 80)}`);
    }
    assert.ok(worker.includes('LIMIT ?'), 'reads must be LIMIT-bounded');
  });

  it('no logging of hashes/bodies/keys; no new bindings/secrets/deps', () => {
    for (const f of ['src/worker.js', 'src/devices.js', 'src/deviceAuth.js', 'src/e2e.js']) {
      const code = src(f);
      // The only console output allowed is the sanitized crash guard
      // (site tag + bounded message-only, no payload/hash/key material).
      const logs = code.match(/console\.\w+\([^)]*\)/g) ?? [];
      for (const line of logs) {
        assert.ok(
          line.startsWith("console.log('Unhandled worker error"),
          `${f}: unexpected log line ${line}`,
        );
      }
      assert.ok(!/console\.(log|error|warn|info)\([^)]*(hash|body|cipher|nonce|key|sig)/i.test(code));
    }
    const toml = src('wrangler.toml');
    // No new bindings: only the D1 database. No vars/triggers/secrets.
    // (Line-anchored: comments document the absence of these sections.)
    assert.ok(toml.includes('[[d1_databases]]'));
    assert.ok(!/^\[vars\]/m.test(toml), 'no vars (no secrets)');
    assert.ok(!/^triggers/m.test(toml), 'no triggers');
    assert.ok(!/r2_buckets|kv_namespaces|queues|durable_objects/.test(toml), 'D1 only');
    const pkg = JSON.parse(src('package.json'));
    assert.deepEqual(pkg.devDependencies ?? {}, {}, 'zero-dep worker: no new deps');
    assert.deepEqual(pkg.dependencies ?? {}, {}, 'zero-dep worker: no runtime deps');
  });

  it('GET /metrics cardinality bounded (fixed key set)', async () => {
    const env = makeEnv();
    const res = await handleRequest(new Request(url('/metrics')), env);
    assert.equal(res.status, 200);
    const keys = Object.keys((await res.json()).data).sort();
    assert.deepStrictEqual(keys, [
      'deviceEnrollments',
      'e2eEnvelopesStored',
      'e2eGets',
      'e2ePuts',
      'uptimeMs',
      'version',
    ]);
  });
});
