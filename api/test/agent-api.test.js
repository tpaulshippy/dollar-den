// Agent REST API (issue #33) tests: signed bound agent device + household
// secret can CRUD accounts/transactions/budgets/payees through the Worker;
// unauthenticated, wrong-secret, replayed, revoked, and cross-household
// requests are rejected; agent writes respect row-level LWW against iOS
// writes sealed per the iOS spec (TS-reproduced vectors in
// agent-crypto.test.js); D1 stays opaque at rest.
// Requests are signed in-test with node:crypto Ed25519 over the same
// canonical strings the server verifies (device + agent-secret binding).

import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as nodeSign } from 'node:crypto';
import { beforeEach, describe, it } from 'node:test';

import { sha256Hex } from '../src/agentCrypto.ts';
import {
  deriveHouseholdHash,
  deriveKid,
} from '../src/agentIdentity.ts';
import { sealPayload, upUuid } from '../src/agentPayload.ts';
import { resetRateLimits } from '../src/devices.js';
import { deviceCanonicalString } from '../src/deviceAuth.js';
import { handleRequest } from '../src/worker.js';

import { makeEnv, url } from './helpers.js';

const SYNC_CODE = Uint8Array.from({ length: 32 }, (_, i) => i); // 00..1f
const SYNC_CODE_HEX = Buffer.from(SYNC_CODE).toString('hex');
const HOUSEHOLD_ID = '123E4567-E89B-12D3-A456-426614174000';
const WRONG_CODE = Uint8Array.from({ length: 32 }, (_, i) => i + 1);

function b64UrlToB64(s) {
  return s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (s.length % 4)) % 4);
}

function makeDevice(displayName) {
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

async function deviceSign(device, method, pathAndQuery, ts, bodyText = '') {
  const canonical = await deviceCanonicalString(
    method,
    pathAndQuery,
    ts,
    new TextEncoder().encode(bodyText),
  );
  return nodeSign(null, Buffer.from(canonical, 'utf8'), device.privateKey).toString('base64');
}

async function postJsonRaw(env, path, body, headers = {}) {
  return handleRequest(
    new Request(url(path), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...headers },
      body: JSON.stringify(body),
    }),
    env,
  );
}

function makeKc3(hid, syncCode) {
  const hidBytes = new TextEncoder().encode(hid);
  const payload = new Uint8Array(1 + 1 + hidBytes.length + 32 + 1);
  payload[0] = 3;
  payload[1] = hidBytes.length;
  payload.set(hidBytes, 2);
  payload.set(syncCode, 2 + hidBytes.length);
  payload[payload.length - 1] = 0;
  const b64 = Buffer.from(payload).toString('base64')
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  return `kc3.${b64}`;
}

// Full household fixture: host (iOS) device claims openly, mints a server
// invite, agent device enrolls bound to the derived household hash.
async function setupHousehold(env) {
  const householdHash = await deriveHouseholdHash(SYNC_CODE, HOUSEHOLD_ID);
  const host = makeDevice('ios-phone');
  const agent = makeDevice('agent');
  const enrollHost = await postJsonRaw(env, '/devices', {
    deviceId: host.deviceId, publicKey: host.publicKey,
    displayName: host.displayName, householdHash,
  });
  assert.equal(enrollHost.status, 201);
  const ts = nextTs(host);
  const sig = await deviceSign(host, 'POST', `/sync/${householdHash}/invites`, ts);
  const inviteRes = await handleRequest(new Request(url(`/sync/${householdHash}/invites`), {
    method: 'POST',
    headers: { 'x-device-id': host.deviceId, 'x-device-ts': ts, 'x-device-sig': sig },
  }), env);
  assert.equal(inviteRes.status, 201);
  const { code } = (await inviteRes.json()).data;
  const enrollAgent = await postJsonRaw(env, '/devices', {
    deviceId: agent.deviceId, publicKey: agent.publicKey,
    displayName: 'agent', householdHash, inviteCode: code,
  });
  assert.equal(enrollAgent.status, 201);
  return { householdHash, host, agent };
}

