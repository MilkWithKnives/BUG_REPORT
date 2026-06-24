#!/usr/bin/env bash
###############################################################################
# Self-contained reproduction of the @sveltejs/adapter-node
# "Detected unsettled top-level await" production-startup DEADLOCK.
#
# Companion to:
#   BUG-adapter-node-server-init-tla-deadlock.md
#   BUG-adapter-node-server-init-tla-deadlock.txt
#
# WHAT IT DOES
#   Scaffolds a from-scratch, minimal SvelteKit + adapter-node app (pinned
#   versions) whose ONLY non-default code is a tiny hooks.server.ts. It then
#   `npm run build` and `node build`. The production server deadlocks at startup
#   (Node exit code 13, "unsettled top-level await") and NEVER listens — even
#   though `vite dev`, the build, and svelte-check are all clean.
#
#   The hooks.server.ts also contains an instrumentation line:
#       console.error('[PROBE] hooks.server.ts module body evaluated')
#   at module scope. This lets you SEE the mechanism, not just the symptom:
#     - deadlock cases ($env / redirect): [PROBE] NEVER prints -> the hooks
#       module body never executes -> evaluation is blocked before it runs,
#       consistent with get_hooks() (a dynamic import of the hooks module)
#       waiting on the still-suspended `await server.init()` chunk.
#     - control case (building): [PROBE] prints, THEN "Listening" -> boots fine.
#
# USAGE
#   bash reproduce-adapter-node-tla-deadlock.sh             # default: $env trigger
#   TRIGGER=redirect bash reproduce-adapter-node-tla-deadlock.sh
#   TRIGGER=building bash reproduce-adapter-node-tla-deadlock.sh   # control: boots
#
#   TRIGGER values:
#     env       (default) hooks imports only `$env/dynamic/private`  -> DEADLOCK
#     redirect            hooks imports only `redirect`              -> DEADLOCK
#     building            hooks imports only `building`              -> boots (200)
#
# REQUIREMENTS: node >= 18, npm, network (to install the pinned deps).
#
# CONFIRMED on: @sveltejs/kit 2.65.2, @sveltejs/adapter-node 5.5.5,
#               @sveltejs/vite-plugin-svelte 7.1.2, vite 8.0.16, svelte 5.56.3,
#               typescript 6.0.3, node v22.22.2 (Linux).
###############################################################################
set -euo pipefail

TRIGGER="${TRIGGER:-env}"
PORT="${PORT:-3210}"
DIR="${1:-$(mktemp -d -t sk-adapter-node-tla-XXXXXX)}"

echo ">> trigger = $TRIGGER"
echo ">> scaffolding minimal repro in: $DIR"
mkdir -p "$DIR/src/routes"
cd "$DIR"

cat > package.json <<'JSON'
{
  "name": "adapter-node-tla-repro",
  "private": true,
  "type": "module",
  "scripts": { "dev": "vite dev", "build": "vite build" },
  "devDependencies": {
    "@sveltejs/adapter-node": "5.5.5",
    "@sveltejs/kit": "2.65.2",
    "@sveltejs/vite-plugin-svelte": "7.1.2",
    "svelte": "5.56.3",
    "typescript": "6.0.3",
    "vite": "8.0.16"
  }
}
JSON

cat > svelte.config.js <<'JS'
import adapter from '@sveltejs/adapter-node';
import { vitePreprocess } from '@sveltejs/vite-plugin-svelte';

export default {
  preprocess: vitePreprocess(),
  kit: { adapter: adapter() }
};
JS

cat > vite.config.js <<'JS'
import { sveltekit } from '@sveltejs/kit/vite';
import { defineConfig } from 'vite';

export default defineConfig({ plugins: [sveltekit()] });
JS

cat > tsconfig.json <<'JSON'
{ "extends": "./.svelte-kit/tsconfig.json" }
JSON

cat > src/app.html <<'HTML'
<!doctype html>
<html lang="en">
  <head><meta charset="utf-8" />%sveltekit.head%</head>
  <body><div>%sveltekit.body%</div></body>
</html>
HTML

cat > src/routes/+page.svelte <<'SVELTE'
<h1>repro</h1>
SVELTE

