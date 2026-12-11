# Marketing site — dollarden.app `/`

Static marketing site for the apex/root. Deploys independently of the API
worker (`/api/*` stays with the worker).

- Source: `sites/marketing/public/` → build output: `sites/marketing/dist/`
  (gitignored; rebuilt by CI and by local builds)
- Build: `npm run build --prefix sites/marketing` (Node only, no deps:
  runs content checks, then copies `public/` → `dist/` and writes
  `dist/_routes.json`)

## Why `sites/marketing/`

`apps/` holds runnable software (the iOS client). The marketing site is a
deployable web property, not an app, so it lives under `sites/` — the same
split Pages/Workers projects use — keeping deploys and ownership separate.

## Layout

- `public/index.html` — home: hero, feature tour, Beginner mode
  highlight, how-it-works, privacy/open-source, FAQ, and Get
  (join-the-test) sections. Dollar Den
  is in testing now, so there is deliberately **no App Store download
  link** and no `downloadUrl` in the JSON-LD.
- `public/support.html` — support contact, what to include in a bug
  report, quick answers, and a "For app reviewers" section.
- `public/privacy.html` — privacy policy.
- `public/img/*.jpg` — real app screenshots (640px-wide JPEGs), extracted
  with ffmpeg from `apps/ios/Screenshots/dollar-den-walkthrough.mp4`
  (1320×2868) at settled frames: Today ≈2.5s; Budget ≈15.0s (the
  settled scrolled position held 15.0–17.5s — the top-of-screen frame
  shows a "55 changes waiting to sync" banner over a Ready-to-place /
  Fully-funded juxtaposition, and this frame avoids both); Track
  ≈19.5s (settled top-of-list hold, 18.5–20.5s); Debts ≈33.5s. The
  Track/Budget/Debts frames crop the right-edge scrollbar strip, and
  Track additionally crops just above the "Yesterday" section so the
  floating + button doesn't occlude a total. Light-mode captures only
  — there are no dark-mode app shots to show. The two `beginner-*.jpg`
  frames are simulator captures (640px-wide, cropped at row boundaries)
  from the `dd-beginner-seed` seed, tapped through onboarding into the
  empty first-run state — the setup question screen and Beginner Home
  before any income, spending, or goals are added.
- `public/favicon.svg` / `og-image.svg` — the app icon recreated as SVG
  (white "D" with chevron on the sampled brand green `#147d64`).
  `og-image.png` is a committed 1200×630 render of `og-image.svg` (flat
  colors, rendered with Python/Pillow to match the SVG geometry;
  ImageMagick's internal SVG renderer dropped the text on the machine
  where it was made). Regenerate the PNG after any SVG change — the
  build fails if it isn't 1200×630.

## Copy accuracy is enforced by the build

`scripts/build.mjs` fails on: missing sections, OG/JSON-LD problems
(including any `downloadUrl` or non-iOS operating systems), store links,
pricing, Android/macOS/web-app claims, widget/background-sync claims,
QR-code claims, bank-linking claims, images without alt text or that
don't resolve, non-640px screenshots, and `/api` or `/app` directories
in `public/`. Keep the copy within what the iOS app actually does —
when in doubt, soften the claim.

## Deploy (Cloudflare Pages, free tier)

Deploys run from `.github/workflows/deploy-marketing.yml`: PRs touching
`sites/marketing/**` get a build-only `check` job; pushes to `main` (or
manual dispatch) build and deploy with pinned
`wrangler@4.171.0 pages deploy … --project-name=dollar-den
--branch=main`, using the repo secrets `CLOUDFLARE_API_TOKEN` and
`CLOUDFLARE_ACCOUNT_ID`.

One-time setup (manual, not done by CI). The first deploy to `main` is
safe to run before the switch: it publishes only to the `*.pages.dev`
URL until the custom domains below are attached.

1. Create the Pages project:
   `npx -y wrangler@4.171.0 pages project create dollar-den --production-branch=main`
2. Verify the project's production branch is `main`:
   `npx -y wrangler@4.171.0 pages project list` (the `dollar-den`
   project must show production branch `main`, or `--branch=main`
   deploys will not reach the custom domains).
3. **Switch the apex off the old worker:** remove or disable the
   `dollarden-web` Worker's apex + `www` route/custom domain, then
   delete the worker (this site supersedes it — its `site/` source
   was removed from the repo in the same change). That worker
   currently serves `dollarden.app`; this site can only take the
   apex once its route/custom domain is gone. App Store metadata
   (`apps/ios/SUBMISSION.md`) points at trailing-slash
   `/privacy/` + `/support/` URLs: `public/_redirects` 308s them to
   the extensionless canonicals — verify both still resolve after
   the switch.
4. Attach the custom domains `dollarden.app` and `www.dollarden.app`
   to the Pages project, and make sure DNS for both points at Pages.
5. Verify `/api/*` still reaches the API worker afterwards — check
   the body and content type, not just the status code (a Pages
   fallback answers 200 with HTML for unknown paths):
   `curl -i https://dollarden.app/api/health` must return JSON
   (`Content-Type: application/json`) containing `{"status":"ok"}`.
   The API worker's zone route (`dollarden.app/api/*` in
   `api/wrangler.toml`) takes precedence over this Pages project on
   those paths, and this project ships no `/api` files (enforced by
   the build). The shipped `_routes.json` only affects Functions
   invocation, not other services — it is a hint, not the isolation.
6. No environment variables, secrets, or bindings for the site itself.
   No analytics: the site ships zero trackers by choice (see
   `/privacy`).

### Email routing + pre-announce checklist (one-time manual steps)

`support@dollarden.app` is printed on the site, but mail routing is a
separate manual setup the owner still has to do: enable Cloudflare
Email Routing for the `dollarden.app` zone and create a route that
forwards `support@dollarden.app` to the owner's inbox. Until that
route exists, mail to the address will not be delivered — the site
build and deploy do not touch DNS mail settings.

Before announcing the site anywhere:

1. Send a real test email to `support@dollarden.app` from an outside
   inbox and confirm it is delivered to the owner's destination.
2. Re-run the `/api/health` JSON check from step 5 above.
3. Add both custom domains in Pages and confirm `https://dollarden.app/`
   and `https://www.dollarden.app/` serve this site (not the old
   `dollarden-web` worker).

## Validation

- `npm run build --prefix sites/marketing` — content checks + dist build.
- Lighthouse: serve `dist/` locally (`python3 -m http.server`) and run
  desktop + mobile; target ≥90 for performance, accessibility, best
  practices, and SEO on both profiles.
