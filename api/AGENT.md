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
`{"status":"error","reason":"…"}`. If some envelopes currently fail to
decrypt under the presented secret, reads still succeed but carry
`"degraded": true` in `data` (state may be incomplete — investigate key
rotation/corruption before trusting creates); writes refuse with
`409 undecryptable-state` until the offending envelopes are replaced.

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
| `POST /agent/accounts` | `{kind, nickname, institutionName?, startingBalance?, offBudget?, subtype?, monthKey?}`. `kind`: `banking\|cash\|creditCard`. Banking **requires** `subtype` (`checking\|savings\|moneyMarket\|other`); cash forces `institutionName=""` and no subtype; creditCard has no subtype. Nickname is trimmed, must be non-blank and unique among live accounts (case-insensitive). Like iOS, creation also seals an opening-balance transaction (`isOpeningBalance`, note "Starting balance") into the given/current month. → `201 {account}` |
| `PATCH /agent/accounts/:id` | partial; changing `institutionName` → `400 immutable-field`; duplicate live nickname → `409 already-exists` |
| `POST /agent/accounts/:id/close` | `{closedAt?}` sets closed-at time; derived balance must be zero first (`400 nonzero-balance` — move the money out with transactions/transfers, mirroring iOS) |
| `DELETE /agent/accounts/:id` | tombstone write (row kept, hidden from reads); zero derived balance required, same `400 nonzero-balance` |

### Transactions

| Route | Notes |
|---|---|
| `GET /agent/transactions?month=YYYY-MM&accountID=&categoryID=&payeeID=&trash=&limit=&offset=` | sorted by date; `{transactions,total,limit,offset}` (limit ≤1000, default 500). Trashed (`deletedAt` set) rows are excluded unless `trash=include` (all) or `trash=only` |
| `GET /agent/transactions/:id` | also returns trashed rows (with `deletedAt` visible); expunged rows 404 |
| `POST /agent/transactions` | `{date, payee, amountCents, monthKey?, note?, cleared?, categoryID?, payeeID?, accountID?, checkNumber?, splits?}`. Positive `amountCents` = outflow. Money in is negative. `splits`: `[{categoryID?, amountCents, note}]` — iOS split gate: ≤20 children, sign-consistent with the parent, sum **exactly** to `amountCents`, never on opening-balance/transfer rows (`400 invalid-splits`); with splits, the parent `categoryID` is dropped (iOS rule) → `201 {transaction}` |
| `PATCH /agent/transactions/:id` | partial; `null` clears optional fields (`categoryID`, `payeeID`, `accountID`, `checkNumber`, `splits`, …) and `deletedAt: null` **restores** a trashed row. The row's month file never moves: changing `date` does not change its `monthKey` routing (a mismatched body `monthKey` → `400`) |
| `DELETE /agent/transactions/:id` | sealed tombstone → `200 {deleted:true,id}`; later reads 404. Deleting a transfer leg also expunges its partner (iOS cascade) |

### Budgets (per month)

| Route | Notes |
|---|---|
| `GET /agent/budgets/:monthKey` | `{monthKey, plannedIncome, groups:[{id,name,categories:[{id,name,planned,spent,carryover,isHidden,goalDef?,emoji?,colorHex?}]}], deletedGroupIDs, deletedCategoryIDs, structureUpdatedAt}`. `spent` is **derived** from transactions (splits counted per split category; opening-balance and transfer legs excluded, trashed/expunged rows excluded — as on iOS); iOS treats structure-carried `spent` as non-authoritative too. `plannedIncome` is derived from live income-expectation rows when present (scalar otherwise). Unknown month → 404; month known but no structure ever announced (legacy months predating structure sync) → `404 structure-unknown` — set the structure first (see caveat below) |
| `PUT /agent/budgets/:monthKey/income` | `{plannedIncome}` (or `{cents}`) absolute set |
| `PUT /agent/budgets/:monthKey/plan` | `{categoryID, cents}` or `{plans:[{categoryID,cents},…]}`; unknown category → `400 unknown-category` (set structure first) |
| `PUT /agent/budgets/:monthKey/cover` | `{from, to, cents, opId?}` move planned `from`→`to`; iOS clamps to source remaining and target overspend hole, so an un-overspent target is a no-op — check the returned budget afterwards. `opId` (≤128 chars) makes retries idempotent: the envelope id is derived deterministically from the operation, and a retry whose id already exists in the store returns the current budget without re-sealing (use opId for any cover you might retry after a dropped response) |
| `PUT /agent/budgets/:monthKey/structure` | `{groups:[…]}` full month structure (group/category names, order, hidden, planned defaults); server stamps the structure clock |

