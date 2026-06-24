# Bug report: `adapter-node` production server deadlocks at startup ("Detected unsettled top-level await") when `hooks.server.ts`'s static import graph reaches `$env/dynamic/private` or `redirect`

> Status: workaround applied in this repo (see `workaround-hooks.server.ts`). This document is written to be
> copy-pasteable into a SvelteKit GitHub issue. It is deliberately explicit about what is **proven**
> vs. what is still **open**. A from-scratch minimal reproduction IS included
> (`reproduce-adapter-node-tla-deadlock.sh`) and confirms the bug is not app-specific — see
> "Reproduction scope".

## Summary

A SvelteKit app built with `@sveltejs/adapter-node` **hangs forever at startup** (`node build`) and
never binds its HTTP socket. Node prints:

```
Warning: Detected unsettled top-level await at file:///.../build/server/chunks/<hash>.js:13056
await server.init({
^
```

…then the process exits with **code 13** (Node's dedicated exit code for "unsettled top-level
await": the main module graph has a pending top-level `await` while the event loop is empty, so Node
gives up rather than hang). The server never reaches `listen()`, so every request gets
`ECONNREFUSED`.

Critically:

- It reproduces **only in the production bundle** (`node build`).
- `pnpm dev` / `vite dev` works perfectly.
- `pnpm build` succeeds with no errors; `svelte-check` reports 0 errors / 0 warnings.
- So nothing catches it until the **first real production boot**.

## Environment

| Package | Version |
| --- | --- |
| `@sveltejs/kit` | 2.65.2 |
| `@sveltejs/adapter-node` | 5.5.5 |
| `vite` | 8.0.16 |
| `svelte` | 5.56.3 |
| Node | v22.22.2 (also reproduced on v22.22.3) |
| OS | Linux |

Adapter config is the default `adapter()` (out `build`, `node build`).

## Minimal trigger (at the hooks level)

Reduce `workaround-hooks.server.ts` to nothing but a single import of `$env/dynamic/private`:

```ts
// src/hooks.server.ts
import { env } from '$env/dynamic/private';
import type { Handle } from '@sveltejs/kit';

export const handle: Handle = async ({ event, resolve }) => {
	void env.SOME_VAR;
	return resolve(event);
};
```

```sh
pnpm build && node build
# -> "Detected unsettled top-level await ... await server.init({" ; exit 13 ; never listens
```

The exact same deadlock occurs if, instead, the only import is `redirect` from `@sveltejs/kit`:

```ts
// src/hooks.server.ts
import { redirect, type Handle } from '@sveltejs/kit';

export const handle: Handle = async ({ event, resolve }) => {
	if (event.url.pathname === '/__never') redirect(302, '/');
	return resolve(event);
};
```

```sh
pnpm build && node build   # -> same deadlock, exit 13
```

By contrast, importing `building` from `$app/environment` does **not** deadlock — the server boots
and serves normally.

### Bisection table (each row = the *only* import in `hooks.server.ts`)

| `hooks.server.ts` static imports | `node build` result |
| --- | --- |
| *(nothing — pure passthrough `({event,resolve}) => resolve(event)`)* | ✅ Listening, 200 |
| `building` from `$app/environment` | ✅ Listening, 200 |
| `env` from `$env/dynamic/private` | ❌ unsettled TLA, exit 13 |
| `redirect` from `@sveltejs/kit` | ❌ unsettled TLA, exit 13 |
| `auth` (→ `$lib/server/db` → `$env/dynamic/private`) | ❌ unsettled TLA, exit 13 |

> Note: Prisma 7 and Better Auth are present in the real app but are **red herrings** — they only
> matter because they transitively `import { env } from '$env/dynamic/private'`. The deadlock is
> fully reproducible with just `$env/dynamic/private` and nothing else.

## Expected vs. actual

- **Expected:** `node build` boots and listens, exactly like `vite dev`. Importing
  `$env/dynamic/private` or `redirect` in `hooks.server.ts` is an extremely common, documented
  pattern.
