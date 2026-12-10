// Reference Dollar Den agent client (zero deps, Node >= 22).
//
// Walks the full agent flow against a backend (local wrangler dev by
// default) on a FRESH household: iOS-host device claims the household,
// mints a single-use server invite, agent device enrolls with it, then the
// agent CRUDs accounts/payees/budgets/transactions over /agent/* and runs
// negative auth checks. Prints every response as JSON.
//
// Usage:
//   DD_BASE_URL=http://127.0.0.1:8787 node api/examples/agent-client.mjs
// Optional env: DD_SYNC_CODE_HEX (64 hex; default: random, printed once),
//               DD_HOUSEHOLD_ID (uuid; default: random).
// Secrets are read from env only and never printed (invite code masked).

import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign as nodeSign } from 'node:crypto';

const BASE = (process.env.DD_BASE_URL ?? 'http://127.0.0.1:8787').replace(/\/+$/, '');
const syncCode = process.env.DD_SYNC_CODE_HEX
  ? Buffer.from(process.env.DD_SYNC_CODE_HEX, 'hex')
  : randomBytes(32);
const householdId = process.env.DD_HOUSEHOLD_ID ?? randomUUID().toUpperCase();

const sha256 = buf => createHash('sha256').update(buf).digest();
const hex = buf => Buffer.from(buf).toString('hex');
const householdHash = hex(sha256(Buffer.concat([
  Buffer.from('den-den-hh-v1', 'utf8'), syncCode, Buffer.from(householdId, 'utf8'),
])));
const kid = sha256(syncCode).toString('base64')
  .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '').slice(0, 12);

function makeDevice(displayName) {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const x = publicKey.export({ format: 'jwk' }).x;
  const rawB64 = x.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (x.length % 4)) % 4);
  return { deviceId: randomUUID(), publicKey: rawB64, privateKey, displayName };
}

const lastTs = new Map();
function nextTs(device) {
  const last = lastTs.get(device.deviceId) ?? 0;
  const ts = Math.max(Date.now(), last + 1);
  lastTs.set(device.deviceId, ts);
  return String(ts);
}

function signOver(device, canonical) {
  return nodeSign(null, Buffer.from(canonical, 'utf8'), device.privateKey).toString('base64');
}

async function call(method, path, { device = null, body = null, agent = false } = {}) {
  const headers = { 'Content-Type': 'application/json' };
  const bodyText = body === null ? '' : JSON.stringify(body);
  if (device) {
    const ts = nextTs(device);
    const canonical = `${method}\n${path}\n${ts}\n${hex(sha256(Buffer.from(bodyText, 'utf8')))}`;
    headers['x-device-id'] = device.deviceId;
    headers['x-device-ts'] = ts;
    headers['x-device-sig'] = signOver(device, canonical);
    if (agent) {
      const agentCanonical = `agent\n${method}\n${path}\n${ts}\n${hex(sha256(syncCode))}`;
      headers['x-agent-sig'] = signOver(device, agentCanonical);
      headers['x-household-secret'] = hex(syncCode);
      headers['x-household-id'] = householdId;
    }
  }
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers,
    ...(body === null ? {} : { body: bodyText }),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* non-JSON */ }
  return { status: res.status, json };
}

let failures = 0;
function show(label, res, expectStatus) {
  const ok = res.status === expectStatus;
  if (!ok) failures += 1;
  console.log(`\n### ${label} -> HTTP ${res.status}${ok ? '' : ` (EXPECTED ${expectStatus})`}`);
  console.log(JSON.stringify(res.json, null, 2));
  return res.json?.data;
}

const host = makeDevice('ios-phone');
const agent = makeDevice('agent');
console.log(`backend: ${BASE}`);
console.log(`householdId: ${householdId}`);
console.log(`householdHash (derived, masked): ${householdHash.slice(0, 16)}…`);
console.log(`kid: ${kid}`);

show('host device enrolls (open first claim)', await call('POST', '/devices', {
  device: null,
  body: { deviceId: host.deviceId, publicKey: host.publicKey, displayName: host.displayName, householdHash },
}), 201);

