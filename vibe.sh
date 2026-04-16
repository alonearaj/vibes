#!/bin/bash
#
# setup_tdx_av.sh
# Creates TDX_AV/ with two SFDX projects (Todo: standard, Pronto: reactexternalapp),
# authorizes the issued sandbox via `sf org login web` driven FULLY HEADLESSLY
# by Playwright (chromium-headless-shell, ~80 MB, cached across runs), sets
# the org as default for both projects, and runs `npm install` in each.
#
# Why Playwright: SOAP login was disabled by default on sandboxes in 2024 and
# OAuth Device Flow was blocked platform-wide on Aug 28, 2025, so automating
# the web flow is the only zero-org-setup path left. Playwright is installed
# once into $TDX_PW_CACHE and reused forever on subsequent runs.
#
# Secrets policy: no passwords in source. The script prompts for the sandbox
# password at runtime (or reads TDX_PASSWORD env var for kiosk/unattended
# runs). Password is never written to disk and is `unset` from shell memory
# via the EXIT trap (see scrub_secrets).
#
# Supports offline npm install via pre-warmed cache — see prep_npm_cache.sh.
# Set TDX_NPM_CACHE to override the default cache path (/opt/tdx/npm-cache).
#
# Surfaces OS permission errors immediately with actionable hints.
#
# Requires: sf CLI, node/npm.

set -eo pipefail

ROOT_DIR="TDX_AV"
TARGET_PARENT="${TDX_AV_DIR:-$HOME/Desktop}"   # override with TDX_AV_DIR=/some/path
TARGET_DIR="$TARGET_PARENT/$ROOT_DIR"
STANDARD_PROJ="Todo"
B2C_PROJ="Pronto"
UI_BUNDLE="force-app/main/default/uiBundles/Pronto"
ORG_ALIAS="TDX26"

# Heroku sandbox broker. Override SANDBOX_API at runtime if needed.
SANDBOX_API="${SANDBOX_API:-https://tdx-av-zone-broker-663ef89ce24a.herokuapp.com}"
LOGIN_URL="https://test.salesforce.com"
CLIENT_UA="tdx-setup/1.0"

# Sandbox password. Intentionally NOT hardcoded — the script either
# (a) reads it from the TDX_PASSWORD env var (unattended kiosk mode), or
# (b) prompts the attendee for it right after the PIN (default).
# This keeps the distributed gist free of shared secrets.
TDX_PASSWORD="${TDX_PASSWORD:-}"

# Playwright cache. First run downloads ~80 MB of chromium-headless-shell +
# the playwright npm package into this dir; every subsequent run is instant.
TDX_PW_CACHE="${TDX_PW_CACHE:-$HOME/.cache/tdx-playwright}"
# Pin the Playwright version so chromium-headless-shell stays compatible
# with whatever we shipped to event laptops.
TDX_PW_VERSION="${TDX_PW_VERSION:-1.49.0}"

# Offline npm cache. Pre-provision with prep_npm_cache.sh for zero-network installs.
TDX_NPM_CACHE="${TDX_NPM_CACHE:-/opt/tdx/npm-cache}"
NPM_CACHE_ARGS=()
if [ -d "$TDX_NPM_CACHE/_cacache" ]; then
  NPM_CACHE_ARGS=(--cache "$TDX_NPM_CACHE" --prefer-offline)
fi

step() { printf "\n\033[1;34m==> %s\033[0m\n" "$1"; }
err()  { printf "\n\033[1;31m!! %s\033[0m\n" "$1" 1>&2; }

sudo_hint() {
  {
    err "Permission denied while: $1"
    echo "   The OS rejected the operation. To proceed, re-run with sudo:"
    echo "       sudo $0"
    echo "   Or fix ownership of the parent directory first:"
    echo "       sudo chown -R \"\$(whoami)\" \"$(pwd)\""
  } 1>&2
}

node_perm_hint() {
  {
    err "npm hit a permission error (EACCES)."
    echo "   npm can't write to its cache, prefix, or this project folder."
    echo "   Run ONE of the following, then re-run this script:"
    echo
    echo "   1) Fix ownership of the npm cache (recommended):"
    echo "        sudo chown -R \"\$(whoami)\" \"\$HOME/.npm\""
    echo
    echo "   2) Fix ownership of this project directory:"
    echo "        sudo chown -R \"\$(whoami)\" \"$(pwd)\""
    echo
    echo "   3) Switch to a user-space Node via nvm (no sudo needed afterwards):"
    echo "        brew install nvm"
    echo "        mkdir -p \"\$HOME/.nvm\""
    echo "        export NVM_DIR=\"\$HOME/.nvm\""
    echo "        . \"\$(brew --prefix nvm)/nvm.sh\""
    echo "        nvm install --lts && nvm use --lts"
  } 1>&2
}

