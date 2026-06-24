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
#   versions) whose ONLY non-default code is a 3-line hooks.server.ts. It then
#   `npm run build` and `node build`. The production server deadlocks at startup
#   (Node exit code 13, "unsettled top-level await") and NEVER listens — even
#   though `vite dev`, the build, and svelte-check are all clean.
#
# USAGE
#   bash reproduce-adapter-node-tla-deadlock.sh            # default: $env trigger
#   TRIGGER=redirect bash reproduce-adapter-node-tla-deadlock.sh
#   TRIGGER=building bash reproduce-adapter-node-tla-deadlock.sh   # control: boots
#
#   TRIGGER values:
#     env       (default) hooks.server.ts imports only `$env/dynamic/private`  -> DEADLOCK
#     redirect            hooks.server.ts imports only `redirect`              -> DEADLOCK
#     building            hooks.server.ts imports only `building`              -> boots (200)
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

cat > .env <<'ENV'
SOME_VAR=hello
ENV

# --- the ONLY non-default code: hooks.server.ts (one of three trigger variants) ---
case "$TRIGGER" in
  env)
    cat > src/hooks.server.ts <<'TS'
import { env } from '$env/dynamic/private';
import type { Handle } from '@sveltejs/kit';

export const handle: Handle = async ({ event, resolve }) => {
  void env.SOME_VAR;
  return resolve(event);
};
TS
    ;;
  redirect)
    cat > src/hooks.server.ts <<'TS'
import { redirect, type Handle } from '@sveltejs/kit';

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

echo ">> launching 'node build' (PORT=$PORT); it will be killed after 8s ..."
echo "------------------------------------------------------------------------"
set +e
SOME_VAR=hello PORT="$PORT" HOST=127.0.0.1 ORIGIN="http://127.0.0.1:$PORT" timeout 8 node build &
SRV=$!
# give it time to (try to) start, then probe
( sleep 5; curl -s -o /dev/null -w '__HTTP__=%{http_code}\n' "http://127.0.0.1:$PORT/" ) &
PROBE=$!
wait "$SRV" 2>/dev/null
CODE="$(wait "$PROBE" 2>/dev/null; true)"
echo "------------------------------------------------------------------------"

# Re-probe deterministically isn't possible after the server is killed; instead
# infer from whether the 'unsettled top-level await' warning appeared. The probe
# line '__HTTP__=000' (printed above) means the server never listened.
echo
echo ">> VERDICT:"
echo "   - If you saw 'Detected unsettled top-level await ... await server.init({'"
echo "     above and the probe printed '__HTTP__=000', the BUG REPRODUCED"
echo "     (server never listened; exit 13)."
echo "   - With TRIGGER=building you should instead see 'Listening on ...' and"
echo "     '__HTTP__=200' (the control case that boots normally)."
echo
echo ">> For contrast, 'npm run dev' in $DIR works fine for ALL triggers"
echo "   (vite dev has no top-level 'await server.init()', so the cycle never forms)."
echo ">> repro dir kept at: $DIR"
