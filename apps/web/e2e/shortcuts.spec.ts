// The keyboard shortcuts overlay (#1170) from the toolbar, from H and from its key, and
// the editing sheet behind its Customize… button.
import { expect, test, type Locator } from '@playwright/test';
import { FIXTURE } from './env';
import { openNotebook, openWithToken, selectCell, toolbarMenu } from './helpers';

/**
 * Pixels between `el`'s right edge and the inner right edge of its scrolling
 * ancestor, where an overlay scrollbar (macOS, iPadOS) lies over the content.
 */
function roomBeforeScrollbar(el: Locator): Promise<number> {
  return el.evaluate(node => {
    let scroller = node.parentElement;
    while (scroller && !/(auto|scroll)/.test(getComputedStyle(scroller).overflowY)) {
      scroller = scroller.parentElement;
    }
    if (!scroller) throw new Error('no scrolling ancestor');
    const inner =
      scroller.getBoundingClientRect().left + scroller.clientLeft + scroller.clientWidth;
    return inner - node.getBoundingClientRect().right;
  });
}

test('shows the keyboard shortcuts from the toolbar and from H', async ({ page }) => {
  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  const sheet = page.getByRole('dialog', { name: 'Keyboard Shortcuts' });

  await toolbarMenu(page, 'More', 'Keyboard Shortcuts');
  await expect(sheet.getByText('Run cell, select below')).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(sheet).toHaveCount(0);

  // Command mode on the first cell, then H.
  await selectCell(page, 0);
  await page.keyboard.press('h');
  await expect(sheet).toBeVisible();
  await sheet.getByRole('button', { name: 'Done' }).click();
  await expect(sheet).toHaveCount(0);
});

test('a shortcut added in the sheet works in the notebook and survives a reload', async ({
  page,
}) => {
  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  const sheet = page.getByRole('dialog', { name: 'Keyboard Shortcuts' });
  const cells = page.locator('.jp-Cell');

  await toolbarMenu(page, 'More', 'Keyboard Shortcuts');
  // The overlay is read-only; Customize… opens the sheet that edits.
  await expect(sheet.getByRole('button', { name: /^Add a shortcut to/ })).toHaveCount(0);
  await sheet.getByRole('button', { name: 'Customize…' }).click();
  const add = sheet.getByRole('button', { name: 'Add a shortcut to Insert cell below' });
  // macOS overlay scrollbars lie over the list's right edge and take clicks
  // there (#1328). Keep the + clear of the widest one (16px).
  expect(await roomBeforeScrollbar(add)).toBeGreaterThanOrEqual(16);
  await add.click();
  // N goes to the recorder only once it listens; otherwise it inserts a cell.
  await expect(sheet.getByText('Type a shortcut…')).toBeVisible();
  await page.keyboard.press('n');
  await expect(
    sheet.getByRole('button', { name: 'Remove N from Insert cell below' }),
  ).toBeAttached();
  await sheet.getByRole('button', { name: 'Done' }).click();

  const before = await cells.count();
  await selectCell(page, 0);
  await page.keyboard.press('n');
  await expect(cells).toHaveCount(before + 1);

  await page.reload();
  await openNotebook(page, FIXTURE);
  await toolbarMenu(page, 'More', 'Keyboard Shortcuts');
  await sheet.getByRole('button', { name: 'Customize…' }).click();
  await expect(
    sheet.getByRole('button', { name: 'Remove N from Insert cell below' }),
  ).toBeAttached();
  await sheet.getByRole('button', { name: 'Reset All' }).click();
  await expect(sheet.getByRole('button', { name: 'Remove N from Insert cell below' })).toHaveCount(
    0,
  );
});

test('the overlay opens and closes on its key, in a cell editor too', async ({ page }) => {
  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  const overlay = page.getByRole('dialog', { name: 'Keyboard Shortcuts' });
  // Accel is ⌘ on a Mac and Ctrl elsewhere (#1256): the nightly WebKit run is on macOS.
  const key = 'ControlOrMeta+Alt+/';

  await selectCell(page, 0);
  await page.keyboard.press(key);
  await expect(overlay).toBeVisible();
  await expect(overlay.getByRole('searchbox', { name: 'Filter shortcuts' })).toBeFocused();
  await page.keyboard.press(key);
  await expect(overlay).toHaveCount(0);

  // Inside a code cell's editor, where a bare key would type. (The first
  // cell is rendered Markdown, whose editor is hidden.)
  const editor = page.locator('.jp-CodeCell .jp-InputArea-editor:visible').first();
  await editor.click();
  await page.keyboard.press(key);
  await expect(overlay).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(overlay).toHaveCount(0);
  await expect(editor.locator('.cm-content')).toBeFocused();
});

test('the overlay fits a phone-width window and its filter works', async ({ page }) => {
  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  // Select first: at phone width the cell can sit under the floating sidebar.
  await selectCell(page, 0);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.keyboard.press('ControlOrMeta+Alt+/');
  const overlay = page.getByRole('dialog', { name: 'Keyboard Shortcuts' });
  await expect(overlay).toBeVisible();

  const box = await overlay.boundingBox();
  expect(box).not.toBeNull();
  expect(box!.x).toBeGreaterThanOrEqual(0);
  expect(box!.y).toBeGreaterThanOrEqual(0);
  expect(box!.x + box!.width).toBeLessThanOrEqual(390);
  expect(box!.y + box!.height).toBeLessThanOrEqual(844);
  // The page itself doesn't scroll sideways under it.
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);

  const filter = overlay.getByRole('searchbox', { name: 'Filter shortcuts' });
  await filter.fill('select cell above');
  await expect(overlay.getByText('Select cell above')).toBeVisible();
  await expect(overlay.getByText('Select cell below')).toHaveCount(0);
  // The buttons stay reachable.
  await expect(overlay.getByRole('button', { name: 'Done' })).toBeInViewport();
  await overlay.getByRole('button', { name: 'Done' }).click();
  await expect(overlay).toHaveCount(0);
});
