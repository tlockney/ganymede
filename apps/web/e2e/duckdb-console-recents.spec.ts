// Recent DuckDB consoles (#735, #399): a console that ran a statement is
// listed, opens again with its statements not run, follows a rename of its
// folder, can be cleared, and gives its name back when its page goes away.
import { copyFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { openWithToken, removeFromServer, sidebarItem, toolbarMenu } from './helpers';
import { serveDuckdb } from './duckdb-route';
import { FIXTURE, ROOT_DIR } from './env';

test.afterEach(async () => {
  await removeFromServer('recent-consoles-a', 'recent-consoles-b');
});

const palette = (page: Page) => page.getByRole('dialog', { name: 'Command palette' });

async function paletteCommand(page: Page, query: string, option: string | RegExp) {
  await toolbarMenu(page, 'More', 'Command Palette…');
  await palette(page).getByRole('combobox', { name: 'Command' }).fill(query);
  const entry = palette(page).getByRole('option', { name: option });
  await expect(entry).toBeVisible();
  await entry.click();
}

async function newConsole(page: Page) {
  await paletteCommand(page, 'duckdb', /New DuckDB Console/);
  await expect(page.locator('.duck-console')).toBeVisible();
  await expect(page.getByText('Starting DuckDB…')).toBeHidden({ timeout: 90_000 });
}

async function enter(page: Page, sql: string) {
  await page.locator('.duck-input .cm-content').click();
  await page.keyboard.insertText(sql);
  await page.keyboard.press('Enter');
}

/** Closes the console by opening a notebook in the page. */
async function closeConsole(page: Page) {
  await sidebarItem(page, 'Galilean moons').click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect(page.locator('.duck-console')).toHaveCount(0);
}

const consoleName = (page: Page) => page.locator('.duck-name');

test('a closed console is listed under Open Recent Console, opens with its statements not run, and Run All Again brings the tables back', async ({
  page,
}) => {
  test.setTimeout(180_000);
  await serveDuckdb(page);
  await openWithToken(page);
  await newConsole(page);
  await expect(consoleName(page)).toHaveText('Console 1');
  await enter(page, 'select 1 as first_one;');
  await expect(page.locator('.duck-entry').nth(0).locator('.gm-table tbody td')).toHaveText('1');
  await enter(page, 'select 2 as second_one;');
  await expect(page.locator('.duck-entry').nth(1).locator('.gm-table tbody td')).toHaveText('2');
  await closeConsole(page);

  await paletteCommand(page, 'recent console', /Open Recent Console: Console 1/);
  await expect(page.locator('.duck-console')).toBeVisible();
  await expect(consoleName(page)).toHaveText('Console 1');
  // Both statements are back, none run, so no table.
  const entries = page.locator('.duck-entry');
  await expect(entries).toHaveCount(2);
  await expect(entries.nth(0)).toContainText('select 1 as first_one');
  await expect(entries.nth(1)).toContainText('select 2 as second_one');
  await expect(entries.nth(0)).toContainText('Not run in this session');
  await expect(entries.nth(1)).toContainText('Not run in this session');
  await expect(page.locator('.duck-entry .gm-table')).toHaveCount(0);

  await page.getByRole('button', { name: 'Run All Again' }).click();
  await expect(entries.nth(0).locator('.gm-table tbody td')).toHaveText('1');
  await expect(entries.nth(1).locator('.gm-table tbody td')).toHaveText('2');
  await expect(page.getByText('Not run in this session')).toHaveCount(0);
});

test('Clear Recent Consoles empties the list, and an open console starts a fresh entry with its next statement', async ({
  page,
}) => {
  test.setTimeout(180_000);
  await serveDuckdb(page);
  await openWithToken(page);
  await newConsole(page);
  await enter(page, 'select 1 as before_clear;');
  await expect(page.locator('.duck-entry').first().locator('.gm-table')).toBeVisible();
  await closeConsole(page);

  // A newer console, open, with its own statement.
  // Console 1 is listed, so its name stays taken.
  await newConsole(page);
  await expect(consoleName(page)).toHaveText('Console 2');
  await enter(page, 'select 2 as in_second;');
  await expect(page.locator('.duck-entry').first().locator('.gm-table')).toBeVisible();
  // The Recent menu lists the other one; clear it.
  const recent = page.getByRole('combobox', { name: 'Recent consoles' });
  await expect(recent.locator('option')).toHaveText([
    'Recent…',
    'Console 1 · /',
    'Clear Recent Consoles',
  ]);
  await recent.selectOption({ label: 'Clear Recent Consoles' });
  await expect(recent).toHaveCount(0);

  // Its next statement starts a fresh record: only that statement is kept.
  await enter(page, 'select 3 as after_clear;');
  await expect(page.locator('.duck-entry').nth(1).locator('.gm-table')).toBeVisible();
  await closeConsole(page);
  await toolbarMenu(page, 'More', 'Command Palette…');
  await palette(page).getByRole('combobox', { name: 'Command' }).fill('recent console');
  const options = palette(page).getByRole('option', { name: /Open Recent Console/ });
  await expect(options).toHaveCount(1);
  await expect(options.first()).toContainText('Console 2');
  await options.first().click();
  const entries = page.locator('.duck-entry');
  await expect(entries).toHaveCount(1);
  await expect(entries.first()).toContainText('select 3 as after_clear');
  await expect(page.locator('.duck-console')).not.toContainText('before_clear');
  await expect(page.locator('.duck-console')).not.toContainText('in_second');
  await expect(page.getByRole('combobox', { name: 'Recent consoles' })).toHaveCount(0);
});

test('a console follows a rename of its folder in the sidebar, and reopens there', async ({
  page,
}) => {
  test.setTimeout(180_000);
  mkdirSync(join(ROOT_DIR, 'recent-consoles-a'), { recursive: true });
  copyFileSync(join(ROOT_DIR, FIXTURE), join(ROOT_DIR, 'recent-consoles-a', 'Inside.ipynb'));
  await serveDuckdb(page);
  await openWithToken(page);
  const list = page.locator('.sidebar .folder-list');
  await list.getByRole('button', { name: 'recent-consoles-a', exact: true }).click();
  await expect(sidebarItem(page, 'Inside')).toBeVisible();
  await newConsole(page);
  await expect(page.locator('.duck-folder')).toHaveText('in recent-consoles-a');
  await enter(page, 'select 7 as seven;');
  await expect(page.locator('.duck-entry').first().locator('.gm-table')).toBeVisible();
  // Close the console by opening the notebook beside it, then go back up.
  await sidebarItem(page, 'Inside').click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect(page.locator('.duck-console')).toHaveCount(0);
  await page
    .locator('.sidebar')
    .getByRole('button', { name: 'recent-consoles-a', exact: true })
    .first()
    .click();

  await page.getByRole('button', { name: 'Actions for recent-consoles-a' }).click();
  await page.getByRole('menuitem', { name: 'Rename' }).click();
  await page
    .getByRole('textbox', { name: /^New name for recent-consoles-a/ })
    .fill('recent-consoles-b');
  await page.keyboard.press('Enter');
  await expect(list.getByRole('button', { name: 'recent-consoles-b', exact: true })).toBeVisible();

  await toolbarMenu(page, 'More', 'Command Palette…');
  await palette(page).getByRole('combobox', { name: 'Command' }).fill('recent console');
  const option = palette(page).getByRole('option', { name: /Open Recent Console/ });
  await expect(option).toHaveCount(1);
  await expect(option).toContainText('recent-consoles-b');
  await expect(option).not.toContainText('recent-consoles-a');
  await option.click();
  await expect(page.locator('.duck-folder')).toHaveText('in recent-consoles-b');
  await expect(page.locator('.duck-entry')).toHaveCount(1);
  await page.getByRole('button', { name: 'Run All Again' }).click();
  await expect(page.locator('.duck-entry').first().locator('.gm-table tbody td')).toHaveText('7');
});

test('a console closed unused gives its name back to the next one, also when its page closes', async ({
  page,
  context,
}) => {
  test.setTimeout(180_000);
  await serveDuckdb(page);
  await openWithToken(page);
  await newConsole(page);
  await expect(consoleName(page)).toHaveText('Console 1');
  // Closing the page fires pagehide, as a closed Mac tab's page does.
  const stored = await page.evaluate(() => localStorage.getItem('ganymede-ui:console-recents'));
  expect(stored).toContain('Console 1');
  await page.close({ runBeforeUnload: false });

  const next = await context.newPage();
  await serveDuckdb(next);
  await openWithToken(next);
  await newConsole(next);
  await expect(consoleName(next)).toHaveText('Console 1');
});
