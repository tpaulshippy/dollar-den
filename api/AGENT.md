# Dollar Den Agent API — instructions for automated agents

Hand this document (plus the household's credentials, see "Credentials"
below) to an agent/script and it can read and write household data —
accounts, transactions, budgets, payees — over REST, without the iOS UI.
The API lives in the existing backend Worker (`api/`), same deployment as
sync. Reference client: [`examples/agent-client.mjs`](examples/agent-client.mjs)
(zero-dependency Node ≥ 22).

## Security consequence — read first

The iOS sync server is blind: it stores/opaque-forwards E2E envelopes and
never sees plaintext. **The agent API intentionally breaks that guarantee
at runtime, for agent requests only:** the Worker decrypts envelopes in
memory using the household secret presented with each request, and seals
writes back into the same opaque envelope store.

- Anyone able to observe/compromise the Worker runtime while an agent
  request is in flight (the operator, a runtime compromise, accidental
  logging) can see that request's plaintext and household key.
- Mitigations that are part of this design: keys/plaintext are
  memory-only (never persisted to D1 — storage stays opaque envelopes —
  and never logged); agent access needs **both** an enrolled,
  household-bound device signature **and** the household secret;
  revoking the agent device cuts access immediately without rotating the
  household key iOS devices share.
- Only use agent access for households that accept this trade-off.

## Credentials (operator provides these to the agent out-of-band)

1. **A `kc3.` invite** exported from iOS (Household → Share/export invite).
   It carries the householdId + 32-byte `syncCode` secret. Treat it like a
   password: HTTPS only, never commit, never log, never paste into public
   transcripts.
2. **A single-use server invite code** minted from iOS
   (`POST /sync/:hash/invites` by an enrolled iOS device; 24h validity).
   Used once to enroll the agent device. The operator can mint it in the
   iOS app's device/invite UI; the server invite code is *not* the `kc3.`
   code — both are needed, for different things.

From the `kc3.` code the agent derives (same algorithms as iOS):

```
householdHash = hexLower(SHA256("den-den-hh-v1" || syncCode || householdId))
kid           = first 12 chars of base64url-no-pad(SHA256(syncCode))
```

## Enrollment (once per agent device)

Generate an Ed25519 keypair locally, keep the private key in the agent's
secret store. Then:

```
POST /devices
{"deviceId": "<uuid v4>", "publicKey": "<std-b64 32-byte raw Ed25519 pubkey>",
 "displayName": "agent", "householdHash": "<derived above>",
 "inviteCode": "<32-hex server invite from step 2>"}
→ 201 {"status":"ok","data":{"deviceId":"..."}}
```

Use a fresh `deviceId` per agent identity. A revoked deviceId can never
rejoin (410) — recovery is a new deviceId + new invite.

## Per-request authentication

Every `/agent/*` request carries **four** credential pieces:

| Header | Value |
|---|---|
| `x-device-id` | enrolled agent device UUID |
| `x-device-ts` | unix **millis**, strictly increasing per device (±5 min window; replays rejected) |
| `x-device-sig` | std-b64 Ed25519 sig over `METHOD\npath+query\nts\nhexLower(SHA256(body))` (`path+query` with one leading `/api` segment stripped, exactly as the router sees it) |
| `x-household-secret` | the `kc3.` invite **or** 64-hex syncCode (if hex, also send `x-household-id: <uuid>`) |
| `x-agent-sig` | std-b64 Ed25519 sig (same key) over ``agent\nMETHOD\npath+query\nts\nhexLower(SHA256(syncCodeBytes))`` |

The agent signature binds the secret into the signed request: capturing
the secret header alone cannot be replayed (timestamp guard) or altered
without the device key. Wrong secret and wrong household both yield the
same `403 household-mismatch` (no oracle). The 64-hex household hash
alone grants nothing on these routes.

Responses mirror the rest of the API: `{"status":"ok","data":…}` or
`{"status":"error","reason":"…"}`.

## Endpoints (Phase 1)

All amounts are integer **cents**. Dates are ISO-8601 strings. `monthKey`
is `YYYY-MM`. IDs are UUIDs (the server generates one when omitted).
Writes are stamped by the server with a fresh `updatedAt` — do not send
your own clock; re-read before patching (see LWW below).

### Accounts — `institutionName` is immutable after creation

| Route | Notes |
|---|---|
| `GET /agent/accounts` | live (non-tombstoned) accounts |
| `GET /agent/accounts/:id` | one account |
| `POST /agent/accounts` | `{kind, nickname, institutionName?, startingBalance?, offBudget?, subtype?}`. `kind`: `banking\|cash\|creditCard`. Banking **requires** `subtype` (`checking\|savings\|moneyMarket\|other`); cash forces `institutionName=""` and no subtype; creditCard has no subtype. → `201 {account}` |
| `PATCH /agent/accounts/:id` | partial; changing `institutionName` → `400 immutable-field` |
| `POST /agent/accounts/:id/close` | `{closedAt?}` sets closed-at time |
| `DELETE /agent/accounts/:id` | tombstone write (row kept, hidden from reads) |

### Transactions

| Route | Notes |
|---|---|
| `GET /agent/transactions?month=YYYY-MM&accountID=&categoryID=&payeeID=&limit=&offset=` | sorted by date; `{transactions,total,limit,offset}` (limit ≤1000, default 500) |
| `GET /agent/transactions/:id` | |
| `POST /agent/transactions` | `{date, payee, amountCents, monthKey?, note?, cleared?, categoryID?, payeeID?, accountID?, checkNumber?, splits?}`. Positive `amountCents` = outflow. Money in is negative. `splits`: `[{categoryID?, amountCents, note}]` must sum **exactly** to `amountCents` (`400 invalid-splits` otherwise); with splits, the parent `categoryID` is dropped (iOS rule) → `201 {transaction}` |
| `PATCH /agent/transactions/:id` | partial; `null` clears optional fields (`categoryID`, `payeeID`, `accountID`, `checkNumber`, `splits`, …) |
| `DELETE /agent/transactions/:id` | sealed tombstone → `200 {deleted:true,id}`; later reads 404 |

