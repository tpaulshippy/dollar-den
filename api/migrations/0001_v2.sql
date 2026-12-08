-- Dollar Den v2 schema (fresh install): blind E2E sync + Ed25519 device
-- enrollment bound to households via invite codes.
--
-- Single migration for a zero-data fresh install: the idempotent union of
-- the old 0003_e2e.sql + 0004_household_binding.sql (CREATE TABLE IF NOT
-- EXISTS throughout, no ALTER, no seeds). The deploy job replays every file
-- under migrations/ on each deploy, so idempotency is mandatory.
--
-- The server is blind: it never recomputes household hashes or decrypts
-- envelopes -- it only checks `householdHash === :hash` path param and
-- stores opaque routing JSON.
--
--   devices            <- Ed25519 device identities (raw 32B public key, b64)
--   e2e_envelopes      <- opaque outbox envelopes per (household_hash, id),
--                         LWW on updated_at (ISO8601 strings sort
--                         lexicographically)
--   device_households  <- enrollment binding: which 64-hex household hash a
--                         device may write. PUT rejects any signed device
--                         whose binding != the :hash path param (403), so a
--                         device enrolled for household A can never write
--                         household B even when it learns B's hash. (DELETE
--                         is gone entirely -- 410 -- so it needs no gate.)
--                         A separate table (not a devices column) so replays
--                         stay idempotent: ALTER ... ADD COLUMN has no
--                         IF NOT EXISTS in SQLite/D1 and would fail on every
--                         later deploy replay (duplicate column).
--   household_invites  <- single-use, 24h server invite codes. The first
--                         device to claim a household binds openly (no invite
--                         exists to mint one with); every later join, and
--                         every household switch, consumes an invite minted
--                         by a device already bound to that household.

CREATE TABLE IF NOT EXISTS devices (
  device_id TEXT PRIMARY KEY,
  public_key TEXT NOT NULL,
  display_name TEXT NOT NULL DEFAULT '',
  revoked_at INTEGER NULL,
  -- Last accepted x-device-ts (unix millis). The replay guard requires every
  -- signed request's ts to strictly exceed this value and advances it on
  -- success, so a captured request can never be replayed.
  last_seen_ts INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE IF NOT EXISTS e2e_envelopes (
  household_hash TEXT NOT NULL,
  id TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  device_id TEXT NOT NULL DEFAULT '',
  deleted INTEGER NOT NULL DEFAULT 0,
  header TEXT NOT NULL,
  nonce TEXT NOT NULL,
  ciphertext TEXT NOT NULL,
  PRIMARY KEY (household_hash, id)
);
CREATE INDEX IF NOT EXISTS idx_e2e_household_updated ON e2e_envelopes (household_hash, updated_at);

CREATE TABLE IF NOT EXISTS device_households (
  device_id TEXT PRIMARY KEY,
  household_hash TEXT NOT NULL,
  bound_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE IF NOT EXISTS household_invites (
  code TEXT PRIMARY KEY,
  household_hash TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  -- Unix seconds; enforced in SQL (unixepoch() + 86400) so expiry never
  -- depends on which clock a test or caller passes in.
  expires_at INTEGER NOT NULL,
  used_at INTEGER NULL,
  used_by TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_household_invites_household
  ON household_invites (household_hash, used_at);