### Payees & aliases

| Route | Notes |
|---|---|
| `GET /agent/payees` / `GET /agent/payees/:id` | live payees |
| `POST /agent/payees` | `{name, favorite?, defaultCategoryID?}` → `201 {payee}` |
| `PATCH /agent/payees/:id` | rename etc. |
| `POST /agent/payees/:id/merge` | `{intoId}` — full iOS-style merge: transactions repointed to the winner (display name updated), live aliases moved, loser sets `mergedInto` + tombstone. Returns `{payee, reassignedTransactions, reassignedAliases}` |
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
| 409 | `already-exists`, `write-conflict`, `month-closed`, `undecryptable-state` | Create raced an existing live id (re-read and PATCH instead); `write-conflict` = a newer write from iOS/another agent won the row clock between your read and seal (response carries the winning row in `data.current` — merge and retry); `month-closed` = the target month is closed on iOS (reopen it there first); `undecryptable-state` = some envelopes don't decrypt under the presented secret (key-generation mismatch/corruption) — writes fail closed rather than stamping against an invisible base |
| 413 | `payload-too-large`, `household-too-large`, `batch-too-large` | Body >1 MiB; household exceeds the materialization caps (5000 envelopes / 16 MiB ciphertext); or a bulk `plans[]` over 500 entries |
| 429 | `too-many-requests` | Per-IP/device request budget exceeded; slow down and retry with a fresh timestamp |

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
- Revoke a lost agent: any device bound to the same household can revoke
  it — the agent itself (`POST /devices/:id/revoke` signed by the agent),
  or an enrolled iOS device (the operator never needs the agent's private
  key). Revocation is instant and does not affect iOS devices. Note the
  symmetry: there are no roles — a compromised agent device can likewise
  revoke other household devices, so treat device-key compromise as a
  household incident (re-enroll clean devices afterwards).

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
checks) against a fresh local backend and prints each response. (It
prints the derived household hash for local-debugging convenience —
against a real household, treat the hash itself as a read-capability
secret and don't log it.)

## Known limitations

- **iOS structure clock (plan/cover vs structure):** iOS receivers bump
  their structure clock to *apply time* when a plan/cover lands, so a
  structure written right after plan/cover in the same sync pull can be
  rejected by iOS receivers while the agent API (sender-clock replay)
  shows it adopted. Prefer sending `PUT structure` *before* plan/cover
  edits in one client session, or re-send structure after the next pull.
  An iOS-side change (clock plan/cover by envelope time) would close
  this; tracked as follow-up.
- **Cover clamping is receiver-relative on iOS:** iOS applies pull pages
  grouped by entity and re-clamps covers against local spent, so two
  devices can disagree on a cover that lands in the same page as its
  hole-filling transaction. The agent API replays in envelope order
  (sender semantics); always re-read the budget after a cover.
- **Clock-less budget ops** (income/plan/cover) have no payload clock in
  the sync protocol. A bound device re-PUTting a captured envelope
  re-sequences it (a stale plan/income can override newer ones in replay
  order on every client, iOS included; a re-applied cover can move money
  twice). This is inherent to the existing sync envelope semantics and
  unchanged here. Mitigations: covers accept an optional client `opId`
  — the envelope id is derived deterministically from
  `{opId, from, to, cents}`, and a retry that finds that id already in
  the store returns the current budget without re-sealing; use it for
  any cover you might retry after a dropped response. (Two truly
  concurrent first attempts can still race both past the check.)
- **Sub-millisecond row clocks** from iOS are truncated to milliseconds
  in agent responses; two writes <1 ms apart on one row resolve by
  arrival order here instead of exact clock order.
- **Balance gate** for close/delete uses a household-wide replay
  (starting balance minus transactions on the account); iOS derives it
  per month file with income-slice handling — treat `nonzero-balance`
  near income-category splits as advisory and verify in iOS.
- **Materialization bounds:** one request decrypts at most 5000
  envelopes / 16 MiB of ciphertext (preflight-checked); beyond that the
  agent API returns `413 household-too-large` (iOS sync itself is
  unaffected). Repeat reads are incremental (watermark), so steady-state
  cost is per-new-envelope.
- **Derived-spent parity edges:** expunged transactions keep their spent
  contribution (like iOS), but resurrecting an expunged id counts it once
  here, whereas iOS double-counts (expunge never un-bumps, re-append
  bumps again). Fund `carryover` is sticky once a live fund lands for a
  category-month (mirroring iOS flip-on-only), so a stale structure
  arriving later won't clear it in agent views.
