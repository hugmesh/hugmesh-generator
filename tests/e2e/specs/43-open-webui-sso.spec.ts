import { test, expect } from '@playwright/test';
import { onboard } from './helpers';
import { loginPassword } from './rbac-roles';

// ─────────────────────────────────────────────────
// 43 — OPEN WEBUI SIGN-IN: a member reaches the assistant's chat app through the mesh's own sign-in.
//
// Needs the stack's `open-webui` and `edge-ai-ollama` profiles, the assistant SSO switched on in user-bff, and the
// inert owner account seeded (tests/stack/open-webui-seed-admin.sh). The app listens on loopback only, so the tests
// SKIP unless OPEN_WEBUI_URL (default http://127.0.0.1:3010) answers. Asserts the sign-in and the role mapping, never
// what a model says.
// ─────────────────────────────────────────────────

// The signup probe below must be REFUSED, so this address is deliberately never provisioned.
export const NEVER_SEEDED_PERSONAS: readonly string[] = ['x@members.invalid'];

const APP = process.env.OPEN_WEBUI_URL || 'http://127.0.0.1:3010';

async function appUp(request: import('@playwright/test').APIRequestContext): Promise<boolean> {
  try { return (await request.get(`${APP}/health`, { timeout: 5000 })).ok(); } catch { return false; }
}

test.describe('43 — Open WebUI sign-in through the platform provider', () => {
  test('the app offers only the platform sign-in: no password field, no sign-up', async ({ page, request }) => {
    test.skip(!(await appUp(request)), 'open-webui profile is not running');
    const cfg = await (await request.get(`${APP}/api/config`)).json();
    expect(cfg.features.enable_login_form).toBe(false);
    expect(cfg.features.enable_signup).toBe(false);
    expect(Object.keys(cfg.oauth.providers)).toEqual(['oidc']);
    const refused = await request.post(`${APP}/api/v1/auths/signup`, { data: { name: 'x', email: 'x@members.invalid', password: 'Zq9-never-created-aaaa' } });
    expect(refused.status()).toBe(403);
  });

  test('an anonymous visitor is told to sign in to the site first', async ({ page, request }) => {
    test.skip(!(await appUp(request)), 'open-webui profile is not running');
    await page.goto(`${APP}/auth`);
    const start = page.getByText('Get started');
    if (await start.count()) await start.first().click();
    await page.getByRole('button', { name: /mesh account/i }).first().click();
    await expect(page.getByRole('heading', { name: 'Sign in to the site first' })).toBeVisible({ timeout: 20_000 });
  });

  test('a plain member signs in as a plain user and cannot administer the app', async ({ page, request }) => {
    test.setTimeout(120_000);
    test.skip(!(await appUp(request)), 'open-webui profile is not running');
    await onboard(page, 'e2e-user', loginPassword());
    await page.goto(`${APP}/auth`);
    const start = page.getByText('Get started');
    if (await start.count()) await start.first().click();
    await page.getByRole('button', { name: /mesh account/i }).first().click();
    await page.waitForURL(`${APP}/`, { timeout: 30_000 });
    const me = await (await page.request.get(`${APP}/api/v1/auths/`)).json();
    expect(me.role).toBe('user');
    expect(me.email).toMatch(/@/);
  });
});
