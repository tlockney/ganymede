// Shared steps for the Variables inspector specs on cdp-kernel's Node kernel.
// Each spec's notebook lives in e2e/data, not e2e/fixtures, so it isn't in every
// spec's folder (or the README screenshots); it is copied in before each test
// and removed after it, with its kernel.
// A row with children starts with its ▸/▾ toggle, so names match after it.
import { copyFileSync } from 'node:fs';
import { expect, type Locator, type Page, test } from '@playwright/test';
import { GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import {
  openNotebook,
  openWithToken,
  removeFromServer,
  runAll,
  selectCell,
  toolbarMenu,
  waitForIdle,
} from './helpers';

/** Copies `notebook` from e2e/data in before each test and removes it after. */
export function useDataNotebook(notebook: string) {
  test.beforeEach(() => {
    copyFileSync(new URL(`./data/${notebook}`, import.meta.url), `${ROOT_DIR}/${notebook}`);
  });
  test.afterEach(() => removeDataNotebook(notebook));
}

/** Closes `notebook`'s kernel sessions and removes it from the server's folder. */
export async function removeDataNotebook(notebook: string) {
  const api = (path: string) => `${GANYMEDE_URL}${path}?token=${TOKEN}`;
  const sessions: { id: string; path: string }[] = await (await fetch(api('/api/sessions'))).json();
  for (const s of sessions) {
    if (s.path === notebook) await fetch(api(`/api/sessions/${s.id}`), { method: 'DELETE' });
  }
  await removeFromServer(notebook);
}

/**
 * Opens `notebook`, runs it, and shows the Variables view once `first` lists.
 * `run` is `'all'` or the index of the one cell to run (Run All would also
 * trust a notebook's saved outputs, which a test of untrusted ones must not).
 */
export async function openInspector(
  page: Page,
  notebook: string,
  first: string,
  run: 'all' | number = 'all',
) {
  await openWithToken(page);
  await openNotebook(page, notebook);
  if (run === 'all') {
    await runAll(page);
  } else {
    await selectCell(page, run);
    await page.keyboard.press('Shift+Enter');
  }
  await waitForIdle(page);
  await toolbarMenu(page, 'More', 'Show Variables');
  const view = page.getByRole('complementary', { name: 'Variables' });
  const tree = view.getByRole('treegrid', { name: 'Variables', exact: true });
  await expect(row(tree, first)).toBeVisible({ timeout: 30_000 });
  return { view, tree };
}

const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

export const row = (scope: Locator, name: string) =>
  scope.getByRole('row').filter({ hasText: new RegExp(`^[▸▾]?${escape(name)}`) });

/** Runs `code` in the notebook's last (empty) cell and waits for the kernel. */
export async function runInLastCell(page: Page, code: string) {
  const cell = page.locator('.jp-Cell').last();
  await cell.locator('.cm-content').click();
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.type(code);
  await expect(cell.locator('.cm-content')).toHaveText(code);
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);
}

/** The pager's controls are disabled while a page loads; one is enabled after. */
export async function pagerSettled(pager: Locator) {
  await expect(pager.locator('select:enabled, button:enabled').first()).toBeVisible();
}

/** Clicks a pager button once and waits for the index to read `index`. */
export async function step(pager: Locator, button: string, index: string) {
  const current = pager.locator('.variable-pager-index');
  const target = pager.getByRole('button', { name: button });
  await pagerSettled(pager);
  await expect(target).toBeEnabled();
  await target.click();
  await expect(current).toHaveText(index);
}

/** Picks a page size once and waits for the range to show it. */
export async function pageSize(pager: Locator, select: Locator, size: string, range: string) {
  const label = pager.locator('.variable-pager-range');
  await pagerSettled(pager);
  await expect(select).toBeEnabled();
  await select.selectOption(size);
  await expect(label).toContainText(range);
}

/**
 * Pixels between `el`'s right edge and the inner right edge of its scrolling
 * ancestor, where an overlay scrollbar (macOS, iPadOS) lies over the content.
 */
export function roomBeforeScrollbar(el: Locator): Promise<number> {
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