const invite = show('host mints single-use server invite', await call('POST', `/sync/${householdHash}/invites`, { device: host }), 201);
console.log(`invite code (masked): ${invite.code.slice(0, 6)}…`);

show('agent device enrolls bound via invite', await call('POST', '/devices', {
  body: {
    deviceId: agent.deviceId, publicKey: agent.publicKey,
    displayName: 'agent', householdHash, inviteCode: invite.code,
  },
}), 201);

const account = show('agent creates account', await call('POST', '/agent/accounts', {
  device: agent, agent: true,
  body: {
    kind: 'banking', subtype: 'checking', nickname: 'Everyday Checking',
    institutionName: 'First Bank', startingBalance: 125000,
  },
}), 201).account;

const payee = show('agent creates payee', await call('POST', '/agent/payees', {
  device: agent, agent: true, body: { name: 'Market' },
}), 201).payee;

const groupId = randomUUID();
const catId = randomUUID();
const structure = show('agent sets January structure', await call('PUT', '/agent/budgets/2026-01/structure', {
  device: agent, agent: true,
  body: { groups: [{ id: groupId, name: 'Living', categories: [{ id: catId, name: 'Groceries', planned: 40000 }] }] },
}), 200);

show('agent sets planned income', await call('PUT', '/agent/budgets/2026-01/income', {
  device: agent, agent: true, body: { plannedIncome: 500000 },
}), 200);

const tx = show('agent logs a categorized transaction', await call('POST', '/agent/transactions', {
  device: agent, agent: true,
  body: {
    date: '2026-01-10T12:00:00.000Z', payee: 'Market', amountCents: 12345,
    categoryID: catId, accountID: account.id, payeeID: payee.id,
  },
}), 201).transaction;

show('agent reads the budget (spent is derived)', await call('GET', '/agent/budgets/2026-01', {
  device: agent, agent: true,
}), 200);

show('agent lists January transactions', await call('GET', '/agent/transactions?month=2026-01', {
  device: agent, agent: true,
}), 200);

show('agent clears the transaction', await call('PATCH', `/agent/transactions/${tx.id}`, {
  device: agent, agent: true, body: { cleared: true },
}), 200);

show('agent deletes the transaction (tombstone)', await call('DELETE', `/agent/transactions/${tx.id}`, {
  device: agent, agent: true,
}), 200);

show('deleted transaction reads back 404', await call('GET', `/agent/transactions/${tx.id}`, {
  device: agent, agent: true,
}), 404);

show('agent deletes the account (tombstone)', await call('DELETE', `/agent/accounts/${account.id}`, {
  device: agent, agent: true,
}), 200);

show('deleted account reads back 404', await call('GET', `/agent/accounts/${account.id}`, {
  device: agent, agent: true,
}), 404);

// Negative checks: no secret at all -> 401; blind hash read stays opaque.
{
  const ts = nextTs(agent);
  const canonical = `GET\n/agent/accounts\n${ts}\n${hex(sha256(Buffer.alloc(0)))}`;
  const res = await fetch(`${BASE}/agent/accounts`, {
    headers: {
      'x-device-id': agent.deviceId, 'x-device-ts': ts,
      'x-device-sig': signOver(agent, canonical),
    },
  });
  show('device-signed but no household secret -> 401', { status: res.status, json: await res.json() }, 401);
}

{
  const res = await fetch(`${BASE}/sync/${householdHash}`);
  const json = await res.json();
  const envelopes = json.data?.envelopes ?? [];
  const leaks = envelopes.some(e => Buffer.from(e.ciphertext, 'base64').includes(Buffer.from('Everyday')));
  show(`blind GET /sync/:hash alone (${envelopes.length} opaque envelopes, plaintext leak: ${leaks})`, { status: res.status, json: { status: json.status, envelopes: envelopes.length, plaintextLeak: leaks } }, 200);
  if (leaks) failures += 1;
}

console.log(failures === 0 ? '\nAGENT CLIENT DEMO: PASS' : `\nAGENT CLIENT DEMO: ${failures} FAILURE(S)`);
process.exit(failures === 0 ? 0 : 1);