# run_check <label> <cmd> [args...]
# Captures output silently; on failure, prints the log and classifies the error.
run_check() {
  local label="$1"; shift
  local logfile
  logfile=$(mktemp)
  if ! "$@" > "$logfile" 2>&1; then
    echo ""
    echo "   $label failed. Output:"
    echo "   ─────────────────────────"
    sed 's/^/   /' "$logfile"
    echo "   ─────────────────────────"
    if grep -qiE "permission denied|eacces|operation not permitted" "$logfile"; then
      case "$1" in
        npm|npx|node) node_perm_hint ;;
        *)            sudo_hint "$label" ;;
      esac
    fi
    rm -f "$logfile"
    exit 1
  fi
  rm -f "$logfile"
}

# inject_lockfile <project_dir> <lockfile_key>
# If a cached package-lock.json exists for this project type, copy it in
# so npm install resolves against pinned versions from the cache.
inject_lockfile() {
  local proj_dir="$1" key="$2"
  local cached="$TDX_NPM_CACHE/lockfiles/$key/package-lock.json"
  if [ -f "$cached" ] && [ ! -f "$proj_dir/package-lock.json" ]; then
    cp "$cached" "$proj_dir/package-lock.json"
  fi
}

# ---- Sandbox broker helpers ------------------------------------------------
# All JSON parsing uses Node (already required by this script — see README).
# No python anywhere.

require_node() {
  command -v node >/dev/null 2>&1 || { err "node is required on PATH"; exit 1; }
}

# json_get <key>  — read JSON on stdin, print value at top-level key.
json_get() {
  node -e '
    let s = "";
    process.stdin.on("data", d => s += d).on("end", () => {
      try {
        const v = JSON.parse(s)[process.argv[1]];
        if (v == null) process.exit(2);
        process.stdout.write(String(v));
      } catch (e) { process.exit(1); }
    });
  ' "$1"
}

# json_get_path <dot.path>  — read JSON on stdin, print nested value.
json_get_path() {
  node -e '
    let s = "";
    process.stdin.on("data", d => s += d).on("end", () => {
      try {
        let v = JSON.parse(s);
        for (const k of process.argv[1].split(".")) v = v == null ? v : v[k];
        if (v == null) process.exit(2);
        process.stdout.write(String(v));
      } catch (e) { process.exit(1); }
    });
  ' "$1"
}

# claim_sandbox <pin>  — POST /claim, populates CLAIMED_USER.
# The broker NEVER returns a password — the attendee types their own
# sandbox password in the Salesforce browser login screen.
claim_sandbox() {
  local pin="$1" resp http
  resp=$(mktemp)
  chmod 600 "$resp" 2>/dev/null || true
  http=$(curl -sS --max-time 10 -A "$CLIENT_UA" \
              -o "$resp" -w '%{http_code}' \
              -X POST "$SANDBOX_API/claim" \
              -H "Content-Type: application/json" \
              -H "X-Pin: $pin" \
              --data '{}') \
    || { err "Network error contacting sandbox service. Check Wi-Fi and try again."; rm -f "$resp"; exit 1; }
  if [ "$http" != "200" ]; then
    # Never echo the body — it could be misleading or attacker-controlled.
    case "$http" in
      401) err "Wrong PIN. Double-check the PIN you were given for the event." ;;
      409) err "Sandbox pool is empty. Please see a TDX staffer." ;;
      429) err "This laptop is temporarily rate-limited. Wait a minute and retry." ;;
      503) err "Sandbox service is in safe mode. Please see a TDX staffer." ;;
      *)   err "Sandbox claim failed (HTTP $http). Please see a TDX staffer." ;;
    esac
    rm -f "$resp"; exit 1
  fi
  CLAIMED_USER=$(json_get username < "$resp") \
    || { err "Bad response from sandbox service."; rm -f "$resp"; exit 1; }
  rm -f "$resp"
}

# release_sandbox  — POST /release on EXIT if we never confirmed.
release_sandbox() {
  [ -n "${CLAIMED_USER:-}" ] && [ -z "${CLAIMED_CONFIRMED:-}" ] || return 0
  [ -n "${STAFF_PIN:-}" ] || return 0
  curl -sS --max-time 10 -A "$CLIENT_UA" \
       -X POST "$SANDBOX_API/release" \
       -H "Content-Type: application/json" \
       -H "X-Pin: $STAFF_PIN" \
       --data "{\"username\":\"$CLAIMED_USER\"}" >/dev/null 2>&1 || true
}

