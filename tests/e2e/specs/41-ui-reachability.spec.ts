import { test, expect } from '@playwright/test';
import { onboard } from './helpers';
import { loginPassword } from './rbac-roles';

// ─────────────────────────────────────────────────
// 41 — UI REACHABILITY: every page a person can use has a link they can find.
//
// Why (operator, 2026-12-03, hugmesh-generator#1255): "make sure we haven't hidden any other web
// UIs so far away they're not part of the web UI practically anymore". The audit found routed,
// working pages that no link reached: the ten account pages, the Mastodon/Akkoma sections, and
// several admin pages. Each page had its own passing tests, so nothing was red. This spec pins the
// links, per identity, so a page cannot be orphaned again without a red test.
//
// Asserts LINKS, not page contents: the question is "can a person find it", which is the one
// per-page tests cannot answer.
// ─────────────────────────────────────────────────

const MASTODON_SECTIONS = ['home', 'local', 'public', 'explore', 'search', 'notifications', 'direct',
  'favourites', 'bookmarks', 'lists'];

const ACCOUNT_PAGES = ['profile', 'notifications', 'notification-preferences', 'preferences', 'cards',
  'blocks', 'self-silence', 'recommend-instance-block', 'sessions', 'connected-apps', 'assistant'];

test.describe('41 — UI reachability (a page that exists must be linked)', () => {
  test('a Mastodon member sees every Mastodon section as a link', async ({ page }) => {
    await onboard(page, 'e2e-mastodon', loginPassword());
    await page.goto('/social/mastodon');
    const nav = page.getByRole('navigation', { name: 'Mastodon sections' });
    await expect(nav, 'the Mastodon section nav renders').toBeVisible({ timeout: 30_000 });
    for (const s of MASTODON_SECTIONS) {
      await expect(nav.getByTestId(`mnav-${s}`), `section '${s}' is linked`).toBeVisible();
    }
  });

  test('every Mastodon section keeps the nav (navigating does not strand the member)', async ({ page }) => {
    await onboard(page, 'e2e-mastodon', loginPassword());
    for (const s of ['local', 'public', 'explore', 'notifications', 'lists']) {
      await page.goto(`/social/mastodon/${s}`);
      await expect(page.getByRole('navigation', { name: 'Mastodon sections' }), `nav on /${s}`)
        .toBeVisible({ timeout: 30_000 });
    }
  });

  test('a plain member sees every account page linked from /user', async ({ page }) => {
    await onboard(page, 'e2e-user', loginPassword());
    await page.goto('/user');
    const nav = page.getByTestId('home-account-nav');
    await expect(nav, 'the account section renders').toBeVisible({ timeout: 30_000 });
    for (const p of ACCOUNT_PAGES) {
      await expect(nav.getByTestId(`account-link-${p}`), `account page '${p}' is linked`).toBeVisible();
    }
  });

  test('the account links work: Profile opens the profile page', async ({ page }) => {
    await onboard(page, 'e2e-user', loginPassword());
    await page.goto('/user');
    await page.getByTestId('account-link-profile').click();
    await expect(page).toHaveURL(/\/user\/profile$/);
  });

  test('an admin finds the admin pages that used to be URL-only in the admin sub-menu', async ({ page }) => {
    await onboard(page, 'e2e-admin', loginPassword());
    await page.goto('/admin');
    const sub = page.getByLabel('Admin sections');
    await expect(sub, 'the admin sub-menu renders').toBeVisible({ timeout: 30_000 });
    for (const id of ['subnav-admin-backing-services', 'subnav-admin-member-defaults',
      'subnav-admin-oidc-providers', 'subnav-admin-mesh-tokens', 'subnav-admin-extension-pools']) {
      await expect(sub.getByTestId(id), id).toBeVisible();
    }
  });

  test('a plain member is NOT offered the admin sub-menu pages (links are not a way around roles)', async ({ page }) => {
    await onboard(page, 'e2e-user', loginPassword());
    await page.goto('/user');
    await expect(page.getByTestId('subnav-admin-backing-services')).toHaveCount(0);
    await expect(page.getByTestId('subnav-admin-member-defaults')).toHaveCount(0);
  });
});
