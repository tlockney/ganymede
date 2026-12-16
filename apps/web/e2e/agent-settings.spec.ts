// Settings > Agent with the OpenAI-compatible server provider: a blank
// Model and Server, a key that is asked for, and Test against a server that
// answers chat/completions. The server is a stand-in answered through
// `context.route`, so the test needs no network.
import { expect, test } from '@playwright/test';
import { openWithToken, toolbarMenu } from './helpers';

const BASE = 'https://mock-llm.example.test/v1';

test('the OpenAI-compatible server provider asks for a model, a server and a key, and Test succeeds', async ({
  page,
}) => {
  const seen: { auth: string | undefined; model: string | undefined }[] = [];
  await page.context().route(`${BASE}/**`, async route => {
    const request = route.request();
    const cors = {
      'access-control-allow-origin': '*',
      'access-control-allow-headers': '*',
      'access-control-allow-methods': 'POST, OPTIONS',
    };
    if (request.method() === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
    const body = request.postDataJSON() as { model?: string };
    seen.push({ auth: request.headers()['authorization'], model: body.model });
    const chunk = (delta: object, finish: string | null = null) =>
      `data: ${JSON.stringify({
        id: 'c1',
        object: 'chat.completion.chunk',
        created: 1,
        model: body.model,
        choices: [{ index: 0, delta, finish_reason: finish }],
      })}\n\n`;
    return route.fulfill({
      status: 200,
      headers: { ...cors, 'content-type': 'text/event-stream' },
      body: chunk({ role: 'assistant', content: 'OK' }) + chunk({}, 'stop') + 'data: [DONE]\n\n',
    });
  });

  await openWithToken(page);
  await toolbarMenu(page, 'More', 'Command Palette…');
  const palette = page.getByRole('dialog', { name: 'Command palette' });
  await palette.getByRole('combobox', { name: 'Command' }).fill('settings');
  await palette.getByRole('option', { name: /^Settings…/ }).click();
  const sheet = page.getByRole('dialog', { name: 'Settings' });
  await sheet.getByRole('checkbox', { name: 'Turn on the agent' }).check();
  await sheet
    .getByRole('combobox', { name: 'Provider' })
    .selectOption({ label: 'OpenAI-compatible server' });

  const model = sheet.getByRole('combobox', { name: 'Model' });
  const server = sheet.getByRole('textbox', { name: 'Server' });
  const key = sheet.getByPlaceholder('OpenAI-compatible server API key');
  await expect(model).toHaveValue('');
  await expect(model).toHaveAttribute('placeholder', /^e\.g\. /);
  await expect(server).toHaveValue('');
  await expect(server).not.toHaveValue(/11434/);
  await expect(key).toBeVisible();
  await expect(model).toHaveJSProperty('required', true);
  await expect(server).toHaveJSProperty('required', true);

  await model.fill('vendor/some-model');
  await server.fill(BASE);
  await key.fill('sk-test-123');
  await sheet.getByRole('button', { name: 'Test' }).click();
  await expect(sheet.getByRole('status').filter({ hasText: /answered/ })).toBeVisible({
    timeout: 60_000,
  });
  expect(seen.length).toBeGreaterThan(0);
  expect(seen[0]).toEqual({ auth: 'Bearer sk-test-123', model: 'vendor/some-model' });
});