# confirm_sandbox  — POST /confirm after successful OAuth + username verify.
confirm_sandbox() {
  curl -sS --max-time 10 -A "$CLIENT_UA" \
       -X POST "$SANDBOX_API/confirm" \
       -H "Content-Type: application/json" \
       -H "X-Pin: $STAFF_PIN" \
       --data "{\"username\":\"$CLAIMED_USER\"}" >/dev/null 2>&1 \
    && CLAIMED_CONFIRMED=1
}

# scrub_secrets  — wipe PIN + password from this shell's memory on EXIT.
scrub_secrets() {
  unset STAFF_PIN TDX_PASSWORD
}

# cleanup_login_tmp  — remove the shim dir on EXIT. The embedded JS lives
# inside $TDX_PW_CACHE (alongside node_modules) so it's reusable; don't delete.
# Also reap a still-running background Playwright install if the script is
# aborting (e.g. user Ctrl-C'd during project scaffolding).
cleanup_login_tmp() {
  [ -n "${SHIM_DIR:-}" ] && [ -d "$SHIM_DIR" ] && rm -rf "$SHIM_DIR"
  if [ -n "${PW_BG_PID:-}" ] && kill -0 "$PW_BG_PID" 2>/dev/null; then
    kill "$PW_BG_PID" 2>/dev/null || true
  fi
  [ -n "${PW_BG_LOG:-}" ] && [ -f "$PW_BG_LOG" ] && rm -f "$PW_BG_LOG"
}

# detect_pw_platform  — print the Playwright download platform slug for
# the current machine, e.g. "mac-arm64", "linux", "linux-arm64".
# Returns 1 on unknown combos; caller should fall back to `playwright install`.
detect_pw_platform() {
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64)   echo "mac-arm64" ;;
    Darwin-x86_64)  echo "mac" ;;
    Linux-x86_64)   echo "linux" ;;
    Linux-aarch64)  echo "linux-arm64" ;;
    *) return 1 ;;
  esac
}