### Budgets (per month)

| Route | Notes |
|---|---|
| `GET /agent/budgets/:monthKey` | `{monthKey, plannedIncome, groups:[{id,name,categories:[{id,name,planned,spent,carryover,isHidden,goalDef?,emoji?,colorHex?}]}], deletedGroupIDs, deletedCategoryIDs, structureUpdatedAt}`. `spent` is **derived** from transactions (splits counted per split category); iOS treats structure-carried `spent` as non-authoritative too. Unknown month → 404 |
| `PUT /agent/budgets/:monthKey/income` | `{plannedIncome}` (or `{cents}`) absolute set |
| `PUT /agent/budgets/:monthKey/plan` | `{categoryID, cents}` or `{plans:[{categoryID,cents},…]}`; unknown category → `400 unknown-category` (set structure first) |
| `PUT /agent/budgets/:monthKey/cover` | `{from, to, cents}` move planned `from`→`to`; iOS clamps to source remaining and target overspend hole, so an un-overspent target is a no-op — check the GET afterwards |
| `PUT /agent/budgets/:monthKey/structure` | `{groups:[…]}` full month structure (group/category names, order, hidden, planned defaults); server stamps the structure clock |

### Payees & aliases

| Route | Notes |
|---|---|
| `GET /agent/payees` / `GET /agent/payees/:id` | live payees |
| `POST /agent/payees` | `{name, favorite?, defaultCategoryID?}` → `201 {payee}` |
| `PATCH /agent/payees/:id` | rename etc. |
| `POST /agent/payees/:id/merge` | `{intoId}` — sets `mergedInto`, tombstones the source |
| `DELETE /agent/payees/:id` | tombstone write |
| `GET /agent/payee-aliases?payeeID=` / `GET …/:id` | aliases used for import matching |
| `POST /agent/payee-aliases` | `{payeeID, pattern, match: exact\|contains, position?}`; unknown payee → `400 invalid-payee` |
| `DELETE /agent/payee-aliases/:id` | tombstone write |

Phase 2 entities (income expectations, funds, loans, rules, recurring
schedules, month descriptors) are **not** exposed yet; they ride the same
envelope machinery when added.

## Error semantics

| Status | Reason | Meaning / what to do |
|---|---|---|
| 401 | `unauthorized` | Bad/missing device signature, replayed timestamp, revoked device, bad `x-agent-sig`, malformed secret. Re-sign with a fresh strictly-increasing ts; check enrollment/revocation |
| 403 | `household-mismatch` | Device binding ≠ derived household (wrong secret or wrong household — indistinguishable by design). Check the kc3/hex pairing |
| 400 | `invalid-payload`, `invalid-splits`, `immutable-field`, `unknown-category`, `invalid-month`, `invalid-payee` | Fix the body per the notes above |
| 404 | `not-found` | Unknown route, or row absent/tombstoned |
| 405 | `method-not-allowed` | Wrong verb for a known route |
| 409 | `already-exists`, `write-conflict` | Create raced an existing live id; re-read and PATCH instead |
| 413 | `payload-too-large`, `household-too-large` | Body >1 MiB, or household exceeds the 5000-envelope in-memory materialization cap for one request |

## LWW & tombstone rules agents must respect

- The server stamps every write's row clock to `max(now, current+1ms)`
  from a **fresh** read, so an agent write never clobbers a newer iOS
  write with a stale clock — but two writers editing the same row
  concurrently still resolve last-writer-wins by operation time. Re-read
  (`GET`) immediately before `PATCH`.
- Deletes are tombstones, not absence: a tombstoned id can be recreated
  by a fresh POST with that id (newer clock wins), and stale writers
  carrying older clocks lose silently (their envelope is stored but the
  row-level clock rejects it on the next read — verify by re-reading).
- Budget `plan`/`income`/`cover` are absolute sets/moves in arrival
  order with no client clock; `structure` is gated by its server-stamped
  clock. Don't send stale structure snapshots over newer ones.

## Secret-handling rules

- `syncCode` (inside kc3), the server invite code, and the Ed25519
  private key are passwords: secret store / env only, never commit, never
  log request headers or bodies, never echo them in agent transcripts.
- Serve this API over HTTPS only (the production custom domain does).
- Revoke a lost agent: `POST /devices/:id/revoke` signed by the device
  itself, or have any enrolled iOS device view it in the device list —
  revocation is instant and does not affect iOS devices.

## Local development

```bash
npm test --prefix api            # node:test incl. agent API + crypto vectors
npx -y wrangler@4.171.0 dev --working-dir api   # local backend on :8787
# apply local migrations if the local D1 is empty:
cd api && npx -y wrangler@4.171.0 d1 execute dollarden --local --file migrations/0001_v2.sql
cd api && npx -y wrangler@4.171.0 d1 execute dollarden --local --file migrations/0002_guardrail_indexes.sql
DD_BASE_URL=http://127.0.0.1:8787 node api/examples/agent-client.mjs
```

The example client walks the whole flow (host claim → invite → agent
enrollment → account/payee/budget/transaction CRUD → negative auth
checks) against a fresh local backend and prints each response.
