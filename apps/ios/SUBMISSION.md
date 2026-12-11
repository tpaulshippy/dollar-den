# DollarDen — App Store submission runbook

State as of 2026-12-11. Most App Store Connect (ASC) fields below were filled
via the ASC API with the team key in `~/shared_config`
(`APPSTORE_CONNECT_*`). What's left is a short manual pass in the ASC web UI
(items marked **UI**) plus the final submit decision.

## Identity

| Field | Value |
|---|---|
| App name (ASC) | DollarDen Budget |
| ASC app id | `6843835541` |
| Bundle ID | `app.dollarden` (registered, team `KRF39C6NC9` — verified) |
| SKU | `app-dollarden-001` |
| Version | `1.0` (marketing `1.0.0` in `project.yml`, build stamped by Xcode Cloud) |
| Site | https://dollarden.app/ · Privacy https://dollarden.app/privacy/ · Support https://dollarden.app/support/ (source in `sites/marketing/`, deployed as Cloudflare Pages project `dollar-den` — supersedes the earlier `dollarden-web` worker site in the old `site/`, removed; trailing-slash URLs 308 to the extensionless canonicals; `/api/*` still routes to the sync worker) |

## Filled via API (2026-12-11)

- **Category:** Finance (primary). Subcategories unset.
- **Age rating:** questionnaire answered all-none → **4+** (Brazil: L).
  `userGeneratedContent`/`messagingAndChat` = false: household text is
  invite-only between the user's own devices, with no public surface.
- **Content rights:** `DOES_NOT_USE_THIRD_PARTY_CONTENT`.
- **IDFA:** `usesIdfa = false` (no tracking anywhere in the app).
- **Copyright:** © 2026 Paul Shippy.
- **en-US localization:** subtitle "Private household budgeting"; description,
  keywords, promotional text (164 chars), marketing/support/privacy URLs set.
- **Pricing:** price schedule created — USA base territory, $0 price point,
  equalized everywhere.
- **Availability:** all 175 territories available, `availableInNewTerritories`.
- **Screenshots:** 6× iPhone (`APP_IPHONE_67` set, 1320×2868 frames from
  `Screenshots/dollar-den-walkthrough.mp4`: Today, Budget, Track, Accounts,
  Debts, Insights) + 2× iPad (`APP_IPAD_PRO_3GEN_129`, 2064×2752 simulator
  captures with the `dd-screenshot-seed` harness: Debts, Insights).
- **App preview:** 1× iPhone preview, COMPLETE (886×1920, 30 fps, 29 s,
  H.264 High@L4.0 ~11 Mbps + silent stereo AAC — Apple-spec encode of the
  first 29 s of the walkthrough video).
- **Build:** latest VALID build attached to version 1.0 (re-attach the newest
  VALID build after any push touching `apps/ios/` — builds expire after 90 days).
- **Review detail:** created via API — Paul Shippy, pshippy@gmail.com,
  +1 480-734-7803, `demoAccountRequired=false`, notes covering no-account
  onboarding, optional sync, and on-device imports (text below).

## Remaining manual steps (**UI** = App Store Connect web only)

1. **App Privacy labels** (no public API). Answer:
   - Data collected: **yes** — purposes: App Functionality only; not tracking.
     - *Financial Info → Other Financial Info* — linked to identity.
       (Budgets/transactions synced, ciphertext, only when the user syncs.)
     - *Identifiers → User ID* — linked. (Household identifier + device pairing.)
     - *Identifiers → Device ID* — linked. (Per-install device UUID sent to
       authenticate sync.)
   - Everything else: not collected. In particular: no location, contacts,
     email/name (beginner name never leaves the device), photos/documents
     (imports are parsed on-device; only derived transactions sync, covered
     by Financial Info), diagnostics, or browsing history. No analytics SDKs.
   - This mirrors `Config/PrivacyInfo.xcprivacy` — keep them in step.
2. **Agreements / banking (UI):** confirm the Paid Apps agreement state under
   Agreements. A $0 price schedule was created successfully, but if the
   agreement is unsigned, sales stay blocked in some territories until it's
   accepted in the UI. (Free app — no banking payout expected.)
3. **Submit:** create a review submission (UI or
   `POST /v1/reviewSubmissions` + attach `appStoreVersion`) only when 1–2 are
   done and the attached build matches the code you intend to ship.

### Review notes text (paste into App Review details)

> DollarDen Budget has no account, sign-in, or demo credentials: a local
> household identity is created on first launch and the app opens straight
> into setup. To review: tap through the 3-step beginner onboarding using
> "Skip for now" on each step (name, wallet, goal), then "Open my home". A
> sample budget can be loaded from the Today welcome card, or add your own
> transactions. Everything works fully offline.
>
> Sync is optional and only starts when the reviewer taps "Sync now" in
> Settings; no network calls happen at launch. Settings > Devices can enroll
> additional devices with an invite code generated on this device; this is
> also where a device can be removed (revoked) and where the household
> fingerprint is shown.
>
> Privacy notes: statement/photo imports are parsed on-device (Photos/document
> pickers). Face ID is an opt-in lock in Settings. The optional agent REST API
> is not reachable from the app UI. There are no purchases, ads, or tracking.
> Data deletion: deleting the app erases on-device data; synced (encrypted)
> server data can be deleted on request to the support email, as described in
> the privacy policy.

## Known flags / decisions

- **Free pricing** was assumed (no purchases/paywall in code) and set via API.
  Reversible any time before release; change in ASC Pricing if wrong.
- **Export compliance:** builds declare `ITSAppUsesNonExemptEncryption=false`
  (see `Config/Info-App.plist`). The app does use ChaChaPoly/Ed25519 from
  CryptoKit for end-to-end sync — confirm this declaration is the intended
  position before submitting; if Apple asks for encryption documentation,
  the annual self-classification is filed in ASC (not via API).
- **Account deletion (Guideline 5.1.1(v)):** the app creates no email/password
  account, so there is no account to delete; the review notes above explain
  device revocation + deletion-on-request. If a reviewer disagrees, the fix
  is a "delete synced household data" flow (server side exists only as the
  uncalled `e2eTombstoneAll` helper in `SyncClient.swift`).
- **Debts screen** requests notification authorization on first view
  (`DebtView.swift` `scheduleIfNeeded`) — reviewer-visible system prompt, no
  action needed for submission.