async function agentRequest(env, agent, method, path, { body = null, secret = 'hex', syncCode = SYNC_CODE, headersExtra = null } = {}) {
  const ts = nextTs(agent);
  const bodyText = body === null ? '' : JSON.stringify(body);
  const sig = await deviceSign(agent, method, path, ts, bodyText);
  const secretHex = await sha256Hex(syncCode);
  const agentCanonical = `agent\n${method}\n${path}\n${ts}\n${secretHex}`;
  const agentSig = nodeSign(null, Buffer.from(agentCanonical, 'utf8'), agent.privateKey).toString('base64');
  const headers = {
    'Content-Type': 'application/json',
    'x-device-id': agent.deviceId,
    'x-device-ts': ts,
    'x-device-sig': sig,
    'x-agent-sig': agentSig,
  };
  if (secret === 'hex') {
    headers['x-household-secret'] = Buffer.from(syncCode).toString('hex');
    headers['x-household-id'] = HOUSEHOLD_ID;
  } else if (secret === 'kc3') {
    headers['x-household-secret'] = makeKc3(HOUSEHOLD_ID, syncCode);
  }
  if (headersExtra) Object.assign(headers, headersExtra);
  return handleRequest(new Request(url(path), {
    method,
    headers,
    ...(bodyText ? { body: bodyText } : {}),
  }), env);
}

// Seals a payload exactly like iOS and PUTs it via the blind sync route
// signed by the host device.
async function iosPut(env, host, householdHash, syncCode, monthKey, change) {
  const sealed = sealPayload(syncCode, monthKey, change);
  const kid = await deriveKid(syncCode);
  const envelope = {
    v: 1,
    alg: 'ChaChaPoly-256',
    kid,
    householdHash,
    id: upUuid(crypto.randomUUID()),
    entity: 'outbox',
    updatedAt: new Date().toISOString(),
    deviceId: upUuid(host.deviceId),
    deleted: false,
    nonce: sealed.nonce,
    ciphertext: sealed.ciphertext,
  };
  const bodyText = JSON.stringify([envelope]);
  const ts = nextTs(host);
  const sig = await deviceSign(host, 'PUT', `/sync/${householdHash}`, ts, bodyText);
  return handleRequest(new Request(url(`/sync/${householdHash}`), {
    method: 'PUT',
    headers: {
      'Content-Type': 'application/json',
      'x-device-id': host.deviceId, 'x-device-ts': ts, 'x-device-sig': sig,
    },
    body: bodyText,
  }), env);
}

