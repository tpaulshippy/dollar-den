import { readFileSync, existsSync, mkdirSync, cpSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const pub = join(root, "public");
const dist = join(root, "dist");
const failures = [];
const check = (name, cond) => {
  console.log(`${cond ? "PASS" : "FAIL"}  ${name}`);
  if (!cond) failures.push(name);
};

const read = (rel) => readFileSync(join(pub, rel), "utf8");
const index = read("index.html");
const support = read("support.html");
const privacy = read("privacy.html");
const notFound = read("404.html");
// Extensionless canonicals (Cloudflare Pages redirects .html -> extensionless)
const pages = {
  index: { html: index, canonical: "https://dollarden.app/" },
  support: { html: support, canonical: "https://dollarden.app/support" },
  privacy: { html: privacy, canonical: "https://dollarden.app/privacy" },
  "404": { html: notFound, canonical: "https://dollarden.app/404" },
};
const allCopy = [index, support, privacy, notFound].join("\n");

// Required sections on the home page
for (const s of ["tour", "beginner", "how", "free", "get", "faq", "contact"]) {
  check(`section #${s} present`, index.includes(`id="${s}"`));
}
check("hero section present", index.includes('class="hero"') && index.includes('id="hero-title"'));
// Feature tour coverage
for (const w of ["safe to spend", "Plan the month, envelope by envelope", "Pay off debt", "Track it by hand", "Import on your phone", "Goals, insights"]) {
  check(`tour card "${w}"`, index.includes(w));
}
for (const w of ["zero-based", "held for next month", "auto-assign", "avalanche", "snowball", "Face ID", "Sync now", "invite code", "24 hours", "never expires", "CAMT.053", "CSV", "Beginner mode", "Add income", "Log spending"]) {
  check(`feature "${w}"`, allCopy.toLowerCase().includes(w.toLowerCase()));
}

// Copy accuracy: still in testing, no store link presented as available
check("in testing now stated", /in testing now/i.test(index));
check("coming soon to the App Store stated", index.includes("coming soon to the App Store"));
check("MIT mentioned", index.includes("MIT"));
check("GitHub link", index.includes("https://github.com/tpaulshippy/dollar-den"));
check("support email linked (mailto)", allCopy.includes("mailto:support@dollarden.app"));
check("privacy page linked (extensionless)", index.includes('href="/privacy"') && support.includes('href="/privacy"'));
check("support page linked (extensionless)", index.includes('href="/support"') && privacy.includes('href="/support"'));
check("no .html internal hrefs", !/href="[^"]+\.html"/.test(allCopy));
check("no App Store / store download links", !/apps\.apple\.com|play\.google\.com|downloadUrl/i.test(allCopy));
check("no TestFlight mention as an available download", !/testflight/i.test(allCopy));
check("no invented pricing", !/\$\d|\/mo\b|per month/i.test(allCopy));
check("no Android/macOS/web-app claims", !/\bandroid\b|\bmacos\b|web app/i.test(allCopy));
check("no QR claims", !/\bqr\b/i.test(allCopy));
check("no widget claims", !/widget/i.test(allCopy));
// Bank-linking claims: negate-aware — strip the honest "no bank linking /
// no bank connection" phrasing first, then forbid any positive claim shape
// ("connect your bank", "bank login", "link my bank", Plaid, ...).
const copyNoBankNegation = allCopy.replace(/\bno bank (linking|connection|login)\b/gi, "");
check("no positive bank-linking claims", !/bank (connection|link|login)\b|connect(ing)?\s+(to\s+|your\s+|my\s+)?bank\b|link(ing)?\s+(your|my)\s+bank\b|plaid/i.test(copyNoBankNegation));
check("no bank linking stated as a feature of privacy", /no bank linking/i.test(allCopy));
// Sync claims: manual "Sync now" only — forbid background/automatic phrasing
check("no background/auto sync claims", !/background sync|auto-?sync|automatic sync|automatically sync|syncs?\s+automatically|in the background|without\s+(you\s+)?having\s+to/i.test(allCopy));
// Tagline must not echo EveryDollar/YNAB ("give every dollar a job")
check("no every-dollar-a-job tagline", !/every dollar a job/i.test(allCopy));
check("no iPad-optimized claim", !/ipad-optimized|optimised for ipad|optimized for ipad/i.test(allCopy));
check("no 'encrypted at rest on device' overclaim", !/encrypted at rest/i.test(allCopy));
check("no read-capability-only invite claim", !/carries the household&rsquo;s read capability|invite code[^<]*read capability/i.test(allCopy));

// JSON-LD: SoftwareApplication, iOS/iPadOS only, no downloadUrl
{
  const m = index.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/);
  let ok = false;
  try {
    const ld = JSON.parse(m[1]);
    ok = ld["@type"] === "SoftwareApplication"
      && Array.isArray(ld.operatingSystem)
      && ld.operatingSystem.join(",") === "iOS,iPadOS"
      && !("downloadUrl" in ld);
  } catch { ok = false; }
  check("JSON-LD SoftwareApplication (iOS/iPadOS only, no downloadUrl)", ok);
}

