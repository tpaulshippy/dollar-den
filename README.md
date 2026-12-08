# Dollar Den

A local-first household budgeting app: a native iOS client backed by a blind
end-to-end-encrypted sync worker. The server never sees your data — envelopes
are opaque, and the 64-hex household hash in the URL is the read capability.

This is a **fresh start, zero-data install**. There is no Actual Budget
compat: no `/sync/*`, `/account/*`, or `/email/*` routes, no protobuf sync
protocol, no passwords, no file blobs. If you are coming from the old
monorepo, nothing carries over — create a new household and enroll fresh
devices.

## Layout

- `apps/ios/` — native SwiftUI client (XcodeGen spec in `apps/ios/project.yml`;
  generate with `xcodegen generate` from `apps/ios/`). Talks only to the v2
  API at `https://dollarden.app/api` (override per-config via the
  `DOLLAR_DEN_SHIM_URL` build setting for local dev).
- `api/` — zero-dependency Cloudflare Worker (D1 only, no R2, no secrets).
  Routes:
  - `GET /health`, `GET /metrics`
  - `POST /v2/devices` — enroll a device (first claim on an empty household
    binds openly; later joins consume a single-use invite)
  - `POST /v2/devices/:id/revoke` — signed self-revocation
  - `POST /v2/sync/:hash/invites` — mint a 24h invite (signed, bound device)
  - `GET /v2/sync/:hash` — read envelopes (hash is the capability)
  - `PUT /v2/sync/:hash` — LWW upsert, signed + household-bound device only
  - `DELETE /v2/sync/:hash` — gone (`410`); tombstone via `PUT` instead
- `.github/workflows/` — `ios-check.yml` (pbxproj lists every source file),
  `ios-testflight.yml` (dispatch Xcode Cloud), `api.yml` (test + D1 deploy).

## API quickstart

```bash
# Unit tests (zero deps, node >= 22)
npm test --prefix api

# Local dev
npx -y wrangler@4.171.0 dev --working-dir api

# First deploy: create the D1 database, then deploy (CI resolves
# database_id by name on later deploys)
npx -y wrangler@4.171.0 d1 create dollarden
npx -y wrangler@4.171.0 deploy --working-dir api
```

D1 migrations live in `api/migrations/` and replay idempotently on every
deploy (`CREATE TABLE IF NOT EXISTS`, no `ALTER`, no seeds).
