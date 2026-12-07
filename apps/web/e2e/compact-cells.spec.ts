// The compact touch cell layout (#813) at 390px: the active cell's count,
// type and options sit in a line above it, there is one Add cell control, a
// long line doesn't push the page sideways, Wrap Code wraps it, and outputs
// say what they are.
import { expect, type Page, test } from '@playwright/test';
import { outputs, useThisBrowser } from './helpers';

test.use({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });

async function newBrowserNotebook(page: Page) {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeAttached({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'New Notebook' }).last().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
}

/** Type into the first cell's editor and run it from the cell menu. */
async function runCell(page: Page, source: string) {
  await page.locator('.jp-Cell.jp-mod-active .cm-content').first().tap();
  await page.keyboard.insertText(source);
  await page.locator('.jp-Cell.jp-mod-active').getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitem', { name: 'Run', exact: true }).tap();
}

const pageOverflow = (page: Page) =>
  page.evaluate(() => {
    const el = document.scrollingElement!;
    return { scroll: el.scrollWidth, client: el.clientWidth };
  });

test('the meta line is above the active cell and the page never scrolls sideways', async ({
  page,
}) => {
  await newBrowserNotebook(page);
  const cell = page.locator('.jp-Cell.jp-mod-active');
  const meta = cell.locator('.gn-cell-meta');
  await expect(meta).toBeVisible();
  await expect(meta).toContainText('Code');
  const metaBox = (await meta.boundingBox())!;
  const editorBox = (await cell.locator('.jp-InputArea-editor').boundingBox())!;
  expect(metaBox.y + metaBox.height).toBeLessThanOrEqual(editorBox.y + 1);
  // No prompt column: the editor has the cell's width, less the page gutters.
  expect(editorBox.width).toBeGreaterThan(330);
  await expect(cell.locator('.jp-InputPrompt')).toBeHidden();
  // No room for the drag handle; only a wider touch window shows it.
  await expect(page.locator('.gn-cell-drag').first()).toBeHidden();
  // The line is short, and its button is a touch target.
  expect(metaBox.height).toBeLessThanOrEqual(48);
  const more = (await meta.getByRole('button', { name: 'Cell Actions' }).boundingBox())!;
  expect(more.width).toBeGreaterThanOrEqual(44);
  expect(more.height).toBeGreaterThanOrEqual(44);

  // One long line, no spaces: it scrolls inside the editor, not the page.
  await runCell(page, `const long = "${'abcdefghij'.repeat(120)}"; long.length`);
  await expect(outputs(page).filter({ hasText: '1200' })).toBeVisible({ timeout: 60_000 });
  const { scroll, client } = await pageOverflow(page);
  expect(scroll).toBeLessThanOrEqual(client);
  await expect(meta).toContainText('In [1]');

  // Chevron, text and "…" share one centered row.
  const mid = async (loc: ReturnType<Page['locator']>) => {
    const b = (await loc.boundingBox())!;
    return b.y + b.height / 2;
  };
  const textMid = await mid(meta.locator('.gn-meta-count'));
  expect(Math.abs((await mid(cell.locator('.gn-code-toggle'))) - textMid)).toBeLessThanOrEqual(3);
  const dots = await meta.getByRole('button', { name: 'Cell Actions' }).evaluate(b => {
    const range = document.createRange();
    range.selectNodeContents(b);
    const r = range.getBoundingClientRect();
    return r.y + r.height / 2;
  });
  // The ellipsis glyph's dots sit in the lower part of its box.
  expect(Math.abs(dots - textMid)).toBeLessThanOrEqual(8);
});

test('Wrap Code wraps a long line in the editor', async ({ page }) => {
  await newBrowserNotebook(page);
  const editor = page.locator('.jp-Cell.jp-mod-active .cm-content').first();
  await editor.tap();
  await page.keyboard.insertText(`const long = "${'abcdefghij '.repeat(40)}";`);
  const lineHeight = () =>
    editor
      .locator('.cm-line')
      .first()
      .evaluate(l => l.clientHeight);
  const unwrapped = await lineHeight();
  await page.getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitemcheckbox', { name: 'Wrap Code' }).tap();
  await expect(editor).toHaveClass(/cm-lineWrapping/);
  expect(await lineHeight()).toBeGreaterThan(unwrapped * 2);
  const { scroll, client } = await pageOverflow(page);
  expect(scroll).toBeLessThanOrEqual(client);
  // Turn it off again, so the next test starts as the first did.
  await page.getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitemcheckbox', { name: 'Wrap Code' }).tap();
  await expect(editor).not.toHaveClass(/cm-lineWrapping/);
});