// OG / Twitter tags on every page; og:url must equal the page canonical and
// og:image:width/height VALUES must be 1200/630 matching the PNG IHDR.
function metaContent(html, attr, value) {
  const re = new RegExp(`<meta[^>]*${attr}="${value}"[^>]*content="([^"]*)"`);
  const m = html.match(re);
  return m ? m[1] : null;
}
const pngBuf = existsSync(join(pub, "og-image.png")) ? readFileSync(join(pub, "og-image.png")) : Buffer.alloc(0);
const pngIsPng = pngBuf.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));
const pngW = pngIsPng ? pngBuf.readUInt32BE(16) : 0;
const pngH = pngIsPng ? pngBuf.readUInt32BE(20) : 0;
check("og-image.png is a PNG at 1200x630 per IHDR", pngW === 1200 && pngH === 630);
for (const [name, { html, canonical }] of Object.entries(pages)) {
  check(`${name}: OG tags`, html.includes("og:image") && html.includes("og-image.png")
    && html.includes("og:image:width") && html.includes("og:image:height")
    && html.includes('name="twitter:card"'));
  check(`${name}: og:url equals canonical`, metaContent(html, "property", "og:url") === canonical);
  check(`${name}: canonical link equals og:url`, html.includes(`<link rel="canonical" href="${canonical}">`));
  check(`${name}: og:image width/height values match PNG IHDR`,
    metaContent(html, "property", "og:image:width") === String(pngW)
    && metaContent(html, "property", "og:image:height") === String(pngH));
  check(`${name}: meta description`, /<meta name="description" content="[^"]+"/.test(html));
  check(`${name}: skip link`, html.includes('class="skip-link"'));
  check(`${name}: main has tabindex=-1`, html.includes('<main id="main" tabindex="-1">'));
  check(`${name}: nav toggle aria`, html.includes('aria-expanded="false"') && html.includes('aria-controls="nav-links"'));
  check(`${name}: noscript nav fallback`, html.includes("<noscript><style>") && html.includes(".nav-links{display:flex"));
}
{
  const m = index.match(/<meta name="description" content="([^"]+)"/);
  check("index meta description under 160 chars", !!m && m[1].length < 160);
}
// nav.js: Escape-to-close + outside-tap close, aria-expanded kept correct
{
  const navjs = read("nav.js");
  check("nav.js Escape-to-close", navjs.includes("Escape"));
  check("nav.js outside-tap close", navjs.includes("closest('.site-header')"));
  check("nav.js keeps aria-expanded", navjs.includes("aria-expanded"));
}

