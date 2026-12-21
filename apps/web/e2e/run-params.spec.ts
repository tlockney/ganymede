// Run with Parameters (#582): the server runs the notebook in a kernel of
// its own with the parameters, and the sheet shows the named results.
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import { openNotebook, openWithToken, removeFromServer, screenshot, toolbarMenu } from './helpers';

const FILE = 'Greeting.ipynb';

test.afterEach(() => removeFromServer(FILE));

test('runs the notebook with parameters and shows its results', async ({ page }, testInfo) => {
  writeFileSync(
    join(ROOT_DIR, FILE),
    JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: {
        kernelspec: {
          name: 'cdp-node',
          display_name: 'TypeScript (cdp-kernel, node)',
          language: 'typescript',
        },
      },
      cells: [
        {
          cell_type: 'code',
          id: 'a',
          metadata: {},
          outputs: [],
          execution_count: null,
          source:
            'const { name = "world" } = jupyter.params as { name?: string };\n' +
            'jupyter.result("greeting", `hello, ${name}`);',
        },
      ],
    }),
  );
  await openWithToken(page);
  await openNotebook(page, FILE);
  await toolbarMenu(page, 'More', 'Command Palette…');
  const palette = page.getByRole('dialog', { name: 'Command palette' });
  await palette.getByRole('combobox', { name: 'Command' }).fill('run with');
  await palette.getByRole('option', { name: /Run with Parameters/ }).click();

  const sheet = page.getByRole('dialog', { name: `Run ${FILE} with Parameters` });
  await sheet.getByRole('textbox', { name: /Parameters/ }).fill('{"name": "Io"}');
  await sheet.getByRole('button', { name: 'Run' }).click();
  await expect(sheet.getByText('The run finished.')).toBeVisible({ timeout: 60_000 });
  await expect(sheet.locator('.run-results')).toContainText('greeting');
  await expect(sheet.locator('.run-results')).toContainText('"hello, Io"');
  await screenshot(page, testInfo, 'run-params');
  // The open notebook didn't run.
  await expect(page.locator('.jp-OutputArea-output')).toHaveCount(0);
  await sheet.getByRole('button', { name: 'Done' }).click();
  await expect(sheet).toBeHidden();
});

const kernelIds = async (): Promise<string[]> => {
  const res = await fetch(`${GANYMEDE_URL}/api/kernels?token=${TOKEN}`);
  return ((await res.json()) as { id: string }[]).map(k => k.id);
};

test('Stop during a long run closes the sheet and the run’s kernel goes away', async ({ page }) => {
  writeFileSync(
    join(ROOT_DIR, FILE),
    JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: {
        kernelspec: {
          name: 'cdp-node',
          display_name: 'TypeScript (cdp-kernel, node)',
          language: 'typescript',
        },
      },
      cells: [
        {
          cell_type: 'code',
          id: 'a',
          metadata: {},
          outputs: [],
          execution_count: null,
          source: 'await new Promise(resolve => setTimeout(resolve, 120_000));',
        },
      ],
    }),
  );
  await openWithToken(page);
  await openNotebook(page, FILE);
  const before = new Set(await kernelIds());
  await toolbarMenu(page, 'More run actions', 'Run with Parameters…');
  const sheet = page.getByRole('dialog', { name: `Run ${FILE} with Parameters` });
  await sheet.getByRole('button', { name: 'Run', exact: true }).click();
  await expect(sheet.getByText('Running…')).toBeVisible();
  // The run's own kernel starts and stays while the cell sleeps.
  let runKernel = '';
  await expect
    .poll(async () => {
      runKernel = (await kernelIds()).find(id => !before.has(id)) ?? '';
      return runKernel;
    })
    .not.toBe('');
  await sheet.getByRole('button', { name: 'Stop' }).click();
  await expect(sheet).toBeHidden();
  await expect.poll(async () => (await kernelIds()).includes(runKernel)).toBe(false);
});