test('one Add cell control, under the active cell and at the end', async ({ page }) => {
  await newBrowserNotebook(page);
  // The only cell is both the active one and the last: one control, and it
  // says where it adds.
  const add = page.getByRole('button', { name: 'Add Cell Below', exact: true });
  await expect(add).toHaveCount(1);
  await expect(page.getByRole('button', { name: 'Add Cell at End' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Add Code Cell' })).toBeHidden();
  await expect(page.getByRole('button', { name: 'Add Text Cell' })).toBeHidden();
  await add.tap();
  await expect(page.locator('.jp-Cell')).toHaveCount(2);
  // The new cell is active and the last: exactly one control shows.
  await expect(page.locator('.jp-Cell.jp-mod-active')).toHaveClass(/gn-last-cell/);
  await expect(add.locator('visible=true')).toHaveCount(1);
  // The cell menu has the moves.
  await page.locator('.jp-Cell.jp-mod-active').getByRole('button', { name: 'Cell Actions' }).tap();
  await expect(page.getByRole('menuitem', { name: 'Move Up' })).toBeEnabled();
  await expect(page.getByRole('menuitem', { name: 'Move Down' })).toBeDisabled();
});

test('three cells show Add Cell Below under the active cell and Add Cell at End at the end', async ({
  page,
}) => {
  await newBrowserNotebook(page);
  const below = page.getByRole('button', { name: 'Add Cell Below', exact: true });
  await below.tap();
  await expect(page.locator('.jp-Cell')).toHaveCount(2);
  await below.tap();
  await expect(page.locator('.jp-Cell')).toHaveCount(3);
  // The first cell is the active one again.
  await page.locator('.jp-Cell').first().locator('.cm-content').tap();
  const cells = page.locator('.jp-Cell');
  await expect(cells.first()).toHaveClass(/jp-mod-active/);
  // Exactly two visible: under the active cell and under the last one; the
  // middle cell shows none.
  await expect(page.getByRole('button', { name: 'Add Cell Below', exact: true })).toHaveCount(1);
  await expect(page.getByRole('button', { name: 'Add Cell at End', exact: true })).toHaveCount(1);
  await expect(cells.nth(0).locator('.gn-add-cell')).toBeVisible();
  await expect(cells.nth(1).locator('.gn-add-cell')).toBeHidden();
  await expect(cells.nth(2).locator('.gn-add-cell')).toBeVisible();
  // They add where they say.
  await page.getByRole('button', { name: 'Add Cell at End', exact: true }).tap();
  await expect(page.locator('.jp-Cell')).toHaveCount(4);
  await expect(page.locator('.jp-Cell').last()).toHaveClass(/jp-mod-active/);
  await expect(page.locator('.jp-Cell').last()).toHaveClass(/gn-last-cell/);
});

test('a failing cell says Execution failed with the exception summary first', async ({ page }) => {
  await newBrowserNotebook(page);
  await runCell(page, `throw new Error("moons are late");`);
  const bar = page.locator('.gn-output-bar[data-kind="error"]');
  await expect(bar).toBeVisible({ timeout: 60_000 });
  await expect(bar.locator('.gn-output-label')).toHaveText('Execution failed');
  await expect(bar.locator('.gn-output-summary')).toHaveText('Error: moons are late');
  // Above the traceback, inside the same output.
  const barBox = (await bar.boundingBox())!;
  const pre = (await outputs(page).locator('pre').first().boundingBox())!;
  expect(barBox.y).toBeLessThanOrEqual(pre.y);
  await expect(page.locator('.jp-Cell.jp-mod-active .gn-cell-meta')).toBeVisible();
});

test('a long unbroken error value does not push the page sideways', async ({ page }) => {
  await newBrowserNotebook(page);
  // A 200-character path, with no space or break in it.
  const path = `/${'lava-tube/'.repeat(19)}entry.txt`;
  expect(path).toHaveLength(200);
  await runCell(page, `throw new Error("no such path: ${path}");`);
  const bar = page.locator('.gn-output-bar[data-kind="error"]');
  await expect(bar).toBeVisible({ timeout: 60_000 });
  await expect(bar.locator('.gn-output-summary')).toContainText('no such path:');
  // The summary wraps and the traceback scrolls in its own box; the page
  // doesn't scroll sideways for either.
  const { scroll, client } = await pageOverflow(page);
  expect(scroll).toBeLessThanOrEqual(client);
});

test('an interrupt on this browser says Execution stopped and Stopped', async ({ page }) => {
  await newBrowserNotebook(page);
  await runCell(page, 'while (true) {}');
  // The toolbar's Interrupt, not the running cell's own button.
  const interrupt = page
    .locator('.toolbar')
    .getByRole('button', { name: 'Interrupt', exact: true });
  await expect(interrupt).toBeEnabled({ timeout: 60_000 });
  await interrupt.tap();
  // cdp-kernel ends the cell with `Interrupted: Execution interrupted`,
  // which is a stop, not a failure.
  const bar = page.locator('.gn-output-bar[data-kind="stopped"]');
  await expect(bar).toBeVisible({ timeout: 60_000 });
  await expect(bar.locator('.gn-output-label')).toHaveText('Execution stopped');
  await expect(bar.locator('.gn-output-summary')).toHaveText('Interrupted: Execution interrupted');
  await expect(page.locator('.jp-Cell.jp-mod-active .gn-cell-meta .gn-meta-state')).toHaveText(
    'Stopped',
  );
});

test('a long log shows its tail, and View full log opens it', async ({ page }) => {
  await newBrowserNotebook(page);
  await runCell(page, 'for (let i = 0; i < 60; i++) console.log(`step ${i}`);');
  const button = page.getByRole('button', { name: 'View full log' });
  await expect(button).toBeVisible({ timeout: 60_000 });
  const out = page.locator('.jp-OutputArea-output.gn-log-tail');
  // The bar names what it holds.
  await expect(page.locator('.gn-output-bar .gn-output-label')).toHaveText('Log, 60 lines');
  // The bar is its own row above the text, and the tail starts at a whole line.
  const barBox = (await page.locator('.gn-output-bar').boundingBox())!;
  const pre = out.locator('pre');
  const preBox = (await pre.boundingBox())!;
  expect(barBox.y + barBox.height).toBeLessThanOrEqual(preBox.y + 1);
  // What is visible, not what the text says: the tail is at its end, on a
  // whole line, and the last line is in view.
  const tail = await pre.evaluate(p => {
    const line = parseFloat(getComputedStyle(p).lineHeight);
    return {
      fromEnd: Math.abs(p.scrollTop + p.clientHeight - p.scrollHeight),
      rest: p.scrollTop % line,
      line,
    };
  });
  expect(tail.fromEnd).toBeLessThanOrEqual(1);
  expect(tail.rest < 1 || tail.line - tail.rest < 1).toBe(true);
  const lastLine = await pre.evaluate(p => {
    const preBox = p.getBoundingClientRect();
    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const at = (node as Text).data.indexOf('step 59');
      if (at < 0) continue;
      const range = document.createRange();
      range.setStart(node, at);
      range.setEnd(node, at + 'step 59'.length);
      const line = range.getBoundingClientRect();
      return {
        top: line.top,
        bottom: line.bottom,
        preTop: preBox.top,
        preBottom: preBox.bottom,
      };
    }
    return null;
  });
  // The "step 59" line's rect is inside the `pre`'s: it is on screen.
  expect(lastLine).not.toBeNull();
  expect(lastLine!.top).toBeGreaterThanOrEqual(lastLine!.preTop - 1);
  expect(lastLine!.bottom).toBeLessThanOrEqual(lastLine!.preBottom + 1);
  const h = (await out.boundingBox())!.height;
  await button.tap();
  const full = page.locator('.jp-OutputArea-output.gn-log-full');
  await expect(full).toBeVisible();
  expect((await full.boundingBox())!.height).toBeGreaterThan(h * 2);
  await expect(page.getByRole('button', { name: 'Show last lines' })).toBeVisible();
  const { scroll, client } = await pageOverflow(page);
  expect(scroll).toBeLessThanOrEqual(client);

  // Show last lines goes back to the tail, at its end again (#1268).
  await page.getByRole('button', { name: 'Show last lines' }).tap();
  await expect(out).toBeVisible();
  await expect
    .poll(() => pre.evaluate(p => Math.abs(p.scrollTop + p.clientHeight - p.scrollHeight)))
    .toBeLessThanOrEqual(1);
  await expect(page.getByRole('button', { name: 'View full log' })).toBeVisible();
});

test('tapping View full log leaves the active cell and the editor alone', async ({ page }) => {
  await newBrowserNotebook(page);
  // The log goes in a second cell, so its toggle is not in the active one's.
  await page.getByRole('button', { name: 'Add Cell Below', exact: true }).tap();
  const cells = page.locator('.jp-Cell');
  await expect(cells).toHaveCount(2);
  await runCell(page, 'for (let i = 0; i < 60; i++) console.log(`step ${i}`);');
  await expect(page.getByRole('button', { name: 'View full log' })).toBeVisible({
    timeout: 60_000,
  });
  // The first cell, made the active one by a tap on its code.
  await cells.nth(0).locator('.cm-content').tap();
  await expect(cells.nth(0)).toHaveClass(/jp-mod-active/);
  // The toggle is in the second cell's output; a tap on it opens the log
  // without the notebook taking the tap as one on the cell.
  await page.getByRole('button', { name: 'View full log' }).tap();
  await expect(page.locator('.jp-OutputArea-output.gn-log-full')).toBeVisible();
  await expect(cells.nth(0)).toHaveClass(/jp-mod-active/);
  await expect(cells.nth(1)).not.toHaveClass(/jp-mod-active/);
  const editorFocused = await page.evaluate(
    () =>
      !!document.activeElement &&
      !!document.activeElement.closest &&
      document.activeElement.closest('.cm-editor') !== null,
  );
  expect(editorFocused).toBe(false);
});

test('the cell menu collapses and expands code by touch', async ({ page }) => {
  await newBrowserNotebook(page);
  const cell = page.locator('.jp-Cell').first();
  await cell.locator('.cm-content').tap();
  await page.keyboard.insertText('const io = 1;\nio + 1');

  await cell.getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitem', { name: 'Collapse Code' }).tap();
  await expect(cell.locator('.jp-InputPlaceholder')).toContainText('const io = 1;');
  await expect(cell.locator('.cm-editor')).toHaveCount(0);

  await cell.getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitem', { name: 'Expand Code' }).tap();
  await expect(cell.locator('.cm-editor')).toBeVisible();
  await expect(cell.locator('.cm-content')).toContainText('io + 1');
  await expect(cell.locator('.jp-InputPlaceholder')).toHaveCount(0);
});

test('running a cell from its menu leaves it the active cell', async ({ page }) => {
  await newBrowserNotebook(page);
  const cells = page.locator('.jp-Cell');
  // A second cell under the first, then back to the first.
  await page.getByRole('button', { name: 'Add Cell Below', exact: true }).tap();
  await expect(cells).toHaveCount(2);
  await cells.first().locator('.cm-content').tap();
  await expect(cells.first()).toHaveClass(/jp-mod-active/);
  const y = (await cells.first().boundingBox())!.y;

  await runCell(page, '6 * 7');
  await expect(outputs(page).filter({ hasText: '42' })).toBeVisible({ timeout: 60_000 });
  // It stays the active cell, with no cell added and none scrolled to.
  await expect(cells.first()).toHaveClass(/jp-mod-active/);
  await expect(cells.nth(1)).not.toHaveClass(/jp-mod-active/);
  await expect(cells).toHaveCount(2);
  expect(Math.abs((await cells.first().boundingBox())!.y - y)).toBeLessThanOrEqual(1);
  // The meta line is the active cell's only.
  await expect(cells.first().locator('.gn-cell-meta')).toBeVisible();
  await expect(cells.nth(1).locator('.gn-cell-meta')).toBeHidden();

  // Move Down from the same menu: the cell goes under the other one.
  await cells.first().getByRole('button', { name: 'Cell Actions' }).tap();
  await page.getByRole('menuitem', { name: 'Move Down' }).tap();
  await expect(cells.nth(1).locator('.cm-content')).toHaveText('6 * 7');
  await expect(cells.first().locator('.cm-content')).not.toContainText('6 * 7');
});

test.describe('at iPad width', () => {
  test.use({ viewport: { width: 820, height: 1180 }, hasTouch: true, isMobile: true });

  test('the cell menu collapses and expands code by touch', async ({ page }) => {
    await newBrowserNotebook(page);
    const cell = page.locator('.jp-Cell').first();
    await cell.locator('.cm-content').tap();
    await page.keyboard.insertText('const io = 1;\nio + 1');
    await cell.getByRole('button', { name: 'Cell Actions' }).tap();
    await page.getByRole('menuitem', { name: 'Collapse Code' }).tap();
    await expect(cell.locator('.jp-InputPlaceholder')).toContainText('const io = 1;');
    await expect(cell.locator('.cm-editor')).toHaveCount(0);
    await cell.getByRole('button', { name: 'Cell Actions' }).tap();
    await page.getByRole('menuitem', { name: 'Expand Code' }).tap();
    await expect(cell.locator('.cm-content')).toContainText('io + 1');
    await expect(cell.locator('.jp-InputPlaceholder')).toHaveCount(0);
  });
});
