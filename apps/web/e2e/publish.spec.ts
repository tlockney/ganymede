// Publish as Web Page (#563): the toolbar opens the sheet, and the page
// comes from the server's HTML export with its redactions. A server that
// ignores the options (Ganymede 0.10.0 and older) is refused, so asking
// for hidden code never shares it.
import { copyFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { FIXTURE, GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import { openNotebook, openWithToken, removeFromServer, toolbarMenu } from './helpers';

test('publishes the open notebook as one web page', async ({ page }) => {
  // Whether the server under test takes the options: its page names the mode.
  const probe = await fetch(
    `${GANYMEDE_URL}/nbconvert/html/${encodeURIComponent(FIXTURE)}?code=hidden&token=${TOKEN}`,
  );
  const takesOptions = (await probe.text()).includes(
    '<meta name="ganymede-code" content="hidden">',
  );

  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  await toolbarMenu(page, 'Share', 'Publish as Web Page…');
  const sheet = page.getByRole('dialog', { name: `Publish ${FIXTURE}` });
  await expect(sheet).toBeVisible();
  await sheet.getByRole('combobox').selectOption('hidden');
  await sheet.getByRole('textbox', { name: /Byline/ }).fill('For the e2e run');

  if (!takesOptions) {
    let downloaded = false;
    page.on('download', () => (downloaded = true));
    await sheet.getByRole('button', { name: 'Publish' }).click();
    await expect(sheet.getByText(/needs a newer Ganymede/)).toBeVisible();
    expect(downloaded).toBe(false);
    return;
  }

  const [download] = await Promise.all([
    page.waitForEvent('download'),
    sheet.getByRole('button', { name: 'Publish' }).click(),
  ]);
  await expect(sheet).toBeHidden();
  expect(download.suggestedFilename()).toBe(FIXTURE.replace(/\.ipynb$/, '.html'));
  const html = readFileSync(await download.path(), 'utf8');
  expect(html).toContain('<meta name="ganymede-code" content="hidden">');
  expect(html).toContain('For the e2e run');
  expect(html).not.toContain('<details class="code"');
  expect(html).not.toContain('id="notebook"');
  expect(html).not.toContain(TOKEN);
  expect(html).not.toContain(ROOT_DIR);
});

/** Whether the server under test takes the publish options (0.11.0 and newer). */
async function serverTakesOptions() {
  const probe = await fetch(
    `${GANYMEDE_URL}/nbconvert/html/${encodeURIComponent(FIXTURE)}?code=hidden&token=${TOKEN}`,
  );
  return (await probe.text()).includes('<meta name="ganymede-code" content="hidden">');
}

test.describe('the saved page', () => {
  const COPY = 'Publish copy.ipynb';
  test.afterEach(() => removeFromServer(COPY));

  test('publishing saves unsaved edits first, and the page shows them and its Download notebook button saves an .ipynb', async ({
    page,
    browser,
  }, testInfo) => {
    test.skip(!(await serverTakesOptions()), 'the server ignores the publish options');
    copyFileSync(join(ROOT_DIR, FIXTURE), join(ROOT_DIR, COPY));
    await openWithToken(page);
    await openNotebook(page, COPY);
    const marker = `Unsaved edit ${Date.now()}`;
    await page.locator('.jp-CodeCell .cm-content').first().click();
    await page.keyboard.press('ControlOrMeta+End');
    await page.keyboard.type(`\n// ${marker}`);
    // Not on disk yet.
    expect(readFileSync(join(ROOT_DIR, COPY), 'utf8')).not.toContain(marker);

    await toolbarMenu(page, 'Share', 'Publish as Web Page…');
    const sheet = page.getByRole('dialog', { name: `Publish ${COPY}` });
    await sheet.getByRole('combobox').selectOption('shown');
    await sheet.getByRole('textbox', { name: /Byline/ }).fill('Saved page byline');
    await expect(sheet.getByRole('checkbox', { name: 'Download notebook button' })).toBeChecked();
    const [download] = await Promise.all([
      page.waitForEvent('download'),
      sheet.getByRole('button', { name: 'Publish' }).click(),
    ]);
    // Saved as a .html file, so the browser shows it as a page.
    const path = testInfo.outputPath('saved-page.html');
    await download.saveAs(path);
    const html = readFileSync(path, 'utf8');
    expect(html).toContain(marker);
    expect(html).toContain('Saved page byline');
    // The publish saved the notebook first.
    expect(readFileSync(join(ROOT_DIR, COPY), 'utf8')).toContain(marker);

    // Open the saved page as a file, as Safari does, and press its button.
    const reader = await (await browser.newContext({ acceptDownloads: true })).newPage();
    await reader.goto(`file://${path}`);
    await expect(reader.getByText('Saved page byline')).toBeVisible();
    const [notebook] = await Promise.all([
      reader.waitForEvent('download'),
      reader.getByRole('button', { name: /Download notebook/i }).click(),
    ]);
    expect(notebook.suggestedFilename()).toMatch(/\.ipynb$/);
    const parsed = JSON.parse(readFileSync(await notebook.path(), 'utf8')) as {
      nbformat: number;
      cells: { source: string | string[] }[];
    };
    expect(parsed.nbformat).toBe(4);
    expect(parsed.cells.length).toBeGreaterThan(0);
    expect(JSON.stringify(parsed.cells)).toContain(marker);
  });
});
