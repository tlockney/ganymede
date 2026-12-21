// Go to definition and rename (#676) are cdp-kernel's, over its language
// comm. On a kernel without that comm (#1202), here the in-browser Python
// (Pyodide), F12, F2 and Cmd-click (Ctrl-click elsewhere) do nothing of
// their own: no jump, no rename input, and the click still adds a cursor,
// as CodeMirror does. The kernel with the comm is webkit-typescript.spec.ts.
import { expect, test, type Page } from '@playwright/test';
import { statusLine, useThisBrowser, waitForIdle, waitForReady } from './helpers';

test.use({ serviceWorkers: 'allow' });

/** The text of each code cell, in order. */
const cellTexts = (page: Page) =>
  page.locator('.jp-CodeCell .cm-content').evaluateAll(cells => cells.map(c => c.textContent));

test('F12, F2 and Cmd-click do nothing unusual on a kernel without the language comm', async ({
  page,
}) => {
  test.setTimeout(240_000);
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });

  // `moon` defined in the first cell, used in the second; both run, so the
  // kernel is up and has had its chance to open the comm.
  const cells = page.locator('.jp-CodeCell');
  for (const [i, code] of ['moon = "Io"', 'moon.upper()'].entries()) {
    await cells.nth(i).locator('.cm-content').click();
    await page.keyboard.insertText(code);
    await page.keyboard.press('Shift+Enter');
  }
  await expect(cells.nth(1).locator('.jp-OutputArea-output')).toContainText('IO', {
    timeout: 180_000,
  });
  await waitForIdle(page, 60_000);
  const before = await cellTexts(page);

  // The cursor on `moon` in the second cell.
  const second = cells.nth(1).locator('.cm-content');
  const word = second.getByText('moon.upper()');
  const box = (await word.boundingBox())!;
  const onMoon = { x: box.x + 6, y: box.y + box.height / 2 };
  await page.mouse.click(onMoon.x, onMoon.y);
  await expect(second).toBeFocused();

  // F12: no jump to the first cell.
  await page.keyboard.press('F12');
  await page.waitForTimeout(500);
  await expect(second).toBeFocused();
  await expect(cells.nth(1)).toHaveClass(/jp-mod-active/);

  // F2: no rename input, no notice, nothing renamed.
  await page.keyboard.press('F2');
  await page.waitForTimeout(500);
  await expect(page.locator('.rename-prompt')).toHaveCount(0);
  await expect(page.getByText(/Rename isn’t available|Can’t rename/)).toHaveCount(0);
  expect(await cellTexts(page)).toEqual(before);

  // Cmd-click (Ctrl-click off a Mac) past the end of `upper()`: a second cursor.
  await word.click({
    position: { x: box.width - 2, y: box.height / 2 },
    modifiers: ['ControlOrMeta'],
  });
  await expect(second).toBeFocused();
  await expect(cells.nth(1).locator('.cm-cursor')).toHaveCount(2);
  expect(await cellTexts(page)).toEqual(before);
});