- **Actual:** the production server deadlocks before listening; exit 13.

## Root cause analysis

`adapter-node`'s server entry evaluates a **top-level `await server.init()`** in the main server
bundle chunk. Inside kit, `Server.init` does (paraphrased from the built output):

```js
async init({ env, read }) {
  set_private_env(...); set_public_env(...);
  await (init_promise ??= (async () => {
    const module = await get_hooks();   // <-- dynamic import() of the user's hooks module
    this.#options.hooks = { handle: module.handle ?? ..., ... };
    if (module.init) await module.init();
  })());
}
```

`get_hooks()` is a **dynamic `import()`** of the compiled hooks module. A dynamic `import()` only
resolves once the imported module's **entire static dependency graph** has finished evaluating
(standard ESM semantics).

The bundler (Rollup/Vite) has placed the runtime modules **`$env/dynamic/private` (its `private_env`
proxy)** and **`@sveltejs/kit`'s `redirect`** *into the very same chunk that holds
`await server.init()`*. Therefore, when the hooks chunk statically imports either of them, the hooks
module's static graph includes the chunk that is **currently suspended** on `await server.init()`.

That closes a cycle that can never settle:

```
main chunk:  await server.init()
                   └─ await get_hooks()                         (dynamic import of hooks chunk)
                          └─ evaluate hooks chunk's static graph
                                 └─ which statically imports the main chunk (private_env / redirect)
                                        └─ main chunk is still evaluating (blocked on server.init)
                                               └─ ⟲ DEADLOCK
```

Node observes a pending top-level `await` with an otherwise-idle event loop and exits 13.

This also explains the dev/prod split: `vite dev` does not run adapter-node's top-level
`await server.init()` entry, so the cycle never forms there.

## Evidence from the built bundle

The server-init chunk (`build/server/chunks/CEnvyx7R-bMQ2Swig.js` in one build) contains **both** the
`init` definition and the top-level call:

```
CEnvyx7R-bMQ2Swig.js:11985:  async init({ env, read }) {
CEnvyx7R-bMQ2Swig.js:13056:  await server.init({
```

The compiled hooks chunk imports `private_env` **directly from that same chunk**:

```
build/server/chunks/hooks.server-F6dg0TbE.js:1:
  import { a as private_env } from './CEnvyx7R-bMQ2Swig.js';
```

…and both `redirect` and the `$env` proxy are exported by that init chunk (here imported by a route
chunk), confirming co-location:

```
build/server/chunks/10-ofCgF_Ow.js:1:
  import { H as redirect, a as private_env } from './CEnvyx7R-bMQ2Swig.js';
```

So the two confirmed triggers (`$env/dynamic/private` and `redirect`) are literally exported from the
chunk that is suspended on `await server.init()`.

## Instrumented confirmation (evaluation order)

To check the mechanism rather than just assert it, add a module-scope log to `hooks.server.ts`:

```ts
import { env } from '$env/dynamic/private';
import type { Handle } from '@sveltejs/kit';
console.error('[PROBE] hooks.server.ts module body evaluated');
export const handle: Handle = async ({ event, resolve }) => { void env.SOME_VAR; return resolve(event); };
```

The hooks module body is a single synchronous statement, so it either runs fully or not at all.
Observed on `node build`:

| Trigger | `[PROBE]` printed? | `Listening`? | Result |
| --- | --- | --- | --- |
| `$env/dynamic/private` | **no** | no | unsettled-await, exit 13 |
| `redirect` | **no** | no | unsettled-await, exit 13 |
| `building` (control) | **yes** | yes | HTTP 200 |