# fast_download_chromium_shell  — parallel chunked download of the
# chromium-headless-shell zip straight into $TDX_PW_CACHE/browsers.
# Uses aria2c (-x 16 -s 16, ~3-5× faster than single-stream) when
# available; falls back to curl -fSL. Returns 1 if we can't resolve
# the revision or platform, so the caller can try `playwright install`.
fast_download_chromium_shell() {
  local browsers_json="$TDX_PW_CACHE/node_modules/playwright-core/browsers.json"
  [ -f "$browsers_json" ] || return 1

  command -v unzip >/dev/null 2>&1 || return 1

  local revision platform url dir tmpzip
  revision=$(node -e '
    const b = require(process.argv[1]);
    const x = (b.browsers || []).find(x => x.name === "chromium-headless-shell");
    if (!x) process.exit(1);
    process.stdout.write(String(x.revision));
  ' "$browsers_json" 2>/dev/null) || return 1
  [ -n "$revision" ] || return 1

  platform=$(detect_pw_platform) || return 1

  url="https://playwright.azureedge.net/builds/chromium/$revision/chromium-headless-shell-$platform.zip"
  dir="$TDX_PW_CACHE/browsers/chromium_headless_shell-$revision"

  [ -f "$dir/INSTALLATION_COMPLETE" ] && return 0

  mkdir -p "$TDX_PW_CACHE/browsers"
  tmpzip="$(mktemp -t tdx-chs-XXXXXX).zip"

  if command -v aria2c >/dev/null 2>&1; then
    # 16 parallel range requests. --allow-overwrite in case a prior run
    # left a partial file; --console-log-level=warn keeps output tidy.
    aria2c -x 16 -s 16 --max-tries=3 --retry-wait=2 \
           --allow-overwrite=true --console-log-level=warn \
           --summary-interval=0 \
           -d "$(dirname "$tmpzip")" -o "$(basename "$tmpzip")" \
           "$url" >/dev/null 2>&1 || { rm -f "$tmpzip"; return 1; }
  else
    curl -fSL --retry 3 --retry-delay 2 -o "$tmpzip" "$url" \
      >/dev/null 2>&1 || { rm -f "$tmpzip"; return 1; }
  fi

  mkdir -p "$dir"
  unzip -q -o "$tmpzip" -d "$dir" || { rm -f "$tmpzip"; return 1; }
  rm -f "$tmpzip"
  touch "$dir/INSTALLATION_COMPLETE"
}

# install_playwright_pkg  — install the playwright npm package into
# $TDX_PW_CACHE. Separate from the browser download so the two steps
# can be parallelized with other script work.
install_playwright_pkg() {
  local pw_bin="$TDX_PW_CACHE/node_modules/.bin/playwright"
  [ -x "$pw_bin" ] && return 0
  mkdir -p "$TDX_PW_CACHE"
  if [ ! -f "$TDX_PW_CACHE/package.json" ]; then
    printf '{"name":"tdx-playwright-cache","private":true}\n' \
      > "$TDX_PW_CACHE/package.json"
  fi
  run_check "npm install playwright@$TDX_PW_VERSION" \
    npm install --prefix "$TDX_PW_CACHE" --no-save --silent \
      --loglevel=error "playwright@$TDX_PW_VERSION"
}

# install_playwright_browser  — download chromium-headless-shell into
# $TDX_PW_CACHE/browsers. Tries the chunked aria2c path first, falls
# back to `playwright install chromium-headless-shell` (single stream).
install_playwright_browser() {
  local pw_bin="$TDX_PW_CACHE/node_modules/.bin/playwright"
  if ls "$TDX_PW_CACHE/browsers"/chromium_headless_shell-* >/dev/null 2>&1; then
    return 0
  fi
  if fast_download_chromium_shell; then
    return 0
  fi
  PLAYWRIGHT_BROWSERS_PATH="$TDX_PW_CACHE/browsers" \
    run_check "playwright install chromium-headless-shell" \
      "$pw_bin" install chromium-headless-shell
}

# ensure_playwright  — install playwright + chromium-headless-shell.
# Used when we need Playwright ready NOW (serial). For the common case
# we kick this off in the background right after sandbox claim and
# wait on it just before login; see ensure_playwright_bg + wait_for_playwright.
ensure_playwright() {
  local pw_bin="$TDX_PW_CACHE/node_modules/.bin/playwright"
  if [ -x "$pw_bin" ] && ls "$TDX_PW_CACHE/browsers"/chromium_headless_shell-* >/dev/null 2>&1; then
    return 0
  fi
  step "First-run: installing Playwright headless shell (~80 MB, one time)"
  if command -v aria2c >/dev/null 2>&1; then
    echo "   Using aria2c (16 parallel connections) — this should be quick."
  else
    echo "   Tip: install aria2 (brew install aria2 / apt install aria2) for 3-5x faster downloads."
  fi
  install_playwright_pkg
  install_playwright_browser
}

# ensure_playwright_bg  — kick off the install in the background so it
# overlaps with sf template generate project and other slow steps.
# Populates PW_BG_PID and PW_BG_LOG. A no-op (zero cost) when cache is warm.
ensure_playwright_bg() {
  local pw_bin="$TDX_PW_CACHE/node_modules/.bin/playwright"
  if [ -x "$pw_bin" ] && ls "$TDX_PW_CACHE/browsers"/chromium_headless_shell-* >/dev/null 2>&1; then
    PW_BG_PID=""
    return 0
  fi
  step "Starting Playwright install in the background (parallel with project scaffolding)"
  if command -v aria2c >/dev/null 2>&1; then
    echo "   aria2c detected — using 16 parallel connections."
  else
    echo "   Tip: install aria2 (brew install aria2 / apt install aria2) for 3-5x faster downloads."
  fi
  PW_BG_LOG=$(mktemp -t tdx-pw-bg-XXXXXX)
  (
    install_playwright_pkg && install_playwright_browser
  ) > "$PW_BG_LOG" 2>&1 &
  PW_BG_PID=$!
}

# wait_for_playwright  — block until the background install finishes.
# Surfaces its log and aborts the script on failure.
wait_for_playwright() {
  [ -n "${PW_BG_PID:-}" ] || return 0
  if ! wait "$PW_BG_PID"; then
    err "Playwright install failed. Output:"
    sed 's/^/   /' "$PW_BG_LOG" 1>&2
    rm -f "$PW_BG_LOG"
    exit 1
  fi
  rm -f "$PW_BG_LOG"
  PW_BG_PID=""
}

# write_playwright_script  — drop the embedded JS next to node_modules inside
# $TDX_PW_CACHE so ESM `import 'playwright'` resolves without tricks.
# Quoted heredoc ('PWEOF') disables shell expansion so $foo inside JS stays literal.
write_playwright_script() {
  PLAYWRIGHT_SCRIPT="$TDX_PW_CACHE/login.mjs"
  cat > "$PLAYWRIGHT_SCRIPT" <<'PWEOF'
// Headlessly drives the OAuth web flow that `sf org login web` kicked off.
// Flow: login page -> (consent page "Allow Access?") -> localhost callback.
//
// Args:  <oauthUrl> <username> <password>
// Env:   TDX_PW_TIMEOUT_MS  (default 45000)  per-step timeout
//        TDX_PW_CACHE                         where to dump failure artifacts
import { chromium } from 'playwright';

const [oauthUrl, username, password] = process.argv.slice(2);
const TIMEOUT = Number(process.env.TDX_PW_TIMEOUT_MS || 45000);
const ART_DIR = process.env.TDX_PW_CACHE || process.cwd();

if (!oauthUrl || !username || !password) {
  console.error('usage: node login.mjs <url> <user> <pass>');
  process.exit(2);
}

const browser = await chromium.launch({
  headless: true,
  channel: 'chromium-headless-shell',
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});

let page;
try {
  const ctx = await browser.newContext();
  page = await ctx.newPage();
  page.setDefaultTimeout(TIMEOUT);

  // --- Step 1: login page ---------------------------------------------------
  await page.goto(oauthUrl, { waitUntil: 'domcontentloaded' });
  await page.locator('#username').fill(username);
  await page.locator('#password').fill(password);
  await Promise.all([
    page.waitForLoadState('domcontentloaded'),
    page.locator('#Login').click(),
  ]);

  // --- Step 2: wait for either the consent page or direct localhost callback
  // Different orgs take different paths. Pre-authorized apps go straight to
  // localhost; everything else lands on RemoteAccessAuthorizationPage.apexp.
  await Promise.race([
    page.waitForURL(/^http:\/\/localhost:\d+\//, { timeout: TIMEOUT }),
    page.waitForURL(/RemoteAccessAuthorizationPage|oauth2\/authorize|\/setup\/secur/i, { timeout: TIMEOUT }),
  ]);

  if (!page.url().startsWith('http://localhost:')) {
    // The modern consent page (Salesforce re-skinned RemoteAccessAuthorizationPage
    // to a React + SLDS UI in 2024) is a SPA that hydrates AFTER the initial
    // document loads — the Allow button isn't in the DOM until hydration runs.
    // Wait for network idle so React finishes before we start looking.
    await page.waitForLoadState('networkidle').catch(() => {});

    // Primary: ARIA role-based. Works regardless of markup (classic <input
    // id="oaapprove"> OR modern <button class="slds-button_brand">Allow</button>).
    const ALLOW_RE = /^\s*allow\s*$/i;

    // Fallbacks for exotic layouts / older orgs / localizations.
    const ALLOW_SELECTORS = [
      '#oaapprove',
      'input[id="oaapprove"]',
      'input[name="oaapprove"]',
      'input[type="submit"][value="Allow"]',
      'button.slds-button_brand:has-text("Allow")',
      'button:has-text("Allow")',
      'a:has-text("Allow")',
    ];

    async function tryClickIn(scope) {
      try {
        const byRole = scope.getByRole('button', { name: ALLOW_RE }).first();
        if (await byRole.isVisible({ timeout: 500 }).catch(() => false)) {
          await byRole.click().catch(() => {});
          return true;
        }
      } catch (_) { /* scope may not support getByRole — fall through */ }
      for (const sel of ALLOW_SELECTORS) {
        const loc = scope.locator(sel).first();
        if (await loc.isVisible({ timeout: 500 }).catch(() => false)) {
          await loc.click().catch(() => {});
          return true;
        }
      }
      return false;
    }

    async function attempt() {
      if (await tryClickIn(page)) return true;
      for (const frame of page.frames()) {
        if (frame === page.mainFrame()) continue;
        if (await tryClickIn(frame)) return true;
      }
      return false;
    }

    // Up to 6 passes with 2 s between — enough for even slow hydration.
    let clicked = false;
    for (let i = 0; i < 6 && !clicked; i++) {
      clicked = await attempt();
      if (!clicked) await page.waitForTimeout(2000);
    }

    if (!clicked) {
      throw new Error(
        'Could not find the "Allow" button on the consent page. Current URL: ' +
        page.url()
      );
    }

    await page.waitForURL(/^http:\/\/localhost:\d+\//, { timeout: TIMEOUT });
  }

  // --- Step 3: let sf's callback server finish the token exchange ----------
  await page.waitForTimeout(500);
} catch (err) {
  // Always dump a screenshot + HTML so headless failures are debuggable.
  try {
    if (page) {
      const shot = `${ART_DIR}/last-failure.png`;
      const html = `${ART_DIR}/last-failure.html`;
      await page.screenshot({ path: shot, fullPage: true }).catch(() => {});
      await page.content()
        .then(c => import('node:fs').then(fs => fs.writeFileSync(html, c)))
        .catch(() => {});
      console.error(`artifacts: ${shot}  ${html}`);
    }
  } catch (_) { /* best-effort */ }
  console.error('Playwright login failed:', err.message || err);
  await browser.close().catch(() => {});
  process.exit(1);
}

await browser.close();
PWEOF
}

# headless_login <username>
# Runs `sf org login web` with a shimmed `open`/`xdg-open` that intercepts
# the OAuth URL. Playwright then drives that URL to completion. Once the
# redirect hits localhost the CLI's callback server finishes the exchange
# and `sf org login web` exits cleanly.
headless_login() {
  local user="$1" sf_log oauth_url=""
  SHIM_DIR=$(mktemp -d -t tdx-shim-XXXXXX)
  sf_log=$(mktemp -t tdx-sflog-XXXXXX)

  # Shim: write the URL arg to $TDX_URL_FILE and exit 0 so sf CLI thinks
  # the browser opened successfully. Covers both macOS (`open`) and Linux
  # (`xdg-open`) code paths inside the CLI.
  cat > "$SHIM_DIR/open" <<'SHIMEOF'
#!/bin/bash
# shellcheck disable=SC2154
printf '%s\n' "$1" > "$TDX_URL_FILE"
SHIMEOF
  chmod +x "$SHIM_DIR/open"
  cp "$SHIM_DIR/open" "$SHIM_DIR/xdg-open"

  # Kill any stale CLI OAuth server on the default port.
  lsof -ti :1717 2>/dev/null | xargs -I{} kill -9 {} 2>/dev/null || true

  TDX_URL_FILE="$SHIM_DIR/url.txt"
  : > "$TDX_URL_FILE"

  # Launch sf login in background with shimmed PATH + env.
  (
    PATH="$SHIM_DIR:$PATH" \
    TDX_URL_FILE="$TDX_URL_FILE" \
    BROWSER="$SHIM_DIR/open" \
      sf org login web \
        --instance-url "$LOGIN_URL" \
        --alias "$ORG_ALIAS" \
        --set-default \
        > "$sf_log" 2>&1
  ) &
  local sf_pid=$!

  # Wait up to 20 s for the shim to capture the OAuth URL.
  local waited=0
  while [ ! -s "$TDX_URL_FILE" ] && [ $waited -lt 40 ]; do
    sleep 0.5
    waited=$((waited + 1))
  done

  if [ ! -s "$TDX_URL_FILE" ]; then
    err "sf CLI never produced an OAuth URL."
    echo "   sf output:" 1>&2
    sed 's/^/   /' "$sf_log" 1>&2
    kill "$sf_pid" 2>/dev/null || true
    rm -f "$sf_log"
    return 1
  fi
  oauth_url=$(head -1 "$TDX_URL_FILE")

  # Drive the URL headlessly with the embedded Playwright script. The .mjs
  # sits next to $TDX_PW_CACHE/node_modules, so `import 'playwright'` works.
  # Pass TDX_PW_CACHE through so on-failure screenshots/HTML get written
  # somewhere stable ($TDX_PW_CACHE/last-failure.{png,html}).
  if ! PLAYWRIGHT_BROWSERS_PATH="$TDX_PW_CACHE/browsers" \
       TDX_PW_CACHE="$TDX_PW_CACHE" \
       node "$PLAYWRIGHT_SCRIPT" "$oauth_url" "$user" "$TDX_PASSWORD"; then
    err "Headless browser login failed."
    if [ -f "$TDX_PW_CACHE/last-failure.png" ]; then
      echo "   Debug artifacts:" 1>&2
      echo "     $TDX_PW_CACHE/last-failure.png" 1>&2
      echo "     $TDX_PW_CACHE/last-failure.html" 1>&2
      if [ "$(uname -s)" = "Darwin" ]; then
        /usr/bin/open "$TDX_PW_CACHE/last-failure.png" >/dev/null 2>&1 || true
      fi
    fi
    kill "$sf_pid" 2>/dev/null || true
    rm -f "$sf_log"
    return 1
  fi

  # Wait for the sf CLI to finish the token exchange (localhost callback).
  if ! wait "$sf_pid"; then
    err "sf org login web exited with a non-zero status."
    echo "   sf output:" 1>&2
    sed 's/^/   /' "$sf_log" 1>&2
    rm -f "$sf_log"
    return 1
  fi
  rm -f "$sf_log"
}

if [ ! -d "$TARGET_PARENT" ]; then
  err "Target parent does not exist: $TARGET_PARENT"
  {
    echo "   Set TDX_AV_DIR to an existing directory and re-run, e.g.:"
    echo "       TDX_AV_DIR=\"\$HOME\" $0"
  } 1>&2
  exit 1
fi

if [ -d "$TARGET_DIR" ]; then
  step "Wiping existing $TARGET_DIR for a clean setup"
  # Plain rm -rf isn't always enough on macOS Desktop: iCloud, Time Machine,
  # Finder locks, and immutable flags (uchg/schg) silently block deletion
  # while rm still returns 0. Strip flags/xattrs first, then retry.
  if [ "$(uname -s)" = "Darwin" ]; then
    chflags -R nouchg,noschg,nouappnd,noappend "$TARGET_DIR" 2>/dev/null || true
    xattr -rc "$TARGET_DIR" 2>/dev/null || true
  fi
  rm -rf "$TARGET_DIR" 2>/dev/null || true

  # Verify. If anything is still there, dump what's blocking and bail with
  # an actionable hint — don't silently proceed against a half-deleted tree.
  if [ -e "$TARGET_DIR" ]; then
    err "Could not fully delete $TARGET_DIR"
    echo "   Leftover contents:" 1>&2
    ls -laO "$TARGET_DIR" 2>&1 | sed 's/^/     /' 1>&2 || true
    echo "" 1>&2
    echo "   Common causes on macOS Desktop:" 1>&2
    echo "     - iCloud Drive or Finder has the folder open — quit Finder windows showing it." 1>&2
    echo "     - A previous VS Code window is still holding files." 1>&2
    echo "     - Files have the 'uchg' immutable flag (shown as 'uchg' in the ls -laO above)." 1>&2
    echo "" 1>&2
    echo "   Try manually:" 1>&2
    echo "       sudo chflags -R nouchg,noschg \"$TARGET_DIR\"" 1>&2
    echo "       sudo rm -rf \"$TARGET_DIR\"" 1>&2
    exit 1
  fi
fi

require_node
# Always release on exit if we never confirmed, wipe secrets, clean tmp files.
trap 'release_sandbox; cleanup_login_tmp; scrub_secrets' EXIT

step "Enter the 4-digit TDX access PIN"
# -s hides the PIN from the terminal; </dev/tty makes this work under
# `bash <(curl ...)` where stdin would otherwise be the script body.
read -r -s -p "PIN: " STAFF_PIN </dev/tty
echo
if ! printf '%s' "$STAFF_PIN" | grep -Eq '^[0-9]{4}$'; then
  err "PIN must be exactly 4 digits."
  exit 1
fi

# Prompt for the sandbox password if TDX_PASSWORD isn't already set.
# Input is shown as typed (user preference) — fail fast on bad creds via
# the Playwright login if there's a typo.
if [ -z "$TDX_PASSWORD" ]; then
  step "Enter the sandbox password"
  read -r -p "Password: " TDX_PASSWORD </dev/tty
  if [ -z "$TDX_PASSWORD" ]; then
    err "Password is required."
    exit 1
  fi
fi

step "Allocating sandbox..."
claim_sandbox "$STAFF_PIN"

# Kick off Playwright install in the background NOW. It will run in parallel
# with the (slow) sf template generate project steps below. By the time we
# reach the login step, the install is usually already done. No-op when the
# cache is already warm.
ensure_playwright_bg

step "Removing existing Salesforce auth for alias $ORG_ALIAS (if any)"
sf org logout --target-org "$ORG_ALIAS" --no-prompt >/dev/null 2>&1 || true

step "Creating root directory: $TARGET_DIR"
run_check "mkdir $TARGET_DIR" mkdir -p "$TARGET_DIR"
cd "$TARGET_DIR"

step "Creating standard SFDX project: $STANDARD_PROJ"
run_check "sf template generate project $STANDARD_PROJ" \
    sf template generate project --name "$STANDARD_PROJ" --template standard

step "Creating React (B2C / external) SFDX project: $B2C_PROJ"
run_check "sf template generate project $B2C_PROJ" \
    sf template generate project --name "$B2C_PROJ" --template reactexternalapp

# Fully headless OAuth: shim `open` to capture sf CLI's OAuth URL, drive the
# login page with Playwright (chromium-headless-shell), let sf's own callback
# server complete the token exchange. Zero attendee interaction beyond PIN.
wait_for_playwright
write_playwright_script

step "Authorizing $CLAIMED_USER (headless browser login in progress...)"
if ! headless_login "$CLAIMED_USER"; then
  err "Automated login failed. Re-run $0 to try again."
  exit 1
fi

# Sanity check: the authenticated username must match the sandbox we claimed.
ACTUAL=$(sf org display --target-org "$ORG_ALIAS" --json 2>/dev/null | json_get_path result.username) \
  || { err "Could not read sf org display output."; exit 1; }
if [ "$ACTUAL" != "$CLAIMED_USER" ]; then
  err "Logged-in username ($ACTUAL) does not match the issued sandbox ($CLAIMED_USER)."
  err "Releasing the sandbox and aborting."
  exit 1
fi

confirm_sandbox || { err "Could not confirm sandbox claim with the broker."; exit 1; }
step "Sandbox $CLAIMED_USER is yours."

for proj in "$STANDARD_PROJ" "$B2C_PROJ"; do
  step "Configuring $proj (default org + npm install)"
  (
    cd "$proj"
    run_check "set default org ($proj)" sf config set target-org="$ORG_ALIAS"

    # Inject cached lock file for deterministic offline resolution
    if [ "$proj" = "$STANDARD_PROJ" ]; then
      inject_lockfile "." "standard"
    else
      inject_lockfile "." "reactexternalapp"
    fi

    echo "   Running npm install for $proj..."
    run_check "npm install ($proj)" npm install --loglevel=error "${NPM_CACHE_ARGS[@]}"
  )
done

# The reactexternalapp template places the React UI bundle under force-app.
if [ -f "$B2C_PROJ/$UI_BUNDLE/package.json" ]; then
  step "Installing $B2C_PROJ UI bundle dependencies"
  (
    cd "$B2C_PROJ/$UI_BUNDLE"
    inject_lockfile "." "reactexternalapp-ui"
    echo "   Running npm install for $B2C_PROJ UI bundle..."
    run_check "npm install ($B2C_PROJ UI)" npm install --loglevel=error "${NPM_CACHE_ARGS[@]}"
  )
fi

step "Done. Projects are under $(pwd)"

# ---- Step 5: open the chosen project in VS Code -----------------------------
# Honor TDX_VSCODE_PROJECT=Todo|Pronto|skip for unattended kiosk runs;
# otherwise prompt. `code` CLI preferred (cross-platform); macOS has the
# `open -a` fallback if the CLI isn't on PATH.
VSCODE_CHOICE="${TDX_VSCODE_PROJECT:-}"
if [ -z "$VSCODE_CHOICE" ]; then
  echo ""
  echo "Open a project in VS Code?"
  echo "  [1] $STANDARD_PROJ   (standard SFDX — Apex / LWC)"
  echo "  [2] $B2C_PROJ   (React external app)"
  echo "  [s] skip"
  read -r -p "Choice [1/2/s]: " ans </dev/tty || ans="s"
  case "$ans" in
    1|t|T|todo|Todo)        VSCODE_CHOICE="$STANDARD_PROJ" ;;
    2|p|P|pronto|Pronto)    VSCODE_CHOICE="$B2C_PROJ"      ;;
    *)                      VSCODE_CHOICE="skip"           ;;
  esac
fi

if [ "$VSCODE_CHOICE" != "skip" ] && [ -n "$VSCODE_CHOICE" ]; then
  VSCODE_TARGET="$TARGET_DIR/$VSCODE_CHOICE"
  if [ ! -d "$VSCODE_TARGET" ]; then
    err "Project folder not found: $VSCODE_TARGET"
  elif command -v code >/dev/null 2>&1; then
    step "Opening $VSCODE_CHOICE in VS Code"
    code "$VSCODE_TARGET" >/dev/null 2>&1 &
  elif [ "$(uname -s)" = "Darwin" ] && [ -d "/Applications/Visual Studio Code.app" ]; then
    step "Opening $VSCODE_CHOICE in VS Code"
    /usr/bin/open -a "Visual Studio Code" "$VSCODE_TARGET" >/dev/null 2>&1 &
  else
    echo ""
    echo "   VS Code CLI not on PATH. Open this folder manually:"
    echo "       $VSCODE_TARGET"
    if [ "$(uname -s)" = "Darwin" ]; then
      echo "   (In VS Code: Cmd+Shift+P → 'Shell Command: Install code command in PATH')"
    fi
  fi
fi
