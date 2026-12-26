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

const lines = (...code: string[]) => code.join('\n');

const interruptButton = (page: Page) =>
  page.locator('.toolbar').getByRole('button', { name: 'Interrupt', exact: true });

/** Runs `code` as cell `index`, and clicks Interrupt once it has printed "waiting". */
async function interruptWaiting(page: Page, code: string, index: number) {
  const cell = await runCell(page, code, index);
  await expect(output(cell, 'waiting')).toBeVisible({ timeout: 120_000 });
  await page.waitForTimeout(1_000);
  await interruptButton(page).click();
  // Well before any of these cells would end by itself. The cell's own error:
  // a background task that took the signal also logs an "Unhandled" one.
  const error = output(cell, 'KeyboardInterrupt').filter({ hasNotText: 'Unhandled' });
  await expect(error).toBeVisible({ timeout: 10_000 });
  await waitForIdle(page, 30_000);
  return cell;
}

/** The next cell runs: the interrupted one has really ended. */
async function runsOn(page: Page, index: number) {
  const cell = await runCell(page, '"after", 6 * 7', index);
  await expect(output(cell, "('after', 42)")).toBeVisible({ timeout: 30_000 });
}

// `time.sleep` and `run_sync` suspend the Python stack (JSPI), so the Worker
// is free to get the interrupt while the cell is not at an `await`.
test('an interrupt ends a cell that waits without an await', async ({ page }) => {
  test.setTimeout(240_000);
  await openPyodide(page);
  const cells = [
    lines(
      'import time',
      'print("waiting")',
      'for i in range(60):',
      '    time.sleep(1)',
      'print("ran to the", "end")',
    ),
    lines('import time', 'print("waiting")', 'time.sleep(60)'),
    lines(
      'import asyncio',
      'from pyodide.ffi import run_sync',
      'print("waiting")',
      'run_sync(asyncio.sleep(60))',
    ),
    // The wait is in a task the cell awaits, not in the cell's own.
    lines(
      'import asyncio, time',
      'async def nap():',
      '    print("waiting")',
      '    for i in range(60):',
      '        time.sleep(1)',
      'await asyncio.gather(nap())',
    ),
    lines(
      'import asyncio, time',
      'async def nap():',
      '    print("waiting")',
      '    for i in range(60):',
      '        time.sleep(1)',
      'asyncio.run(nap())',
    ),
  ];
  let index = 0;
  for (const code of cells) {
    const cell = await interruptWaiting(page, code, index++);
    await expect(output(cell, 'ran to the end')).toHaveCount(0);
    await runsOn(page, index++);
  }
});

// The signal reaches whatever Python runs first, here a task beside the cell.
test('an interrupt taken by a background task still ends the awaiting cell', async ({ page }) => {
  test.setTimeout(240_000);
  await openPyodide(page);
  const code = lines(
    'import asyncio',
    'async def tick():',
    '    while True:',
    '        sum(range(3_000_000))',
    '        await asyncio.sleep(0)',
    'ticker = asyncio.create_task(tick())',
    'print("waiting")',
    'await asyncio.sleep(60)',
  );
  await interruptWaiting(page, code, 0);
  const stop = await runCell(page, 'ticker.cancel()\n"stopped"', 1);
  await expect(output(stop, "'stopped'")).toBeVisible({ timeout: 30_000 });
});

// A cell that catches its own KeyboardInterrupt goes on, and may await.
test('a cell that catches the interrupt is not cancelled as well', async ({ page }) => {
  test.setTimeout(240_000);
  await openPyodide(page);
  const code = lines(
    'import asyncio',
    'print("waiting")',
    'try:',
    '    while True:',
    '        pass',
    'except KeyboardInterrupt:',
    '    await asyncio.sleep(2)',
    '    print("cleaned", "up")',
  );
  const cell = await runCell(page, code, 0);
  await expect(output(cell, 'waiting')).toBeVisible({ timeout: 120_000 });
  await page.waitForTimeout(1_000);
  await interruptButton(page).click();
  await expect(output(cell, 'cleaned up')).toBeVisible({ timeout: 30_000 });
});

// The packages a cell imports load before IPython runs it, so the cancel there
// is not one IPython reports.
test('an interrupt ends a cell waiting for a package it imports', async ({ page }) => {
  test.setTimeout(240_000);
  let asked = false;
  // Never answered.
  await page.context().route('**/pyodide/**/numpy-*.whl', () => {
    asked = true;
  });
  await openPyodide(page);
  const cell = await runCell(page, 'import numpy', 0);
  await expect.poll(() => asked, { timeout: 120_000 }).toBe(true);
  await interruptButton(page).click();
  await expect(output(cell, 'KeyboardInterrupt')).toBeVisible({ timeout: 10_000 });
  await waitForIdle(page, 30_000);
  await runsOn(page, 1);
});

// Without `SharedArrayBuffer` the kernel runs in the Comlink Worker (#1311),
// where an interrupt restarts it, as before.
test('a running cell gets a comm reply in the Comlink worker too', async ({ page }) => {
  test.setTimeout(240_000);
  await page.addInitScript('delete globalThis.SharedArrayBuffer;');
  await openPyodide(page);
  await answerRunningCell(page);
});
