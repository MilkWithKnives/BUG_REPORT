import { building } from '$app/environment';
import type { Handle } from '@sveltejs/kit';

// ── adapter-node startup deadlock: why this file looks unusual ────────────────────────────────
// SvelteKit's production server boots with a top-level `await server.init()` in its main bundle
// chunk. `server.init` then dynamically imports this hooks module (`await get_hooks()`), and that
// dynamic import only resolves once this module's ENTIRE static import graph has evaluated. So any
// static import here that resolves back into the main chunk — the one currently suspended on
// `await server.init` — creates a top-level-await cycle that never settles: `node build` hangs at
// startup with "Detected unsettled top-level await" (exit 13) and never listens.
//
// TWO things resolve into that suspended chunk, so both are kept OUT of this module's static graph:
//   1. `$lib/server/auth` → `$lib/server/db`, both of which import `$env/dynamic/private` (the env
//      proxy lives in the main chunk). → imported lazily inside handle, below.
//   2. `redirect` (and other value exports) from `@sveltejs/kit`, which Rollup bundles into the
//      main chunk. → not imported at all; we return a plain 302 Response instead.
// `building` from `$app/environment` is safe (verified — it lands in a different chunk).
//
// None of this reproduces under `pnpm dev` (Vite has no `server.init` top-level await), which is
// why it only surfaced on the first real `node build`. Do NOT re-add a top-level
// `import { auth } from '$lib/server/auth'` or `import { redirect } from '@sveltejs/kit'` here.
// ──────────────────────────────────────────────────────────────────────────────────────────────

export const handle: Handle = async ({ event, resolve }) => {
	// Lazy (cached after first request) — see the header comment for why these can't be static.
	const { auth } = await import('$lib/server/auth');
	const { svelteKitHandler } = await import('better-auth/svelte-kit');

	// Resolve the session once and expose it (plus the active tenant) to load functions.
	const session = await auth.api.getSession({ headers: event.request.headers });
	event.locals.user = session?.user ?? null;
	event.locals.session = session?.session ?? null;
	event.locals.organizationId =
		(session?.session as { activeOrganizationId?: string } | undefined)?.activeOrganizationId ??
		null;

	// Server-side guard for the authenticated app group — covers ssr:false pages, so an
	// unauthenticated request gets a real 302 instead of the empty shell. We return a 302 Response
	// directly rather than calling `redirect()` from '@sveltejs/kit' (see header comment — importing
	// it deadlocks the production bundle).
	if (event.route.id?.includes('(app)') && !event.locals.user) {
		return new Response(null, { status: 302, headers: { location: '/login' } });
	}

	// Mounts Better Auth's /api/auth/* routes and resolves everything else.
	return svelteKitHandler({ event, resolve, auth, building });
};
