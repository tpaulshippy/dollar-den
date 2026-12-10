// ChaCha20-Poly1305 (RFC 8439, IETF, 12-byte nonce, no AAD) for the agent
// API. Node 22 WebCrypto lacks ChaCha20-Poly1305, so this is a pure-TS
// (erasable syntax only) implementation: standard JS + WebCrypto SHA-256
// only, no Node builtins, Workers-safe.
// Combined format matches CryptoKit sealed box minus nonce:
// ciphertext || tag(16).

export { decodeB64Strict } from './e2e.js';

/** Standard base64 with padding (btoa-based, like api/src/e2e.js). */
export function encodeB64(bytes: Uint8Array): string {
  let s = '';
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return btoa(s);
}

export async function sha256(bytes: Uint8Array): Promise<Uint8Array> {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return new Uint8Array(digest);
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await sha256(bytes);
  let out = '';
  for (let i = 0; i < digest.length; i++) {
    out += digest[i].toString(16).padStart(2, '0');
  }
  return out;
}

function readU32LE(bytes: Uint8Array, offset: number): number {
  return (
    (bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24)) >>>
    0
  );
}

function writeU32LE(out: Uint8Array, offset: number, value: number): void {
  out[offset] = value & 0xff;
  out[offset + 1] = (value >>> 8) & 0xff;
  out[offset + 2] = (value >>> 16) & 0xff;
  out[offset + 3] = (value >>> 24) & 0xff;
}

function rotl(v: number, n: number): number {
  return ((v << n) | (v >>> (32 - n))) >>> 0;
}

// ChaCha20 block function (RFC 8439 §2.3). Returns 64 keystream bytes.
function chachaBlock(
  key: Uint8Array,
  nonce: Uint8Array,
  counter: number,
): Uint8Array {
  const state = new Uint32Array(16);
  // "expand 32-byte k"
  state[0] = 0x61707865;
  state[1] = 0x3320646e;
  state[2] = 0x79622d32;
  state[3] = 0x6b206574;
  for (let i = 0; i < 8; i++) state[4 + i] = readU32LE(key, i * 4);
  state[12] = counter >>> 0;
  for (let i = 0; i < 3; i++) state[13 + i] = readU32LE(nonce, i * 4);

  const x = new Uint32Array(state);

  function qr(a: number, b: number, c: number, d: number): void {
    x[a] = (x[a] + x[b]) >>> 0;
    x[d] = rotl(x[d] ^ x[a], 16);
    x[c] = (x[c] + x[d]) >>> 0;
    x[b] = rotl(x[b] ^ x[c], 12);
    x[a] = (x[a] + x[b]) >>> 0;
    x[d] = rotl(x[d] ^ x[a], 8);
    x[c] = (x[c] + x[d]) >>> 0;
    x[b] = rotl(x[b] ^ x[c], 7);
  }

  for (let round = 0; round < 10; round++) {
    // Column rounds.
    qr(0, 4, 8, 12);
    qr(1, 5, 9, 13);
    qr(2, 6, 10, 14);
    qr(3, 7, 11, 15);
    // Diagonal rounds.
    qr(0, 5, 10, 15);
    qr(1, 6, 11, 12);
    qr(2, 7, 8, 13);
    qr(3, 4, 9, 14);
  }

  const out = new Uint8Array(64);
  for (let i = 0; i < 16; i++) {
    writeU32LE(out, i * 4, (x[i] + state[i]) >>> 0);
  }
  return out;
}

// XOR data with ChaCha20 keystream starting at `counter` (RFC 8439 §2.4).
function chachaXor(
  key: Uint8Array,
  nonce: Uint8Array,
  counter: number,
  data: Uint8Array,
): Uint8Array {
  const out = new Uint8Array(data.length);
  let offset = 0;
  let blockCounter = counter;
  while (offset < data.length) {
    const stream = chachaBlock(key, nonce, blockCounter);
    blockCounter = (blockCounter + 1) >>> 0;
    const take = Math.min(64, data.length - offset);
    for (let i = 0; i < take; i++) out[offset + i] = data[offset + i] ^ stream[i];
    offset += take;
  }
  return out;
}

function leBytesToBigInt(bytes: Uint8Array, start: number, length: number): bigint {
  let value = 0n;
  for (let i = length - 1; i >= 0; i--) {
    value = (value << 8n) | BigInt(bytes[start + i]);
  }
  return value;
}

