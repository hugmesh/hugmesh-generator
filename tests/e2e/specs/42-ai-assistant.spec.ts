import { test, expect } from '@playwright/test';
import { onboard } from './helpers';
import { loginPassword } from './rbac-roles';

// ─────────────────────────────────────────────────
// 42 — AI ASSISTANT: a member can prompt the mesh's own model from the web UI.
//
// Needs the stack's `edge-ai-ollama` profile (the Ollama server) AND at least one chat model in
// its store. Without them the gateway answers 404/502/503 for /v1/models; the tests then SKIP
// (an optional service that is off is not a failure). Replies are model output, so the test asserts
// that a non-empty reply arrives and finishes, never what it says.
// ─────────────────────────────────────────────────

test.describe('42 — AI assistant (member floor, web UI)', () => {
  test('an anonymous caller cannot use the inference API', async ({ request }) => {
    const r = await request.get('/v1/models');
    expect([401, 403, 404]).toContain(r.status());
  });

  test('a member opens Assistant from the account home and gets a streamed reply', async ({ page }) => {
    test.setTimeout(240_000);
    await onboard(page, 'e2e-user', loginPassword());
    const models = await page.request.get('/v1/models');
    test.skip([404, 502, 503].includes(models.status()), 'edge-ai-ollama profile is not running');
    expect(models.status()).toBe(200);

    await page.goto('/user');
    await page.getByTestId('account-link-assistant').click();
    await expect(page.getByRole('heading', { name: 'Assistant' })).toBeVisible();
    const noChatModel = page.getByTestId('ai-unavailable');
    test.skip(await noChatModel.isVisible().catch(() => false), 'no chat model is installed');

    // Pick the model explicitly: the page lists them in server order, and the first can be a large
    // or reasoning model that takes minutes to say anything. E2E_AI_MODEL overrides the default.
    const options = await page.locator('#ai-model option').allTextContents();
    const wanted = process.env.E2E_AI_MODEL || 'llama3.1:8b';
    await page.getByTestId('ai-model').selectOption(options.includes(wanted) ? wanted : options[0]);

    await page.getByTestId('ai-prompt').fill('Reply with one short word.');
    await page.getByTestId('ai-send').click();
    const reply = page.locator('[data-role="assistant"] .text').last();
    await expect(reply).not.toHaveText('', { timeout: 180_000 });
    await expect(page.getByTestId('ai-send')).toBeEnabled({ timeout: 180_000 });
    await expect(page.getByTestId('ai-status')).toContainText('Reply finished');
  });
});
