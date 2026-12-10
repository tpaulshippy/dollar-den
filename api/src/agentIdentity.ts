// Agent identity derivation + kc3 invite parsing (issue #33).
// Erasable TS only; zero dependencies beyond ./agentCrypto.ts (+ the
// strict base64 decoder re-exported from it / defined in ./e2e.js).

import { decodeB64Strict, encodeB64, sha256, sha256Hex } from './agentCrypto.ts';

const UUID_RE =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

function concatBytes(parts: Uint8Array[]): Uint8Array {
  let total = 0;
  for (const part of parts) total += part.length;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

function encodeB64UrlNoPad(bytes: Uint8Array): string {
  return encodeB64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/** First 12 chars of base64url-no-pad(SHA256(syncCode)). */
export async function deriveKid(syncCode: Uint8Array): Promise<string> {
  const digest = await sha256(syncCode);
  return encodeB64UrlNoPad(digest).slice(0, 12);
}

/**
 * hexLower(SHA256(utf8("den-den-hh-v1") || syncCode || utf8(householdId)))
 */
export async function deriveHouseholdHash(
  syncCode: Uint8Array,
  householdId: string,
): Promise<string> {
  const encoder = new TextEncoder();
  const input = concatBytes([
    encoder.encode('den-den-hh-v1'),
    syncCode,
    encoder.encode(householdId),
  ]);
  return sha256Hex(input);
}

// Trim outer ASCII whitespace only (HT LF VT FF CR SPACE), not Unicode.
function trimAsciiWhitespace(s: string): string {
  let start = 0;
  let end = s.length;
  const isAsciiWs = (code: number): boolean =>
    code === 0x20 || (code >= 0x09 && code <= 0x0d);
  while (start < end && isAsciiWs(s.charCodeAt(start))) start++;
  while (end > start && isAsciiWs(s.charCodeAt(end - 1))) end--;
  return s.slice(start, end);
}

/**
 * Parse "kc3." + base64urlNoPad(payload), where
 * payload = [0x03][hidLen u8][hid utf8][32 syncCode][hintLen u8][hint utf8].
 * Returns null on any malformation.
 */
export function parseKc3Invite(
  text: string,
): { householdId: string; syncCode: Uint8Array; hint: string | null } | null {
  if (typeof text !== 'string') return null;
  const trimmed = trimAsciiWhitespace(text);
  if (trimmed.length === 0) return null;
  if (!trimmed.startsWith('kc3.')) return null;
  const encoded = trimmed.slice(4);
  if (encoded.length === 0) return null;
  // Base64url alphabet only: no padding, no other characters, and a length
  // that cannot occur in base64 (len % 4 === 1) is invalid.
  if (!/^[A-Za-z0-9_-]+$/.test(encoded)) return null;
  if (encoded.length % 4 === 1) return null;

  const standard =
    encoded.replace(/-/g, '+').replace(/_/g, '/') +
    '='.repeat((4 - (encoded.length % 4)) % 4);
  const payload = decodeB64Strict(standard);
  if (payload === null) return null;

  // Minimum: version(1) + hidLen(1) + hid(>=1) + syncCode(32) + hintLen(1).
  if (payload.length < 1 + 1 + 1 + 32 + 1) return null;
  if (payload[0] !== 0x03) return null;
  const hidLen = payload[1];
  if (hidLen === 0) return null;
  const hidStart = 2;
  const syncStart = hidStart + hidLen;
  const hintLenPos = syncStart + 32;
  if (payload.length < hintLenPos + 1) return null;
  const hintLen = payload[hintLenPos];
  if (payload.length !== hintLenPos + 1 + hintLen) return null;

  const hidBytes = payload.subarray(hidStart, syncStart);
  const syncCode = payload.slice(syncStart, syncStart + 32);
  const hintBytes = payload.subarray(hintLenPos + 1);

  let householdId: string;
  let hint: string | null;
  try {
    const decoder = new TextDecoder('utf-8', { fatal: true });
    householdId = decoder.decode(hidBytes);
    hint = hintLen === 0 ? null : decoder.decode(hintBytes);
  } catch {
    return null;
  }
  if (!UUID_RE.test(householdId)) return null;
  return { householdId, syncCode, hint };
}

/** Exactly 64 hex chars -> 32 bytes, else null. */
export function parseSyncCodeHex(hex: string): Uint8Array | null {
  if (typeof hex !== 'string' || !/^[0-9a-fA-F]{64}$/.test(hex)) return null;
  const out = new Uint8Array(32);
  for (let i = 0; i < 32; i++) {
    out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}
