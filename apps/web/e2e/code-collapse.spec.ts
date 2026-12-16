// Collapsing code cells (#564): the disclosure button beside a code cell,
// the keyboard, and the first line shown in place of the code.
import { expect, type Page, test } from '@playwright/test';
import { copyFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { FIXTURE, ROOT_DIR } from './env';
import {
  openNotebook,
  openWithToken,
  removeFromServer,
  selectCell,
  statusLine,
  toolbarMenu,
  useThisBrowser,
} from './helpers';

async function newBrowserNotebook(page: Page) {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeAttached({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'New Notebook' }).last().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
}

/** Runs a Command Palette entry. */
async function runPaletteCommand(page: Page, query: string, option: RegExp) {
  await toolbarMenu(page, 'More', 'Command Palette…');
  const palette = page.getByRole('dialog', { name: 'Command palette' });
  await palette.getByRole('combobox', { name: 'Command' }).fill(query);
  const entry = palette.getByRole('option', { name: option });
  await expect(entry).toBeVisible();
  await entry.click();
}

test('a code cell collapses to its first line and expands again', async ({ page }) => {
  await newBrowserNotebook(page);
  const cell = page.locator('.jp-Cell').first();
  await cell.locator('.cm-content').click();
  await page.keyboard.type('const io = 1;\nio + 1');
  await page.keyboard.press('Escape');
  // A second cell, now the active one, leaves the first inactive: its
  // button shows only on hover.
  await page.keyboard.press('b');
  await expect(page.locator('.jp-Cell')).toHaveCount(2);

  const toggle = cell.getByRole('button', { name: 'Collapse Code' });
  await page.mouse.move(0, 0);
  await expect(toggle).toHaveCSS('opacity', '0');
  await cell.hover();
  await expect(toggle).toHaveCSS('opacity', '1');
  await toggle.click();
  await expect(cell.locator('.jp-InputPlaceholder')).toContainText('const io = 1;');
  await expect(cell.locator('.cm-editor')).toHaveCount(0);
  const expand = cell.getByRole('button', { name: 'Expand Code' });
  await expect(expand).toHaveAttribute('aria-expanded', 'false');
  await expand.click();
  await expect(cell.locator('.cm-editor')).toBeVisible();
  // The click leaves focus with the notebook: Enter edits the active cell
  // and doesn't press the button again.
  await page.keyboard.press('Enter');
  await expect(page.locator('.jp-Notebook.jp-mod-editMode')).toHaveCount(1);
  await expect(cell.locator('.jp-InputPlaceholder')).toHaveCount(0);
  await page.keyboard.press('Escape');

  // Command mode: ⌘⌥[ / Ctrl+Alt+[ collapses, ⌘⌥] / Ctrl+Alt+] expands.
  await selectCell(page, 0);
  await page.keyboard.press('ControlOrMeta+Alt+BracketLeft');
  await expect(cell.locator('.jp-InputPlaceholder')).toBeVisible();
  await page.keyboard.press('ControlOrMeta+Alt+BracketRight');
  await expect(cell.locator('.cm-editor')).toBeVisible();

  // The All pair: ⌘⌥⇧[ / ⌘⌥⇧] (Ctrl+Alt+Shift+[ / ]), and the palette's
  // Collapse all code / Expand all code (Cell group).
  await selectCell(page, 1);
  await page.keyboard.press('ControlOrMeta+Alt+Shift+BracketLeft');
  await expect(cell.locator('.jp-InputPlaceholder')).toBeVisible();
  await page.keyboard.press('ControlOrMeta+Alt+Shift+BracketRight');
  await expect(cell.locator('.cm-editor')).toBeVisible();
  await expect(cell.locator('.jp-InputPlaceholder')).toHaveCount(0);

  await runPaletteCommand(page, 'collapse all', /Collapse all code/);
  await expect(cell.locator('.jp-InputPlaceholder')).toBeVisible();
  await expect(cell.locator('.cm-editor')).toHaveCount(0);
  await runPaletteCommand(page, 'expand all', /Expand all code/);
  await expect(cell.locator('.cm-editor')).toBeVisible();
  await expect(cell.locator('.jp-InputPlaceholder')).toHaveCount(0);
});

test('a collapsed cell is saved collapsed and is still collapsed when the notebook is opened again', async ({
  page,
}) => {
  const file = 'Collapse saved.ipynb';
  copyFileSync(join(ROOT_DIR, FIXTURE), join(ROOT_DIR, file));
  try {
    await openWithToken(page);
    await openNotebook(page, file);
    const cell = page.locator('.jp-CodeCell').first();
    await expect(cell.locator('.cm-editor')).toBeVisible();
    await cell.locator('.cm-content').click();
    await page.keyboard.press('Escape');
    await page.keyboard.press('ControlOrMeta+Alt+BracketLeft');
    await expect(cell.locator('.jp-InputPlaceholder')).toBeVisible();
    await page.keyboard.press('ControlOrMeta+s');
    await expect(statusLine(page)).toHaveAccessibleName(/^Saved/);
    await expect
      .poll(() => readFileSync(join(ROOT_DIR, file), 'utf8'))
      .toMatch(/"source_hidden":\s*true/);

    await page.reload();
    await openNotebook(page, file);
    await expect(
      page.locator('.jp-CodeCell').first().locator('.jp-InputPlaceholder'),
    ).toBeVisible();
    await expect(page.locator('.jp-CodeCell').first().locator('.cm-editor')).toHaveCount(0);
  } finally {
    await removeFromServer(file);
  }
});

test.describe('on a phone', () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true });

  test('tapping a code cell shows its chevron, a tap collapses to the first line, and the chevron or the line expands it', async ({
    page,
  }) => {
    await newBrowserNotebook(page);
    const cell = page.locator('.jp-Cell').first();
    await cell.locator('.cm-content').tap();
    await page.keyboard.type('const io = 1;\nio + 1');
    const toggle = cell.getByRole('button', { name: 'Collapse Code' });
    await expect(toggle).toHaveCSS('opacity', '1');
    // A second cell, now the active one, leaves the first inactive: its
    // chevron is hidden until the cell is tapped.
    await page.keyboard.press('Escape');
    await page.keyboard.press('b');
    await expect(page.locator('.jp-Cell')).toHaveCount(2);
    await expect(page.locator('.jp-Cell').nth(1)).toHaveClass(/jp-mod-active/);
    await expect(toggle).toHaveCSS('opacity', '0');
    await cell.locator('.cm-content').tap();
    await expect(toggle).toHaveCSS('opacity', '1');

    await toggle.tap();
    const line = cell.locator('.jp-InputPlaceholder');
    await expect(line).toContainText('const io = 1;');
    await expect(cell.locator('.cm-editor')).toHaveCount(0);
    // Nothing is cut off at the screen's left edge, and the line fits.
    const chevron = (await cell.getByRole('button', { name: 'Expand Code' }).boundingBox())!;
    const text = (await line.boundingBox())!;
    expect(chevron.x).toBeGreaterThanOrEqual(0);
    expect(chevron.x + chevron.width).toBeLessThanOrEqual(text.x + text.width);
    expect(text.x + text.width).toBeLessThanOrEqual(390);

    // The chevron expands it; collapsed again, the line does too.
    await cell.getByRole('button', { name: 'Expand Code' }).tap();
    await expect(cell.locator('.cm-editor')).toBeVisible();
    await expect(line).toHaveCount(0);
    await cell.getByRole('button', { name: 'Collapse Code' }).tap();
    await expect(line).toBeVisible();
    await line.tap();
    await expect(cell.locator('.cm-editor')).toBeVisible();
  });
});
