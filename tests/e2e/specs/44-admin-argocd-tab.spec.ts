import { test, expect, request } from '@playwright/test';
import type { APIRequestContext } from '@playwright/test';
import { loginPassword } from './rbac-roles';

// 44 — the admin console's Argo CD tab (hugmesh-admin-bff-api net.hugmesh.adminbff.argocd):
//   GET  /bff/admin/argocd/applications            -> {items:[ArgoApp], unavailable}
//   GET  /bff/admin/argocd/applications/{name}     -> {app, resourceTree:{nodes}, message}
//   POST /bff/admin/argocd/applications/{name}/sync body {confirm:"<name>"} (the name must be typed)
//   GET  /bff/admin/argocd/applications/{name}/workloads
//   PUT  /bff/admin/argocd/applications/{name}/workloads/{kind}/{workload}/resources
// Before this the tab answered 404 for every call and showed nothing. ROLE_ADMIN only.
// The resource edit is exercised with an UNCHANGED round trip (read the workload's settings, write
// the same settings back) so the test never perturbs the running mesh.

async function loginAs(api: APIRequestContext, username: string): Promise<void> {
  const r = await api.post('/bff/login', { data: { username, password: loginPassword() } });
  expect(r.status(), `native login ${username} -> ${r.status()}`).toBe(200);
}

const BASE = '/bff/admin/argocd/applications';

test.describe('Admin console: Argo CD tab', () => {
  test('admin lists the Applications and opens one with its resource tree', async ({ baseURL }) => {
    const api = await request.newContext({ baseURL, ignoreHTTPSErrors: true });
    await loginAs(api, 'e2e-admin');
    const list = await api.get(BASE);
    expect(list.status(), 'list').toBe(200);
    const body = await list.json();
    expect(body.unavailable, 'Argo access is enabled on this lane').toBe(false);
    expect(body.items.length, 'the mesh has Applications').toBeGreaterThan(5);
    for (const a of body.items) {
      expect(a.name).toBeTruthy();
      expect(['Synced', 'OutOfSync', 'Unknown']).toContain(a.syncStatus);
    }
    const one = body.items.find((a: { name: string }) => a.name === 'tuwunel') ?? body.items[0];
    const d = await api.get(`${BASE}/${one.name}`);
    expect(d.status(), 'detail').toBe(200);
    const detail = await d.json();
    expect(detail.app.name).toBe(one.name);
    expect(Array.isArray(detail.resourceTree.nodes)).toBe(true);
    expect((await api.get(`${BASE}/no-such-application-xyz`)).status()).toBe(404);
    await api.dispose();
  });

  test('a sync needs the application name typed (wrong name -> 400, nothing synced)', async ({ baseURL }) => {
    const api = await request.newContext({ baseURL, ignoreHTTPSErrors: true });
    await loginAs(api, 'e2e-admin');
    const r = await api.post(`${BASE}/tuwunel/sync`, { data: { confirm: 'something-else' } });
    expect(r.status()).toBe(400);
    await api.dispose();
  });

  test('workload compute settings read back and an unchanged write is accepted; junk is refused', async ({ baseURL }) => {
    const api = await request.newContext({ baseURL, ignoreHTTPSErrors: true });
    await loginAs(api, 'e2e-admin');
    const w = await api.get(`${BASE}/tuwunel/workloads`);
    expect(w.status(), 'workloads').toBe(200);
    const wl = (await w.json()).items.find((x: { kind: string; name: string }) => x.kind === 'Deployment' && x.name === 'tuwunel');
    expect(wl, 'the tuwunel Deployment is in its Application').toBeTruthy();
    expect(['BestEffort', 'Burstable', 'Guaranteed']).toContain(wl.qosClass);
    // the homeserver must not be BestEffort: that is the first process killed when the host is short of RAM
    expect(wl.qosClass, 'tuwunel is not BestEffort').not.toBe('BestEffort');
    const put = await api.put(`${BASE}/tuwunel/workloads/Deployment/tuwunel/resources`, { data: { containers: wl.containers } });
    expect(put.status(), 'unchanged write').toBe(200);
    const after = await put.json();
    expect(after.containers).toEqual(wl.containers);
    const bad = await api.put(`${BASE}/tuwunel/workloads/Deployment/tuwunel/resources`,
      { data: { containers: [{ container: 'tuwunel', memoryLimit: 'lots' }] } });
    expect(bad.status(), 'a non-quantity is refused').toBe(400);
    const pod = await api.put(`${BASE}/tuwunel/workloads/Pod/x/resources`, { data: { containers: wl.containers } });
    expect(pod.status(), 'only Deployments and StatefulSets').toBe(400);
    await api.dispose();
  });

  test('anonymous is 401 and a plain user is 403 on every Argo endpoint', async ({ baseURL }) => {
    const anon = await request.newContext({ baseURL, ignoreHTTPSErrors: true });
    for (const ep of [BASE, `${BASE}/tuwunel`, `${BASE}/tuwunel/workloads`]) {
      expect((await anon.get(ep)).status(), `anon GET ${ep}`).toBe(401);
    }
    await anon.dispose();
    const user = await request.newContext({ baseURL, ignoreHTTPSErrors: true });
    await loginAs(user, 'e2e-user');
    for (const ep of [BASE, `${BASE}/tuwunel`, `${BASE}/tuwunel/workloads`]) {
      expect((await user.get(ep)).status(), `user GET ${ep}`).toBe(403);
    }
    expect((await user.post(`${BASE}/tuwunel/sync`, { data: { confirm: 'tuwunel' } })).status()).toBe(403);
    expect((await user.put(`${BASE}/tuwunel/workloads/Deployment/tuwunel/resources`, { data: { containers: [{ container: 'tuwunel' }] } })).status()).toBe(403);
    await user.dispose();
  });
});