function bigIntToLeBytes16(value: bigint): Uint8Array {
  const out = new Uint8Array(16);
  let v = value;
  for (let i = 0; i < 16; i++) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

// Poly1305 one-time authenticator (RFC 8439 §2.5), using BigInt for the
// 130-bit arithmetic (portable, Workers-safe standard JS).
function poly1305Tag(msg: Uint8Array, oneTimeKey: Uint8Array): Uint8Array {
  const rBytes = new Uint8Array(oneTimeKey.subarray(0, 16));
  // Clamp r: r[3], r[7], r[11], r[15] top nibble cleared; r[4], r[8], r[12]
  // bottom two bits cleared.
  rBytes[3] &= 15;
  rBytes[7] &= 15;
  rBytes[11] &= 15;
  rBytes[15] &= 15;
  rBytes[4] &= 252;
  rBytes[8] &= 252;
  rBytes[12] &= 252;
  const r = leBytesToBigInt(rBytes, 0, 16);
  const s = leBytesToBigInt(oneTimeKey, 16, 16);
  const p = (1n << 130n) - 5n;
  let acc = 0n;
  for (let offset = 0; offset < msg.length; offset += 16) {
    const take = Math.min(16, msg.length - offset);
    let n = leBytesToBigInt(msg, offset, take);
    n += 1n << BigInt(8 * take);
    acc = ((acc + n) * r) % p;
  }
  const tag = (acc + s) & ((1n << 128n) - 1n);
  return bigIntToLeBytes16(tag);
}

function writeU64LE(out: Uint8Array, offset: number, value: number): void {
  // Lengths here are far below 2^32, but write the full 64-bit LE form.
  let v = BigInt(value);
  for (let i = 0; i < 8; i++) {
    out[offset + i] = Number(v & 0xffn);
    v >>= 8n;
  }
}

// AEAD tag (RFC 8439 §2.8): Poly1305 over
// pad16(aad) || pad16(ct) || len(aad)64le || len(ct)64le, with aad empty,
// keyed by the first 32 bytes of ChaCha20 block 0.
function computeTag(
  key: Uint8Array,
  nonce: Uint8Array,
  ciphertext: Uint8Array,
): Uint8Array {
  const polyKey = chachaBlock(key, nonce, 0).subarray(0, 32);
  const ctPad = (16 - (ciphertext.length % 16)) % 16;
  // aad is empty, so pad16(aad) contributes nothing.
  const macData = new Uint8Array(ciphertext.length + ctPad + 16);
  macData.set(ciphertext, 0);
  // Trailing pad bytes and the aad-length field are already zero.
  writeU64LE(macData, ciphertext.length + ctPad + 8, ciphertext.length);
  return poly1305Tag(macData, polyKey);
}

/** Encrypt and append the 16-byte Poly1305 tag: ciphertext || tag. */
export function chachaPolyEncrypt(
  key: Uint8Array,
  nonce: Uint8Array,
  plaintext: Uint8Array,
): Uint8Array {
  if (key.length !== 32) throw new RangeError('key must be 32 bytes');
  if (nonce.length !== 12) throw new RangeError('nonce must be 12 bytes');
  const ciphertext = chachaXor(key, nonce, 1, plaintext);
  const tag = computeTag(key, nonce, ciphertext);
  const out = new Uint8Array(ciphertext.length + 16);
  out.set(ciphertext, 0);
  out.set(tag, ciphertext.length);
  return out;
}

/**
 * Decrypt ciphertext || tag. Returns the plaintext, or null on tag
 * mismatch (never throws on authentication failure).
 */
export function chachaPolyDecrypt(
  key: Uint8Array,
  nonce: Uint8Array,
  ciphertextAndTag: Uint8Array,
): Uint8Array | null {
  if (key.length !== 32 || nonce.length !== 12) return null;
  if (ciphertextAndTag.length < 16) return null;
  const ctLen = ciphertextAndTag.length - 16;
  const ciphertext = ciphertextAndTag.subarray(0, ctLen);
  const tag = ciphertextAndTag.subarray(ctLen);
  const expected = computeTag(key, nonce, ciphertext);
  // Constant-time-ish tag comparison.
  let diff = 0;
  for (let i = 0; i < 16; i++) diff |= expected[i] ^ tag[i];
  if (diff !== 0) return null;
  return chachaXor(key, nonce, 1, ciphertext);
}
