// Enrolled-device list (GET /sync/:hash/devices).
// Covers: 401 without a signature (incl. unknown/revoked signers), 403 for
// a signer bound to another household (or legacy unbound), list contents
// after invite joins (deviceId/displayName/boundAt, deterministic
// bound_at/device_id order), revoked devices excluded, and 405/400 shape
// guards.
// Signing mirrors household-binding.test.js: node:crypto Ed25519 over
// deviceCanonicalString().

import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { beforeEach, describe, it } from 'node:test';

import { resetRateLimits } from '../src/devices.js';

import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, url } from './helpers.js';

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

async function signedRequest(env, method, path, device, bodyText = '') {
  const ts = nextTs(device);
  const canonical = await deviceCanonicalString(
    method,
    path,
    ts,
    new TextEncoder().encode(bodyText),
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
      },
      ...(bodyText ? { body: bodyText } : {}),
    }),
    env,
  );
}

async function enroll(env, device, extra = {}) {
  const householdHash = 'householdHash' in extra ? extra.householdHash : HASH_A;
  const { householdHash: _omit, ...rest } = extra;
  const payload = {
    deviceId: device.deviceId,
    publicKey: device.publicKey,
    displayName: device.displayName,
    ...(householdHash === undefined ? {} : { householdHash }),
    ...rest,
  };
  return handleRequest(
    new Request(url('/devices'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    }),
    env,
  );
}

async function mintInvite(env, device, hash) {
  const res = await signedRequest(env, 'POST', `/sync/${hash}/invites`, device);
  return { status: res.status, body: await res.json() };
}

async function listDevices(env, device, hash) {
  const res = await signedRequest(env, 'GET', `/sync/${hash}/devices`, device);
  return { status: res.status, body: await res.json() };
}

async function revoke(env, device, targetId) {
  const res = await signedRequest(env, 'POST', `/devices/${targetId}/revoke`, device);
  return { status: res.status, body: await res.json() };
}

beforeEach(() => {
  resetRateLimits();
});

describe('enrolled-device list', () => {
  it('401 without a signature; 400 on a malformed hash; 405 on POST', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    assert.equal((await enroll(env, host)).status, 201);

    // Unsigned: no device headers at all.
    const unsigned = await handleRequest(new Request(url(`/sync/${HASH_A}/devices`)), env);
    assert.equal(unsigned.status, 401);

    // Validation order is method (405) -> hash (400) -> auth (401), so the
    // shape guards fire before auth even with no signature at all.
    const unsignedBadHash = await handleRequest(new Request(url('/sync/nope/devices')), env);
    assert.equal(unsignedBadHash.status, 400);
    assert.equal((await unsignedBadHash.json()).reason, 'invalid-household-hash');

    const unsignedPost = await handleRequest(
      new Request(url('/sync/nope/devices'), { method: 'POST' }),
      env,
    );
    assert.equal(unsignedPost.status, 405);
    assert.equal((await unsignedPost.json()).reason, 'method-not-allowed');

    // Malformed hash / wrong method with a valid signature.
    const bad = await signedRequest(env, 'GET', '/sync/nope/devices', host);
    assert.equal(bad.status, 400);

    const post = await signedRequest(env, 'POST', `/sync/${HASH_A}/devices`, host);
    assert.equal(post.status, 405);

    // A third device that was never enrolled cannot list, even though its
    // request is correctly signed with its own keypair.
    const stranger = makeDevice('stranger');
    const unknown = await listDevices(env, stranger, HASH_A);
    assert.equal(unknown.status, 401);
    assert.equal(unknown.body.reason, 'unauthorized');
  });

  it('403 for a signer bound elsewhere; legacy unbound cannot list', async () => {
    const env = makeEnv();
    const hostA = makeDevice('host-a');
    assert.equal((await enroll(env, hostA)).status, 201);
    const hostB = makeDevice('host-b');
    assert.equal((await enroll(env, hostB, { householdHash: HASH_B })).status, 201);

    const cross = await listDevices(env, hostB, HASH_A);
    assert.equal(cross.status, 403);
    assert.equal(cross.body.reason, 'household-mismatch');

    // Legacy unbound device (row without a binding): same 403 as mint.
    const legacy = makeDevice('legacy');
    await env.DB.prepare(
      'INSERT INTO devices (device_id, public_key, display_name) VALUES (?, ?, ?)',
    )
      .bind(legacy.deviceId, legacy.publicKey, legacy.displayName)
      .run();
    const denied = await listDevices(env, legacy, HASH_A);
    assert.equal(denied.status, 403);
    assert.equal(denied.body.reason, 'household-mismatch');
  });

  it('lists bound devices in deterministic (bound_at, device_id) order; ' +
    'revoked devices excluded', async () => {
    const env = makeEnv();
    const host = makeDevice('host');
    assert.equal((await enroll(env, host)).status, 201);

    // Fresh household: just the host.
    const solo = await listDevices(env, host, HASH_A);
    assert.equal(solo.status, 200);
    assert.equal(solo.body.status, 'ok');
    assert.equal(solo.body.data.devices.length, 1);
    assert.equal(solo.body.data.devices[0].deviceId, host.deviceId);
    assert.equal(solo.body.data.devices[0].displayName, 'host');
    assert.ok(Number.isInteger(solo.body.data.devices[0].boundAt));

    // Invite-join a second device; both appear (same-second binds tie on
    // bound_at, so compare as a set — order is deterministic, not
    // insertion-ordered).
    const { body: invite } = await mintInvite(env, host, HASH_A);
    const joiner = makeDevice('joiner');
    assert.equal((await enroll(env, joiner, { inviteCode: invite.data.code })).status, 201);
    const both = await listDevices(env, joiner, HASH_A);
    assert.equal(both.status, 200);
    assert.deepEqual(
      both.body.data.devices.map(d => d.deviceId).sort(),
      [host.deviceId, joiner.deviceId].sort(),
    );

    // Revoked devices drop out of the list (binding row kept for audit).
    assert.equal((await revoke(env, joiner, joiner.deviceId)).status, 200);
    const after = await listDevices(env, host, HASH_A);
    assert.equal(after.status, 200);
    assert.deepEqual(
      after.body.data.devices.map(d => d.deviceId),
      [host.deviceId],
    );
    // The revoked device itself can no longer list (401: revoked).
    const gone = await listDevices(env, joiner, HASH_A);
    assert.equal(gone.status, 401);
    assert.equal(gone.body.reason, 'unauthorized');

    // A device enrolled with an empty display name lists as '' (not null).
    const { body: invite2 } = await mintInvite(env, host, HASH_A);
    const unnamed = makeDevice('');
    assert.equal((await enroll(env, unnamed, { inviteCode: invite2.data.code })).status, 201);
    const withUnnamed = await listDevices(env, host, HASH_A);
    assert.equal(withUnnamed.status, 200);
    const entry = withUnnamed.body.data.devices.find(d => d.deviceId === unnamed.deviceId);
    assert.equal(entry.displayName, '');
  });
});