In the deadlock cases the hooks module body **never executes** — evaluation is blocked *before* the
module runs. That is what the cycle predicts: `get_hooks()` (the dynamic import of the hooks module)
can't complete because the hooks module's static graph includes the suspended `server.init` chunk, so
the module never reaches the "evaluated" state and its body never runs. The `building` control, whose
static graph does **not** reach that chunk, evaluates and boots normally. This experiment had a real
chance to falsify the explanation (if `[PROBE]` had printed in the failing cases, the stuck point
would *not* be the hooks static import) and it did not. The bundled `reproduce-*.sh` runs this
instrumented version and prints the verdict. (The one inference not directly instrumented here is the
exact ESM rule that a dynamic import of a graph containing an already-suspended async module waits for
it — that is the standard spec behavior, but it is reasoned, not measured.)

## Why it doesn't break every SvelteKit app

Whether `$env/dynamic/*` and `@sveltejs/kit` runtime helpers land in the **same** chunk as
`server.init` is a Rollup/Vite code-splitting outcome that depends on the entire module graph. In
projects where they split into a different chunk, the static back-edge into the suspended chunk
doesn't exist and there is no cycle. That makes this a **latent, graph-/version-sensitive trap**
rather than a universal failure — which is exactly what makes it dangerous: it can appear after an
unrelated change shifts chunking, and only at the first production boot.

## Workaround (applied here)

Keep `$env/dynamic/private` and `@sveltejs/kit` value imports **out of the hooks module's static
import graph**:

1. Import server modules that touch `$env` **lazily, inside `handle`**:
   ```ts
   const { auth } = await import('$lib/server/auth');
   ```
   The dynamic import is cached by the loader, so it's a one-time cost on the first request — and by
   then `server.init()` has already settled, so there is no cycle.
2. **Don't import `redirect`.** Return a redirect response directly:
   ```ts
   return new Response(null, { status: 302, headers: { location: '/login' } });
   ```
3. `building` from `$app/environment` is safe to import statically (verified — it lands in a
   different chunk).

See `workaround-hooks.server.ts` in this repo for the full commented version.

## Suggested fixes (for maintainers)

Any one of these would break the cycle structurally:

- **Don't co-locate** `server.init`'s top-level await with re-exportable runtime modules
  (`$env/dynamic/*`, `@sveltejs/kit` runtime helpers) — force `server.init`'s entry into its own chunk
  that nothing else imports.
- Make `get_hooks()`/`server.init` resilient to a hooks graph that statically references the init
  chunk (don't gate init completion on the *full* static graph of the dynamically-imported hooks).
- Reconsider the top-level `await server.init()` in the adapter-node entry; an async bootstrap that
  isn't itself a node in the importable module graph wouldn't deadlock against `get_hooks()`.
- At minimum: **detect and warn** at build time when a hooks module statically imports something that
  resolves into the `server.init` chunk.

## Reproduction scope / open questions

- **CONFIRMED to reproduce from scratch.** A minimal `@sveltejs/adapter-node` app — pinned to the
  versions in the table above, whose *only* non-default code is the 3-line `hooks.server.ts` shown
  under "Minimal trigger" (plus one trivial `+page.svelte`, default `app.html`/configs, nothing
  else) — deadlocks on `node build` exactly as described. **No Prisma, no Better Auth, no large
  module graph required.** A one-command reproduction script is included in this repo:
  `reproduce-adapter-node-tla-deadlock.sh` (defaults to the `$env` trigger; also supports
  `TRIGGER=redirect`, and `TRIGGER=building` as a boots-fine control). Observed: `$env` → deadlock,
  `redirect` → deadlock, `building` → boots (HTTP 200). So this is **not** specific to the original
  application — it is a vanilla adapter-node + `$env/dynamic/private` (or `redirect`) interaction.
- Still open: no version bisection of `@sveltejs/kit` / `vite` / `@sveltejs/adapter-node` to find
  when (or whether) the chunking behavior that co-locates `$env`/`redirect` with `server.init` was
  introduced.
- Still open: the exact Rollup/Vite heuristic that decides that co-location is not characterized here.

— Investigation + workaround by Claude (Opus 4.8) with Ryan Champion, 2026-06-24.
