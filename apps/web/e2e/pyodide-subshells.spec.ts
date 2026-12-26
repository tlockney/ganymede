// Kernel subshells for the in-browser Pyodide kernel (#1277), against real
// Pyodide: a comm message from the page reaches a cell that is awaiting it
// while the cell still runs, and an interrupt ends such a cell. The comm here
// is an ipywidgets button's; kernel-host-subshells.spec.ts has the host API.
import { expect, test, type Locator, type Page } from '@playwright/test';
import { statusLine, useThisBrowser, waitForIdle, waitForReady } from './helpers';

test.use({ serviceWorkers: 'allow' });

async function runCell(page: Page, code: string, index: number): Promise<Locator> {
  const cell = page.locator('.jp-CodeCell').nth(index);
  await expect(cell).toBeVisible({ timeout: 30_000 });
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
  return cell;
}

/** Displays a button and awaits its click: a comm message the running cell needs. */
const awaitClick = (label: string) =>
  [
    'import asyncio',
    'import ipywidgets as widgets',
    'from IPython.display import display',
    'clicked = asyncio.get_running_loop().create_future()',
    `button = widgets.Button(description="${label}")`,
    'def on_click(_):',
    '    print("handler ran")',
    '    if button.description == "Again":',
    '        clicked.set_result("pong")',
    '    button.description = "Again"',
    'button.on_click(on_click)',
    'display(button)',
    'print("waiting")',
    'answer = await clicked',
    'print("got", answer)',
    'answer.upper()',
  ].join('\n');

const output = (cell: Locator, text: string) =>
  cell.locator('.jp-OutputArea-output').filter({ hasText: text });

async function openPyodide(page: Page) {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });
}

/** The first cell: a click reaches it mid-run, and its output stays its own. */
async function answerRunningCell(page: Page) {
  const first = await runCell(page, awaitClick('Answer'), 0);
  await expect(output(first, 'waiting')).toBeVisible({ timeout: 120_000 });
  await first.getByRole('button', { name: 'Answer' }).click();
  // Handled while the cell waits on: the kernel still counts as running it.
  await expect(first.getByRole('button', { name: 'Again' })).toBeVisible({ timeout: 30_000 });
  await page.waitForTimeout(1_000);
  await expect(statusLine(page)).toHaveAccessibleName(/Running/);
  await first.getByRole('button', { name: 'Again' }).click();
  // Printed and returned after the `await`, so under the cell's own header.
  await expect(output(first, 'got pong')).toBeVisible({ timeout: 30_000 });
  await expect(output(first, "'PONG'")).toBeVisible();
  // The handler's own print carries the comm message's header, not the cell's.
  await expect(output(first, 'handler ran')).toHaveCount(0);
  await waitForIdle(page, 30_000);
}

test('a running cell gets a comm reply, keeps its output, and can be interrupted', async ({
  page,
}) => {
  test.setTimeout(240_000);
  await openPyodide(page);
  await answerRunningCell(page);

  const second = await runCell(page, awaitClick('Never'), 1);
  await expect(output(second, 'waiting')).toBeVisible({ timeout: 30_000 });
  await page.locator('.toolbar').getByRole('button', { name: 'Interrupt', exact: true }).click();
  await expect(output(second, 'KeyboardInterrupt')).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);

  // A reply after the interrupt finds nothing waiting and breaks nothing.
  await second.getByRole('button', { name: 'Never' }).click();
  await second.getByRole('button', { name: 'Again' }).click();
  const third = await runCell(page, '"alive", answer, clicked.cancelled()', 2);
  await expect(output(third, "('alive', 'pong', True)")).toBeVisible({ timeout: 30_000 });
});

// Without `SharedArrayBuffer` the kernel runs in the Comlink Worker (#1311),
// where an interrupt restarts it, as before.
test('a running cell gets a comm reply in the Comlink worker too', async ({ page }) => {
  test.setTimeout(240_000);
  await page.addInitScript('delete globalThis.SharedArrayBuffer;');
  await openPyodide(page);
  await answerRunningCell(page);
});
