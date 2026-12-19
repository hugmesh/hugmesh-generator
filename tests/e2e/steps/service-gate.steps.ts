// service-gate.steps.ts — skip a scenario about a service THIS mesh never installed.
//
// A scenario tagged `@service:<x>` (or carrying it in an Examples column) asserts a wall in
// front of a service. When GET /api/federation/capabilities lists <x> installed=false (the
// brand plan left it out: tube, owncast, character-forge on some meshes) there is nothing to
// assert on, and the scenario would fail against a service that was never there. It is skipped
// WITH THE NAMED REASON instead, so it still shows up in --list and in the report.
//
// ONLY an explicit installed=false skips. A slug the list does not carry, or a list that
// cannot be read (any status but 200, a transport error, non-JSON), runs the scenario exactly
// as before, so a broken capability endpoint can never turn real failures into skips.
//
// WHY ITS OWN FILE and not the Before hook in world.ts. world.ts is imported by every step
// file, onion ones included, and tests/stack/test-tor-flip-wiring.sh (T15) refuses any network
// call reachable from a @via:onion step file's imports: the HAR audit cannot vouch for it.
// This file is globbed by the runner, imported by nobody, and reads the list through the
// test's own `request` fixture (the project's baseURL and proxy).
import { Before } from './world';

const cache = new Map<string, Promise<Map<string, boolean> | null>>();

type Req = { get(url: string, o?: { timeout?: number; headers?: Record<string, string> }): Promise<{ ok(): boolean; json(): Promise<unknown> }> };

function installed(key: string, request: Req): Promise<Map<string, boolean> | null> {
  let pending = cache.get(key);
  if (!pending) {
    pending = (async () => {
      try {
        const res = await request.get('/api/federation/capabilities', {
          timeout: 8_000,
          // An API client, not a browser: a bot wall (Anubis) answers a browser user agent
          // with its challenge page, which is HTML and reads as "list unavailable".
          headers: { 'user-agent': 'hugmesh-e2e-service-gate', accept: 'application/json' },
        });
        if (!res.ok())  return null;
        const rows = (await res.json()) as Array<{ slug?: string; installed?: boolean }>;
        if (!Array.isArray(rows)) return null;
        return new Map(rows.filter((r) => typeof r.slug === 'string')
          .map((r) => [r.slug as string, r.installed === true] as [string, boolean]));
      } catch {
        return null;
      }
    })();
    cache.set(key, pending);
  }
  return pending;
}

Before(async ({ dimensions, $testInfo, baseURL, request }) => {
  if (!dimensions.service) return;
  const rows = await installed(baseURL ?? '', request as unknown as Req);
  if (rows && rows.get(dimensions.service) === false) {
    $testInfo.skip(
      true,
      `@service:${dimensions.service} is not installed on this mesh `
      + '(GET /api/federation/capabilities reports installed=false); the brand plan did not select it.',
    );
  }
});