# --- the ONLY non-default code: hooks.server.ts (one of three trigger variants) ---
# Each variant logs '[PROBE] ...' at MODULE scope so you can observe whether the
# hooks module body ever runs (see header). The body is one synchronous statement,
# so it either runs fully or not at all.
case "$TRIGGER" in
  env)
    cat > src/hooks.server.ts <<'TS'
import { env } from '$env/dynamic/private';
import type { Handle } from '@sveltejs/kit';

console.error('[PROBE] hooks.server.ts module body evaluated (env trigger)');

export const handle: Handle = async ({ event, resolve }) => {
  void env.SOME_VAR;
  return resolve(event);
};
TS
    ;;
  redirect)
    cat > src/hooks.server.ts <<'TS'
import { redirect, type Handle } from '@sveltejs/kit';

console.error('[PROBE] hooks.server.ts module body evaluated (redirect trigger)');

export const handle: Handle = async ({ event, resolve }) => {
  if (event.url.pathname === '/__never') redirect(302, '/');
  return resolve(event);
};
TS
    ;;
  building)
    cat > src/hooks.server.ts <<'TS'
import { building } from '$app/environment';
import type { Handle } from '@sveltejs/kit';

console.error('[PROBE] hooks.server.ts module body evaluated (building control)');

export const handle: Handle = async ({ event, resolve }) => {
  if (building) { /* no-op */ }
  return resolve(event);
};
TS
    ;;
  *) echo "unknown TRIGGER '$TRIGGER' (use env|redirect|building)"; exit 2 ;;
esac

echo ">> installing pinned deps (this needs network) ..."
npm install --silent

echo ">> building ..."
npm run build

echo ">> launching 'node build' (PORT=$PORT); killed after ~14s ..."
echo "=========================== node build output ==========================="
LOG="$(mktemp)"
set +e
SOME_VAR=hello PORT="$PORT" HOST=127.0.0.1 ORIGIN="http://127.0.0.1:$PORT" timeout 14 node build >"$LOG" 2>&1 &
SRV=$!
# wait for it to (try to) listen, then probe
HTTP=$(curl -s --retry-connrefused --retry 8 --retry-delay 1 --max-time 12 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null); HTTP=${HTTP:-000}
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
cat "$LOG"
echo "========================================================================="

PROBE=$(grep -c '\[PROBE\]'                "$LOG" 2>/dev/null || true);  PROBE=${PROBE:-0}
LISTEN=$(grep -c 'Listening on'            "$LOG" 2>/dev/null || true);  LISTEN=${LISTEN:-0}
UNSET=$(grep -c 'unsettled top-level await' "$LOG" 2>/dev/null || true); UNSET=${UNSET:-0}
rm -f "$LOG"

echo
echo ">> OBSERVED:  HTTP=$HTTP   [PROBE] lines=$PROBE   Listening=$LISTEN   unsettled-await=$UNSET"
echo ">> VERDICT:"
if [ "$UNSET" -gt 0 ]; then
  echo "   DEADLOCK REPRODUCED. Server never listened (HTTP=$HTTP, exit 13)."
  if [ "$PROBE" -eq 0 ]; then
    echo "   And [PROBE] never printed => the hooks.server.ts module body NEVER ran."
    echo "   Evaluation is blocked BEFORE the hooks module executes — consistent with"
    echo "   get_hooks() (dynamic import of the hooks module) waiting on the suspended"
    echo "   'await server.init()' chunk, because the hooks graph statically imports it."
  else
    echo "   NOTE: [PROBE] printed despite the deadlock — the hooks module DID evaluate,"
    echo "   which would mean the stuck point is NOT the hooks static import. Please report."
  fi
elif [ "$HTTP" = "200" ]; then
  echo "   Booted normally (HTTP 200). [PROBE]=$PROBE, Listening=$LISTEN."
  echo "   (Expected for TRIGGER=building; if you see this for env/redirect on your"
  echo "    versions, the chunking did not co-locate \$env/redirect with server.init.)"
else
  echo "   Inconclusive (HTTP=$HTTP). Inspect the node build output above."
fi
echo
echo ">> For contrast, 'npm run dev' in $DIR boots fine for ALL triggers"
echo "   (vite dev has no top-level 'await server.init()', so the cycle never forms)."
echo ">> repro dir kept at: $DIR"
