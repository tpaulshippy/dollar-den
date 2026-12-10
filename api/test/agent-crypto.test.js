// Agent crypto (ChaCha20-Poly1305) + identity (kid/householdHash/kc3) tests.
// RFC 8439 §2.8.2 AEAD vector + identity known-answer vectors.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  chachaPolyDecrypt,
  chachaPolyEncrypt,
  decodeB64Strict,
  encodeB64,
  sha256,
  sha256Hex,
} from '../src/agentCrypto.ts';
import {
  deriveHouseholdHash,
  deriveKid,
  parseKc3Invite,
  parseSyncCodeHex,
} from '../src/agentIdentity.ts';

function hexToBytes(hex) {
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}

function bytesToHex(bytes) {
  let out = '';
  for (const b of bytes) out += b.toString(16).padStart(2, '0');
  return out;
}

function b64UrlNoPad(bytes) {
  return encodeB64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

const RFC_PLAINTEXT =
  "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
const RFC_KEY = hexToBytes(
  '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f',
);
const RFC_NONCE = hexToBytes('070000004041424344454647');
// RFC 8439 §2.8.2 ciphertext (114 bytes; ChaCha20 keystream is AAD-
// independent). NOTE: the RFC example uses AAD 50515253c0c1c2c3c4c5c6c7,
// whose tag is 1ae10b594f09e26a7e902ecbd0600691. This API takes no AAD
// (FILE 1 spec), so the correct tag for the same key/nonce/plaintext is
// the no-AAD tag below (verified against Python `cryptography`).
const RFC_CIPHERTEXT_HEX =
  'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116';
const RFC_TAG_HEX = '6a23a4681fd59456aea1d29f82477216'; // no-AAD tag (see above)

describe('ChaCha20-Poly1305 (RFC 8439 §2.8.2)', () => {
  it('encrypts to the RFC ciphertext||tag', () => {
    const plaintext = new TextEncoder().encode(RFC_PLAINTEXT);
    const out = chachaPolyEncrypt(RFC_KEY, RFC_NONCE, plaintext);
    assert.equal(bytesToHex(out), RFC_CIPHERTEXT_HEX + RFC_TAG_HEX);
    assert.ok(bytesToHex(out).endsWith(RFC_TAG_HEX));
  });

  it('decrypts ct||tag back to the plaintext', () => {
    const plaintext = new TextEncoder().encode(RFC_PLAINTEXT);
    const ctAndTag = hexToBytes(RFC_CIPHERTEXT_HEX + RFC_TAG_HEX);
    const decrypted = chachaPolyDecrypt(RFC_KEY, RFC_NONCE, ctAndTag);
    assert.deepEqual(decrypted, plaintext);
  });

  it('returns null on tampered tag', () => {
    const ctAndTag = hexToBytes(RFC_CIPHERTEXT_HEX + RFC_TAG_HEX);
    ctAndTag[ctAndTag.length - 1] ^= 0x01;
    assert.equal(chachaPolyDecrypt(RFC_KEY, RFC_NONCE, ctAndTag), null);
  });

  it('returns null on tampered ciphertext', () => {
    const ctAndTag = hexToBytes(RFC_CIPHERTEXT_HEX + RFC_TAG_HEX);
    ctAndTag[0] ^= 0x01;
    assert.equal(chachaPolyDecrypt(RFC_KEY, RFC_NONCE, ctAndTag), null);
  });

  it('returns null (never throws) on short input / wrong key or nonce', () => {
    assert.equal(chachaPolyDecrypt(RFC_KEY, RFC_NONCE, new Uint8Array(10)), null);
    const ctAndTag = chachaPolyEncrypt(RFC_KEY, RFC_NONCE, new Uint8Array([1, 2, 3]));
    const wrongKey = new Uint8Array(32);
    const wrongNonce = new Uint8Array(12);
    assert.equal(chachaPolyDecrypt(wrongKey, RFC_NONCE, ctAndTag), null);
    assert.equal(chachaPolyDecrypt(RFC_KEY, wrongNonce, ctAndTag), null);
  });

  it('round-trips random keys/nonces/plaintexts incl. empty and block edges', () => {
    for (const len of [0, 1, 15, 16, 17, 63, 64, 65, 255]) {
      const key = crypto.getRandomValues(new Uint8Array(32));
      const nonce = crypto.getRandomValues(new Uint8Array(12));
      const plaintext = crypto.getRandomValues(new Uint8Array(len));
      const ctAndTag = chachaPolyEncrypt(key, nonce, plaintext);
      assert.equal(ctAndTag.length, len + 16);
      assert.deepEqual(chachaPolyDecrypt(key, nonce, ctAndTag), plaintext);
    }
  });
});

describe('base64 + sha256 helpers', () => {
  it('encodeB64/decodeB64Strict round-trip and strictness', () => {
    const bytes = new Uint8Array([0, 1, 2, 253, 254, 255]);
    const encoded = encodeB64(bytes);
    assert.equal(encoded, 'AAEC/f7/');
    assert.deepEqual(decodeB64Strict(encoded), bytes);
    assert.equal(decodeB64Strict('AB=C'), null); // non-trailing padding
    assert.equal(decodeB64Strict('not base64!'), null);
    assert.equal(decodeB64Strict(''), null);
  });

  it('sha256 / sha256Hex match the known "abc" digest', async () => {
    const input = new TextEncoder().encode('abc');
    const expected = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
    assert.equal(await sha256Hex(input), expected);
    assert.equal(bytesToHex(await sha256(input)), expected);
  });
});

const SYNC_CODE = new Uint8Array(32);
for (let i = 0; i < 32; i++) SYNC_CODE[i] = i; // 00..1f
const HOUSEHOLD_ID = '123E4567-E89B-12D3-A456-426614174000';
const EXPECTED_KID = 'Yw3NKWbEM2aR';
const EXPECTED_HASH =
  '245fabb2eaccedda30f655b551bf26aa52b8652803351efa5fa88482dd4dffea';
const KC3 =
  'kc3.AyQxMjNFNDU2Ny1FODlCLTEyRDMtQTQ1Ni00MjY2MTQxNzQwMDAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHwA';

describe('agent identity vectors', () => {
  it('deriveKid matches known answer', async () => {
    assert.equal(await deriveKid(SYNC_CODE), EXPECTED_KID);
  });

  it('deriveHouseholdHash matches known answer', async () => {
    assert.equal(await deriveHouseholdHash(SYNC_CODE, HOUSEHOLD_ID), EXPECTED_HASH);
  });

  it('parseKc3Invite parses the known kc3 back to its inputs', () => {
    const parsed = parseKc3Invite(KC3);
    assert.ok(parsed);
    assert.equal(parsed.householdId, HOUSEHOLD_ID);
    assert.deepEqual(parsed.syncCode, SYNC_CODE);
    assert.equal(parsed.hint, null);
  });

  it('parseKc3Invite trims outer ASCII whitespace only', () => {
    const parsed = parseKc3Invite(` \t\n${KC3}\r\n `);
    assert.ok(parsed);
    assert.equal(parsed.householdId, HOUSEHOLD_ID);
    // Non-ASCII whitespace (NBSP) is not trimmed, so the prefix check fails.
    assert.equal(parseKc3Invite(` ${KC3}`), null);
  });

  it('parseKc3Invite round-trips a hint', () => {
    const encoder = new TextEncoder();
    const hid = encoder.encode(HOUSEHOLD_ID);
    const hint = encoder.encode('kitchen den');
    const payload = new Uint8Array(2 + hid.length + 32 + 1 + hint.length);
    payload[0] = 0x03;
    payload[1] = hid.length;
    payload.set(hid, 2);
    payload.set(SYNC_CODE, 2 + hid.length);
    payload[2 + hid.length + 32] = hint.length;
    payload.set(hint, 2 + hid.length + 32 + 1);
    const parsed = parseKc3Invite('kc3.' + b64UrlNoPad(payload));
    assert.ok(parsed);
    assert.equal(parsed.householdId, HOUSEHOLD_ID);
    assert.deepEqual(parsed.syncCode, SYNC_CODE);
    assert.equal(parsed.hint, 'kitchen den');
  });

  it('parseKc3Invite rejects bad prefix, padding, alphabet, empty, bad length', () => {
    assert.equal(parseKc3Invite('bad.' + KC3.slice(4)), null);
    assert.equal(parseKc3Invite(KC3 + '='), null); // padding char
    assert.equal(parseKc3Invite('kc3.ABCD*EFG'), null); // bad alphabet
    assert.equal(parseKc3Invite(''), null);
    assert.equal(parseKc3Invite('kc3.'), null);
    assert.equal(parseKc3Invite('kc3.A'), null); // len % 4 === 1
    assert.equal(parseKc3Invite(KC3.slice(0, -4)), null); // truncated payload
  });

  it('parseKc3Invite rejects wrong version byte', () => {
    const encoder = new TextEncoder();
    const hid = encoder.encode(HOUSEHOLD_ID);
    const payload = new Uint8Array(2 + hid.length + 32 + 1);
    payload[0] = 0x02; // wrong version
    payload[1] = hid.length;
    payload.set(hid, 2);
    payload.set(SYNC_CODE, 2 + hid.length);
    payload[2 + hid.length + 32] = 0;
    assert.equal(parseKc3Invite('kc3.' + b64UrlNoPad(payload)), null);
  });

  it('parseKc3Invite rejects non-UUID hid and hidLen 0', () => {
    const encoder = new TextEncoder();
    const badHid = encoder.encode('not-a-uuid');
    const payload = new Uint8Array(2 + badHid.length + 32 + 1);
    payload[0] = 0x03;
    payload[1] = badHid.length;
    payload.set(badHid, 2);
    payload.set(SYNC_CODE, 2 + badHid.length);
    assert.equal(parseKc3Invite('kc3.' + b64UrlNoPad(payload)), null);

    const payload2 = new Uint8Array(2 + 32 + 1);
    payload2[0] = 0x03;
    payload2[1] = 0;
    payload2.set(SYNC_CODE, 2);
    assert.equal(parseKc3Invite('kc3.' + b64UrlNoPad(payload2)), null);
  });

  it('parseSyncCodeHex accepts exactly 64 hex chars only', () => {
    const hex = bytesToHex(SYNC_CODE);
    assert.deepEqual(parseSyncCodeHex(hex), SYNC_CODE);
    assert.deepEqual(parseSyncCodeHex(hex.toUpperCase()), SYNC_CODE);
    assert.equal(parseSyncCodeHex(hex.slice(0, 63)), null);
    assert.equal(parseSyncCodeHex(hex + '00'), null);
    assert.equal(parseSyncCodeHex('zz' + hex.slice(2)), null);
    assert.equal(parseSyncCodeHex(''), null);
  });
});
