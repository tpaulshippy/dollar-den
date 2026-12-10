# Dollar Den

A local-first household budgeting app: a native iOS client backed by a blind
end-to-end-encrypted sync worker. The server never sees your data — envelopes
are opaque, and the 64-hex household hash in the URL is the read capability.
One deliberate, opt-in exception: the agent REST API (see
[`api/AGENT.md`](api/AGENT.md)) decrypts envelopes **in memory only** while
serving a request from an enrolled, household-bound agent device that also
presents the household secret. Keys/plaintext are never persisted or logged,
and D1 stays opaque at rest; iOS sync remains blind. Anyone who can observe
the Worker runtime during an agent request can see that request's plaintext —
only enable agent access for households that accept that trade-off.

This is a **fresh start, zero-data install**. There is no Actual Budget
compat: no `/sync/*`, `/account/*`, or `/email/*` routes, no protobuf sync
protocol, no passwords, no file blobs. If you are coming from the old
monorepo, nothing carries over — create a new household and enroll fresh
devices.

## Layout

- `apps/ios/` — native SwiftUI client (XcodeGen spec in `apps/ios/project.yml`;
  generate with `xcodegen generate` from `apps/ios/`). Talks only to the
  API at `https://dollarden.app/api` (override per-config via the
  `DOLLAR_DEN_SHIM_URL` build setting for local dev).
- `api/` — zero-dependency Cloudflare Worker (D1 only, no R2, no secrets).
  Routes:
  - `GET /health`, `GET /metrics`
  - `POST /devices` — enroll a device (first claim on an empty household
    binds openly; later joins consume a single-use invite)
  - `POST /devices/:id/revoke` — signed self-revocation
  - `POST /sync/:hash/invites` — mint a 24h invite (signed, bound device)
  - `GET /sync/:hash/devices` — list enrolled devices (signed, bound device)
  - `GET /sync/:hash` — read envelopes (hash is the capability)
  - `PUT /sync/:hash` — LWW upsert, signed + household-bound device only
  - `DELETE /sync/:hash` — gone (`410`); tombstone via `PUT` instead
  - `/agent/*` — agent REST API (accounts, transactions, budgets, payees,
    payee aliases): enrolled agent device signature + household secret
    bound into a second signature; plaintext in memory only. See
    [`api/AGENT.md`](api/AGENT.md) for enrollment, endpoints, errors, and
    the runtime trust trade-off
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