// Support page coverage
check("support: For app reviewers section", support.includes("For app reviewers"));
check("support: no login required", /no account/i.test(support) && /opens straight to your budget/i.test(support));
check("support: backend health URL", support.includes("https://dollarden.app/api/health"));
check("support: offline + import + export/delete + device lock",
  /offline/i.test(support) && /import/i.test(support) && /tombstone/.test(support) && /device lock/i.test(support));
check("support: one-time 24h server code mentioned", /one-time server code/.test(support) && /24 hours/.test(support));

// Privacy page coverage
check("privacy: last updated December 11, 2026", privacy.includes("Last updated December 11, 2026"));
for (const w of ["Keychain", "ciphertext", "household hash", "tombstone", "CSV", "in memory", "never uploaded for parsing", "MIT", "CAMT.053", "plaintext JSON header"]) {
  check(`privacy mentions "${w}"`, privacy.toLowerCase().includes(w.toLowerCase()));
}
check("privacy: household secret sent per agent request", /secret to the server with each agent request|household secret is sent/.test(privacy));
check("privacy: no cookies/analytics stated", /no analytics, no cookies, no trackers/i.test(privacy));

// Styles: dark mode, focus, reduced motion, color-scheme
const css = read("styles.css");
check("dark mode block present", css.includes("@media (prefers-color-scheme: dark)"));
check("color-scheme light in :root", /:root\s*\{[^}]*color-scheme:\s*light/.test(css));
check("color-scheme dark in dark block", /color-scheme:\s*dark/.test(css.slice(css.indexOf("@media (prefers-color-scheme: dark)"))));
check("eyebrow color in light mode", /\.eyebrow\s*\{[^}]*color:\s*#0b5c47/.test(css));
const darkBlock = css.slice(css.indexOf("@media (prefers-color-scheme: dark)"));
check("eyebrow color in dark mode", /\.eyebrow\s*\{[^}]*color:\s*#[0-9a-f]{6}/i.test(darkBlock));
check("prefers-reduced-motion respected", css.includes("@media (prefers-reduced-motion: reduce)"));
check("focus-visible styles", css.includes(":focus-visible"));

// Alt text (non-empty) + local image resolution on every page. Any local
// src (absolute /img/... or relative img/... or ./img/...) must resolve
// under public/ — unresolved or remote-looking locals fail the build.
function localPath(src) {
  if (/^(https?:)?\/\//i.test(src) || /^(data|mailto|tel):/i.test(src)) return null;
  const clean = src.split(/[?#]/)[0].replace(/^\.\//, "").replace(/^\//, "");
  return clean ? join(pub, clean) : null;
}
for (const [name, { html }] of Object.entries(pages)) {
  const imgs = [...html.matchAll(/<img\b[^>]*>/g)].map((m) => m[0]);
  const altOk = imgs.every((tag) => {
    const a = tag.match(/\salt="([^"]*)"/);
    return !!a && a[1].trim().length > 0;
  });
  check(`${name}: non-empty alt text on all images`, altOk);
  for (const m of html.matchAll(/<img\b[^>]*\ssrc="([^"]+)"/g)) {
    const p = localPath(m[1]);
    if (p) check(`${name} img resolves: ${m[1]}`, existsSync(p));
  }
  for (const m of html.matchAll(/<source\b[^>]*\ssrcset="([^"]+)"/g)) {
    for (const candidate of m[1].split(",").map((s) => s.trim().split(/\s+/)[0]).filter(Boolean)) {
      const p = localPath(candidate);
      if (p) check(`${name} source resolves: ${candidate}`, existsSync(p));
    }
  }
}
check("no heavy client JS (only nav.js)", [...index.matchAll(/<script[^>]*\ssrc="([^"]+)"/g)].every((m) => m[1] === "/nav.js") && !/cdn\.[a-z]+|unpkg|jsdelivr/i.test(index));

// App screenshots: 640px-wide JPEGs (width parsed from the JPEG SOF marker)
function jpegWidth(buf) {
  if (buf[0] !== 0xff || buf[1] !== 0xd8) return 0;
  let i = 2;
  while (i < buf.length - 1) {
    if (buf[i] !== 0xff) { i++; continue; }
    const marker = buf[i + 1];
    if (marker === 0xd8 || marker === 0xd9 || (marker >= 0xd0 && marker <= 0xd7) || marker === 0x01) { i += 2; continue; }
    const len = buf.readUInt16BE(i + 2);
    if ([0xc0, 0xc1, 0xc2].includes(marker)) return buf.readUInt16BE(i + 7);
    i += 2 + len;
  }
  return 0;
}
for (const s of ["today", "budget", "track", "debts", "import", "insights", "beginner-setup", "beginner-home"]) {
  const rel = `img/${s}.jpg`;
  const exists = existsSync(join(pub, rel));
  check(`screenshot ${rel} exists`, exists);
  if (exists) check(`screenshot ${rel} is 640px wide`, jpegWidth(readFileSync(join(pub, rel))) === 640);
}

// Path-collision: no /api or /app files of our own (real isolation is the
// worker's dollarden.app/api/* route plus this absence)
check("no api dir in public", !existsSync(join(pub, "api")));
check("no app dir in public", !existsSync(join(pub, "app")));

// Required assets
for (const f of ["index.html", "privacy.html", "support.html", "404.html", "styles.css", "nav.js", "favicon.svg",
  "og-image.svg", "og-image.png", "robots.txt", "sitemap.xml", "_headers", "_redirects",
  "img/today.jpg", "img/budget.jpg", "img/track.jpg", "img/debts.jpg", "img/import.jpg", "img/insights.jpg",
  "img/beginner-setup.jpg", "img/beginner-home.jpg"]) {
  check(`asset ${f} exists`, existsSync(join(pub, f)));
}
check("404 page links home/support/privacy", notFound.includes('href="/"') && notFound.includes('href="/support"') && notFound.includes('href="/privacy"'));
// ASC metadata uses trailing-slash URLs (apps/ios/SUBMISSION.md): keep explicit 308s
check("_redirects keeps ASC trailing-slash URLs working", read("_redirects").includes("/privacy/ /privacy 308") && read("_redirects").includes("/support/ /support 308"));
check("sitemap lists extensionless dollarden.app URLs",
  read("sitemap.xml").includes("https://dollarden.app/privacy") && read("sitemap.xml").includes("https://dollarden.app/support") && !read("sitemap.xml").includes(".html"));
check("robots points at sitemap", read("robots.txt").includes("https://dollarden.app/sitemap.xml"));
// _headers must not advertise discovery files we don't ship; CSP must be present
check("_headers sane + CSP + no fake api-catalog", read("_headers").includes("X-Content-Type-Options") && read("_headers").includes("Content-Security-Policy:") && read("_headers").includes("default-src 'self'") && read("_headers").includes("script-src 'self'") && !read("_headers").includes("api-catalog"));

// ALL checks run BEFORE any dist rebuild: a failing build leaves dist/ untouched.
if (failures.length) {
  console.error(`\n${failures.length} check(s) failed — dist/ NOT rebuilt`);
  process.exit(1);
}

// Build: clear dist/ first (no stale files), then copy public/ -> dist/
rmSync(dist, { recursive: true, force: true });
mkdirSync(dist, { recursive: true });
cpSync(pub, dist, { recursive: true });
// NOTE: Pages _routes.json only controls Functions invocation — it cannot
// reserve /api/* served by the worker. Kept as a harmless hint; real
// isolation is the worker route (api/wrangler.toml) + no /api files above.
writeFileSync(join(dist, "_routes.json"), JSON.stringify({
  version: 1,
  include: ["/*"],
  exclude: ["/api/*"],
}, null, 2) + "\n");
console.log("dist/ rebuilt from public/ (stale files cleared)");

console.log("\nAll marketing checks green.");
