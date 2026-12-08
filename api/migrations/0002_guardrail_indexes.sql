-- Dollar Den 0002 guardrail indexes (Plan 05: Cloudflare-free backend).
--
-- Idempotent replay: CREATE INDEX IF NOT EXISTS only, no ALTER, no seeds,
-- no new tables/bindings. The deploy job replays every file under
-- migrations/ on each deploy, so a second replay must be a no-op (pinned by
-- api/test/guardrails.test.js "migration replay is idempotent").
--
-- The v2 server is blind (opaque envelopes): it never aggregates by
-- (account, date) or (category, month) — all math is client-side. This index
-- keeps the household-occupancy check cheap (enroll + invite-mint probe
-- active devices per household) so a household stays inside the D1 free
-- tier (5M reads/day, <50 queries/invocation). Envelope reads stay on the
-- 0001 indexes (PK prefix on household_hash + idx_e2e_household_updated);
-- SQLite cannot index the rowid pseudo-column, so the ?afterSeq cursor
-- relies on the rowid-ordered scan bounded by LIMIT (default 500).
--
-- Snapshots (Plan 04 Reflect/debt) ride the existing opaque envelope
-- pipeline as month-scoped `outbox` envelopes (entity stays "outbox"; the
-- loan/schedule/rule payload lives inside the ciphertext). No new table, no
-- new binding, no Worker aggregation — this migration intentionally adds
-- indexes only.

CREATE INDEX IF NOT EXISTS idx_e2e_household_id_updated
  ON e2e_envelopes (household_hash, id, updated_at);

CREATE INDEX IF NOT EXISTS idx_device_households_hash
  ON device_households (household_hash, device_id);