describe('agent REST API', () => {
  let env;
  beforeEach(() => {
    resetRateLimits();
    env = makeEnv();
  });

  it('accounts CRUD: create/get/list/patch/close/delete, institutionName immutable', async () => {
    const { agent } = await setupHousehold(env);
    const created = await agentRequest(env, agent, 'POST', '/agent/accounts', {
      body: {
        kind: 'banking', subtype: 'checking', nickname: 'Everyday',
        institutionName: 'First Bank', startingBalance: 125000,
      },
    });
    assert.equal(created.status, 201);
    const account = (await created.json()).data.account;
    assert.match(account.id, /^[0-9a-f-]{36}$/);
    assert.equal(account.nickname, 'Everyday');
    assert.equal(account.institutionName, 'First Bank');

    const fetched = await agentRequest(env, agent, 'GET', `/agent/accounts/${account.id}`);
    assert.equal(fetched.status, 200);
    assert.equal((await fetched.json()).data.account.nickname, 'Everyday');

    const list = await agentRequest(env, agent, 'GET', '/agent/accounts');
    assert.equal((await list.json()).data.accounts.length, 1);

    const immutable = await agentRequest(env, agent, 'PATCH', `/agent/accounts/${account.id}`, {
      body: { institutionName: 'Other Bank' },
    });
    assert.equal(immutable.status, 400);
    assert.equal((await immutable.json()).reason, 'immutable-field');

    const patched = await agentRequest(env, agent, 'PATCH', `/agent/accounts/${account.id}`, {
      body: { nickname: 'Everyday Checking', offBudget: true },
    });
    assert.equal(patched.status, 200);
    const patchedAccount = (await patched.json()).data.account;
    assert.equal(patchedAccount.nickname, 'Everyday Checking');
    assert.equal(patchedAccount.institutionName, 'First Bank');

    const closed = await agentRequest(env, agent, 'POST', `/agent/accounts/${account.id}/close`, { body: {} });
    assert.equal(closed.status, 200);
    assert.ok((await closed.json()).data.account.closedAt);

    const deleted = await agentRequest(env, agent, 'DELETE', `/agent/accounts/${account.id}`);
    assert.equal(deleted.status, 200);
    assert.equal((await deleted.json()).data.account.tombstone, true);

    const gone = await agentRequest(env, agent, 'GET', `/agent/accounts/${account.id}`);
    assert.equal(gone.status, 404);
    const empty = await agentRequest(env, agent, 'GET', '/agent/accounts');
    assert.equal((await empty.json()).data.accounts.length, 0);
  });

  it('banking account requires subtype; cash drops subtype and institution', async () => {
    const { agent } = await setupHousehold(env);
    const bad = await agentRequest(env, agent, 'POST', '/agent/accounts', {
      body: { kind: 'banking', nickname: 'NoSubtype' },
    });
    assert.equal(bad.status, 400);
    const cash = await agentRequest(env, agent, 'POST', '/agent/accounts', {
      body: { kind: 'cash', nickname: 'Wallet', institutionName: 'Ignored', subtype: 'checking' },
    });
    assert.equal(cash.status, 201);
    const acct = (await cash.json()).data.account;
    assert.equal(acct.institutionName, '');
    assert.equal(acct.subtype, undefined);
  });

  it('transactions CRUD with splits validation and tombstone delete', async () => {
    const { agent } = await setupHousehold(env);
    const badSplit = await agentRequest(env, agent, 'POST', '/agent/transactions', {
      body: {
        date: '2026-01-15T12:00:00.000Z', payee: 'Grocer', amountCents: 10000,
        splits: [
          { categoryID: crypto.randomUUID(), amountCents: 6000, note: 'a' },
          { categoryID: crypto.randomUUID(), amountCents: 3000, note: 'b' },
        ],
      },
    });
    assert.equal(badSplit.status, 400);
    assert.equal((await badSplit.json()).reason, 'invalid-splits');

    const created = await agentRequest(env, agent, 'POST', '/agent/transactions', {
      body: {
        date: '2026-01-15T12:00:00.000Z', payee: 'Grocer', amountCents: 10000, note: 'weekly',
        splits: [
          { categoryID: crypto.randomUUID(), amountCents: 6000, note: 'a' },
          { categoryID: crypto.randomUUID(), amountCents: 4000, note: 'b' },
        ],
      },
    });
    assert.equal(created.status, 201);
    const tx = (await created.json()).data.transaction;
    assert.equal(tx.splits.length, 2);

    const byMonth = await agentRequest(env, agent, 'GET', '/agent/transactions?month=2026-01');
    assert.equal((await byMonth.json()).data.total, 1);
    const otherMonth = await agentRequest(env, agent, 'GET', '/agent/transactions?month=2026-02');
    assert.equal((await otherMonth.json()).data.total, 0);

    const patched = await agentRequest(env, agent, 'PATCH', `/agent/transactions/${tx.id}`, {
      body: { cleared: true, note: 'weekly groceries' },
    });
    assert.equal(patched.status, 200);
    assert.equal((await patched.json()).data.transaction.cleared, true);

    const deleted = await agentRequest(env, agent, 'DELETE', `/agent/transactions/${tx.id}`);
    assert.equal(deleted.status, 200);
    assert.equal((await deleted.json()).data.deleted, true);
    const gone = await agentRequest(env, agent, 'GET', `/agent/transactions/${tx.id}`);
    assert.equal(gone.status, 404);
  });

  it('budgets: structure/income/plan/cover round-trip with derived spent', async () => {
    const { agent } = await setupHousehold(env);
    const groupId = crypto.randomUUID();
    const catA = crypto.randomUUID();
    const catB = crypto.randomUUID();
    const structure = {
      groups: [{
        id: groupId, name: 'Living',
        categories: [
          { id: catA, name: 'Groceries', planned: 40000 },
          { id: catB, name: 'Household', planned: 10000 },
        ],
      }],
    };
    const put = await agentRequest(env, agent, 'PUT', '/agent/budgets/2026-01/structure', { body: structure });
    assert.equal(put.status, 200);

    const income = await agentRequest(env, agent, 'PUT', '/agent/budgets/2026-01/income', {
      body: { plannedIncome: 500000 },
    });
    assert.equal(income.status, 200);

    const plan = await agentRequest(env, agent, 'PUT', '/agent/budgets/2026-01/plan', {
      body: { categoryID: catA, cents: 10000 },
    });
    assert.equal(plan.status, 200);
    const badPlan = await agentRequest(env, agent, 'PUT', '/agent/budgets/2026-01/plan', {
      body: { categoryID: crypto.randomUUID(), cents: 1 },
    });
    assert.equal(badPlan.status, 400);
    assert.equal((await badPlan.json()).reason, 'unknown-category');

    // A categorized outflow shows up as derived spent and overspends catA
    // (12345 spent vs 10000 planned), opening a cover hole of 2345.
    const tx = await agentRequest(env, agent, 'POST', '/agent/transactions', {
      body: { date: '2026-01-10T00:00:00.000Z', payee: 'Market', amountCents: 12345, categoryID: catA },
    });
    assert.equal(tx.status, 201);

    const cover = await agentRequest(env, agent, 'PUT', '/agent/budgets/2026-01/cover', {
      body: { from: catB, to: catA, cents: 5000 },
    });
    assert.equal(cover.status, 200);

    const budgetRes = await agentRequest(env, agent, 'GET', '/agent/budgets/2026-01');
    assert.equal(budgetRes.status, 200);
    const budget = (await budgetRes.json()).data.budget;
    assert.equal(budget.plannedIncome, 500000);
    const cats = budget.groups[0].categories;
    const a = cats.find(c => c.id === catA);
    const b = cats.find(c => c.id === catB);
    // Cover clamps to the overspend hole (2345), exactly like iOS.
    assert.equal(a.planned, 10000 + 2345);
    assert.equal(a.spent, 12345);
    assert.equal(b.planned, 10000 - 2345);

    const missing = await agentRequest(env, agent, 'GET', '/agent/budgets/2027-05');
    assert.equal(missing.status, 404);
    const badMonth = await agentRequest(env, agent, 'GET', '/agent/budgets/2026-13');
    assert.equal(badMonth.status, 400);
  });

  it('payees + aliases + merge', async () => {
    const { agent } = await setupHousehold(env);
    const p1 = await agentRequest(env, agent, 'POST', '/agent/payees', { body: { name: 'Coffee Shop' } });
    assert.equal(p1.status, 201);
    const payee1 = (await p1.json()).data.payee;
    const p2 = await agentRequest(env, agent, 'POST', '/agent/payees', { body: { name: 'Cafe' } });
    const payee2 = (await p2.json()).data.payee;

    const alias = await agentRequest(env, agent, 'POST', '/agent/payee-aliases', {
      body: { payeeID: payee1.id, pattern: 'COFFEE*', match: 'contains' },
    });
    assert.equal(alias.status, 201);
    const aliasRow = (await alias.json()).data.alias;
    const aliases = await agentRequest(env, agent, 'GET', `/agent/payee-aliases?payeeID=${payee1.id}`);
    assert.equal((await aliases.json()).data.aliases.length, 1);

    const merged = await agentRequest(env, agent, 'POST', `/agent/payees/${payee2.id}/merge`, {
      body: { intoId: payee1.id },
    });
    assert.equal(merged.status, 200);
    const mergedRow = (await merged.json()).data.payee;
    assert.equal(mergedRow.mergedInto, payee1.id);
    assert.equal(mergedRow.tombstone, true);

    const delAlias = await agentRequest(env, agent, 'DELETE', `/agent/payee-aliases/${aliasRow.id}`);
    assert.equal(delAlias.status, 200);
    const list = await agentRequest(env, agent, 'GET', '/agent/payees');
    assert.deepEqual((await list.json()).data.payees.map(p => p.id), [payee1.id]);
  });

  it('auth: unsigned 401, device-sig-only 401, wrong secret 403, tampered agent-sig 401', async () => {
    const { agent } = await setupHousehold(env);
    const unsigned = await handleRequest(new Request(url('/agent/accounts')), env);
    assert.equal(unsigned.status, 401);

    // Valid device signature but no household secret at all.
    const ts = nextTs(agent);
    const sig = await deviceSign(agent, 'GET', '/agent/accounts', ts);
    const noSecret = await handleRequest(new Request(url('/agent/accounts'), {
      headers: { 'x-device-id': agent.deviceId, 'x-device-ts': ts, 'x-device-sig': sig },
    }), env);
    assert.equal(noSecret.status, 401);

    // Correctly signed (incl. agent-sig) but wrong syncCode: derived hash
    // does not match the device binding -> same 403 as a foreign household.
    const wrong = await agentRequest(env, agent, 'GET', '/agent/accounts', { syncCode: WRONG_CODE });
    assert.equal(wrong.status, 403);
    assert.equal((await wrong.json()).reason, 'household-mismatch');

    // Tampered agent signature (signed over a different canonical string).
    const tampered = await agentRequest(env, agent, 'GET', '/agent/accounts', {
      headersExtra: { 'x-agent-sig': Buffer.from(new Uint8Array(64)).toString('base64') },
    });
    assert.equal(tampered.status, 401);

    // Hex secret without household id cannot derive the binding.
    const noHid = await agentRequest(env, agent, 'GET', '/agent/accounts', {
      headersExtra: { 'x-household-id': '' },
    });
    assert.equal(noHid.status, 401);
  });

  it('auth: kc3 invite secret form works; hash alone yields no plaintext', async () => {
    const { agent, householdHash } = await setupHousehold(env);
    const created = await agentRequest(env, agent, 'POST', '/agent/accounts', {
      body: { kind: 'cash', nickname: 'Wallet' },
    });
    assert.equal(created.status, 201);

    const viaKc3 = await agentRequest(env, agent, 'GET', '/agent/accounts', { secret: 'kc3' });
    assert.equal(viaKc3.status, 200);
    assert.equal((await viaKc3.json()).data.accounts.length, 1);

    // Blind read with the hash alone returns only opaque envelopes whose
    // ciphertext contains no plaintext.
    const blind = await handleRequest(new Request(url(`/sync/${householdHash}`)), env);
    assert.equal(blind.status, 200);
    const envelopes = (await blind.json()).data.envelopes;
    assert.ok(envelopes.length >= 1);
    for (const e of envelopes) {
      assert.ok(!Buffer.from(e.ciphertext, 'base64').includes(Buffer.from('Wallet')));
      assert.ok(!Buffer.from(e.ciphertext, 'base64').includes(Buffer.from('cash')));
    }
    const row = env.DB.prepare('SELECT ciphertext FROM e2e_envelopes LIMIT 1').first();
    assert.ok(row && typeof row.ciphertext === 'string');
  });

  it('auth: replayed request 401, revoked agent device 401, cross-household 403', async () => {
    const { agent, householdHash } = await setupHousehold(env);

    // Capture one fully-signed request and replay it verbatim.
    const ts = nextTs(agent);
    const sig = await deviceSign(agent, 'GET', '/agent/accounts', ts);
    const secretHex = await sha256Hex(SYNC_CODE);
    const agentSig = nodeSign(
      null,
      Buffer.from(`agent\nGET\n/agent/accounts\n${ts}\n${secretHex}`, 'utf8'),
      agent.privateKey,
    ).toString('base64');
    const headers = {
      'x-device-id': agent.deviceId, 'x-device-ts': ts, 'x-device-sig': sig,
      'x-agent-sig': agentSig, 'x-household-secret': SYNC_CODE_HEX, 'x-household-id': HOUSEHOLD_ID,
    };
    const first = await handleRequest(new Request(url('/agent/accounts'), { headers }), env);
    assert.equal(first.status, 200);
    const replay = await handleRequest(new Request(url('/agent/accounts'), { headers }), env);
    assert.equal(replay.status, 401);

    // Revoked agent device: self-revoke with a fresh device signature,
    // then even perfectly-signed agent requests fail at authenticateDevice.
    const rts = nextTs(agent);
    const rsig = await deviceSign(agent, 'POST', `/devices/${agent.deviceId}/revoke`, rts);
    const revoke = await handleRequest(new Request(url(`/devices/${agent.deviceId}/revoke`), {
      method: 'POST',
      headers: { 'x-device-id': agent.deviceId, 'x-device-ts': rts, 'x-device-sig': rsig },
    }), env);
    assert.equal(revoke.status, 200);
    const afterRevoke = await agentRequest(env, agent, 'GET', '/agent/accounts');
    assert.equal(afterRevoke.status, 401);

    // A device bound to another household presenting this household's
    // secret is rejected (403, binding mismatch).
    const otherHash = await deriveHouseholdHash(WRONG_CODE, HOUSEHOLD_ID);
    const foreign = makeDevice('foreign-agent');
    const enrollForeign = await postJsonRaw(env, '/devices', {
      deviceId: foreign.deviceId, publicKey: foreign.publicKey,
      displayName: 'foreign', householdHash: otherHash,
    });
    assert.equal(enrollForeign.status, 201);
    const cross = await agentRequest(env, foreign, 'GET', '/agent/accounts');
    assert.equal(cross.status, 403);
    void householdHash;
  });

  it('LWW: agent write stamps newer than a future-clocked iOS row; stale iOS writes lose', async () => {
    const { agent, host, householdHash } = await setupHousehold(env);
    const accountId = crypto.randomUUID();
    const future = new Date(Date.now() + 60_000).toISOString();
    const iosWrite = await iosPut(env, host, householdHash, SYNC_CODE, '', {
      kind: 'account',
      account: {
        id: accountId, kind: 'banking', subtype: 'savings', nickname: 'iOS Savings',
        institutionName: 'Bank', startingBalance: 100, offBudget: false,
        tombstone: false, updatedAt: future,
      },
    });
    assert.equal(iosWrite.status, 200);

    // Agent reads the iOS-sealed row through plaintext REST...
    const read = await agentRequest(env, agent, 'GET', `/agent/accounts/${accountId}`);
    assert.equal(read.status, 200);
    assert.equal((await read.json()).data.account.nickname, 'iOS Savings');

    // ...and its PATCH must carry a strictly newer row clock.
    const patched = await agentRequest(env, agent, 'PATCH', `/agent/accounts/${accountId}`, {
      body: { nickname: 'Agent Savings' },
    });
    assert.equal(patched.status, 200);
    const patchedAccount = (await patched.json()).data.account;
    assert.ok(Date.parse(patchedAccount.updatedAt) > Date.parse(future));

    // A stale iOS write (older row clock) must not clobber the agent write.
    const stale = await iosPut(env, host, householdHash, SYNC_CODE, '', {
      kind: 'account',
      account: {
        id: accountId, kind: 'banking', subtype: 'savings', nickname: 'Stale iOS',
        institutionName: 'Bank', startingBalance: 100, offBudget: false,
        tombstone: false, updatedAt: '2020-01-01T00:00:00.000Z',
      },
    });
    assert.equal(stale.status, 200);
    const after = await agentRequest(env, agent, 'GET', `/agent/accounts/${accountId}`);
    assert.equal((await after.json()).data.account.nickname, 'Agent Savings');
  });

  it('LWW: transaction tombstone beats a stale resurrection write', async () => {
    const { agent, host, householdHash } = await setupHousehold(env);
    const created = await agentRequest(env, agent, 'POST', '/agent/transactions', {
      body: { date: '2026-01-05T00:00:00.000Z', payee: 'Shop', amountCents: 500 },
    });
    const tx = (await created.json()).data.transaction;
    const deleted = await agentRequest(env, agent, 'DELETE', `/agent/transactions/${tx.id}`);
    assert.equal(deleted.status, 200);

    const resurrect = await iosPut(env, host, householdHash, SYNC_CODE, '2026-01', {
      kind: 'transaction',
      transaction: {
        id: tx.id, date: tx.date, payee: 'Shop', amountCents: 500, note: '',
        cleared: true, isOpeningBalance: false, updatedAt: tx.updatedAt,
      },
    });
    assert.equal(resurrect.status, 200);
    const gone = await agentRequest(env, agent, 'GET', `/agent/transactions/${tx.id}`);
    assert.equal(gone.status, 404);
  });

  it('routing: unknown agent route 404, wrong method 405', async () => {
    const { agent } = await setupHousehold(env);
    const unknown = await agentRequest(env, agent, 'GET', '/agent/widgets');
    assert.equal(unknown.status, 404);
    const wrongMethod = await agentRequest(env, agent, 'PUT', '/agent/accounts', { body: {} });
    assert.equal(wrongMethod.status, 405);
  });
});
