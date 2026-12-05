// The Variables inspector's controls on cdp-kernel's Node kernel (#1202,
// checks moved from #399): the ƒ toggle that hides top-level functions, the
// filter and sort, a large Map's inline pager, Focus with its breadcrumbs and
// footer pager, and the read-only expression bar with Pin.
// A row with children starts with its ▸/▾ toggle, so names match after it.
// Map keys show quoted (`"f0050"`).
import { copyFileSync } from 'node:fs';
import { expect, type Locator, type Page, test } from '@playwright/test';
import { GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import {
  openNotebook,
  openWithToken,
  removeFromServer,
  runAll,
  toolbarMenu,
  waitForIdle,
} from './helpers';

// Kept out of e2e/fixtures so it isn't in every spec's folder (or the README
// screenshots), and its kernel with the 5,000-entry Map doesn't outlive the spec.
const NOTEBOOK = 'Inspector.ipynb';

test.beforeEach(() => {
  copyFileSync(new URL(`./data/${NOTEBOOK}`, import.meta.url), `${ROOT_DIR}/${NOTEBOOK}`);
});

test.afterEach(async () => {
  const api = (path: string) => `${GANYMEDE_URL}${path}?token=${TOKEN}`;
  const sessions: { id: string; path: string }[] = await (await fetch(api('/api/sessions'))).json();
  for (const s of sessions) {
    if (s.path === NOTEBOOK) await fetch(api(`/api/sessions/${s.id}`), { method: 'DELETE' });
  }
  await removeFromServer(NOTEBOOK);
});

async function openInspector(page: Page) {
  await openWithToken(page);
  await openNotebook(page, NOTEBOOK);
  await runAll(page);
  await waitForIdle(page);
  await toolbarMenu(page, 'More', 'Show Variables');
  const view = page.getByRole('complementary', { name: 'Variables' });
  const tree = view.getByRole('treegrid', { name: 'Variables', exact: true });
  await expect(row(tree, 'moons')).toBeVisible({ timeout: 30_000 });
  return { view, tree };
}

const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

const row = (scope: Locator, name: string) =>
  scope.getByRole('row').filter({ hasText: new RegExp(`^[▸▾]?${escape(name)}`) });

/** The top-level variable names, in the order the tree shows them. */
async function topLevelNames(tree: Locator) {
  return tree
    .locator('[role="row"][aria-level="1"] .variable-name')
    .evaluateAll(cells => cells.map(cell => cell.textContent ?? ''));
}

/** Runs `code` in the notebook's last (empty) cell and waits for the kernel. */
async function runInLastCell(page: Page, code: string) {
  const cell = page.locator('.jp-Cell').last();
  await cell.locator('.cm-content').click();
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.type(code);
  await expect(cell.locator('.cm-content')).toHaveText(code);
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);
}

/**
 * Does `act` until `done` holds. A variables refresh that lands while a page
 * loads drops that page (#1233), so a pager click or page-size change can be
 * lost. Each retry waits for the pager to settle first, so a slow page isn't
 * stepped twice, and a retry is recorded on the test so #1233 stays visible.
 */
async function retryLostPage(
  pager: Locator,
  label: string,
  act: () => Promise<void>,
  done: () => Promise<boolean>,
  check: () => Promise<void>,
) {
  let tries = 0;
  await expect(async () => {
    // The pager's controls are disabled while a page loads; one is enabled after.
    await expect(pager.locator('select:enabled, button:enabled').first()).toBeVisible();
    if (!(await done())) {
      tries++;
      await act();
    }
    await check();
  }).toPass({ timeout: 30_000 });
  if (tries > 1) {
    test.info().annotations.push({
      type: 'lost-page-step',
      description: `${label} took ${tries} tries (#1233)`,
    });
  }
}

/** Clicks a pager button until the index reads `index` (see retryLostPage). */
async function step(pager: Locator, button: string, index: string) {
  const current = pager.locator('.variable-pager-index');
  const target = pager.getByRole('button', { name: button });
  await retryLostPage(
    pager,
    button,
    async () => {
      await expect(target).toBeEnabled();
      await target.click();
    },
    async () => (await current.textContent()) === index,
    () => expect(current).toHaveText(index, { timeout: 5_000 }),
  );
}

/** Picks a page size until the range shows it (see retryLostPage). */
async function pageSize(pager: Locator, select: Locator, size: string, range: string) {
  const label = pager.locator('.variable-pager-range');
  await retryLostPage(
    pager,
    `${size} per page`,
    async () => {
      await expect(select).toBeEnabled();
      await select.selectOption(size);
    },
    async () => ((await label.textContent()) ?? '').includes(range),
    () => expect(label).toContainText(range, { timeout: 5_000 }),
  );
}

test('hides top-level functions until ƒ is on, in every tab', async ({ page }) => {
  const { view, tree } = await openInspector(page);
  const fn = view.locator('.inspector-fn-toggle');

  // Hidden by default, with the toggle off and saying how many it hides.
  await expect(row(tree, 'orbitalPeriod')).toHaveCount(0);
  await expect(fn).toHaveAttribute('aria-pressed', 'false');
  await expect(fn).not.toHaveClass(/is-active/);
  await expect(fn).toHaveAttribute('title', 'Show functions (1 hidden)');

  await fn.click();
  await expect(row(tree, 'orbitalPeriod')).toBeVisible();
  await expect(fn).toHaveAttribute('aria-pressed', 'true');
  await expect(fn).toHaveClass(/is-active/);
  await expect(fn).toHaveAttribute('title', 'Hide functions');

  // The choice sticks: a second tab opens with functions shown.
  const other = await page.context().newPage();
  const second = await openInspector(other);
  await expect(second.view.locator('.inspector-fn-toggle')).toHaveAttribute('aria-pressed', 'true');
  await expect(row(second.tree, 'orbitalPeriod')).toBeVisible();
  await other.close();

  await fn.click();
  await expect(row(tree, 'orbitalPeriod')).toHaveCount(0);
  await expect(fn).toHaveAttribute('aria-pressed', 'false');
  await expect(fn).not.toHaveClass(/is-active/);
});

test('filters and sorts the variables', async ({ page }) => {
  const { view, tree } = await openInspector(page);

  // Typed key by key, the caret stays at the end and no character is lost.
  const filter = view.getByRole('searchbox', { name: 'Filter variables' });
  await filter.pressSequentially('moo');
  await expect(filter).toHaveValue('moo');
  expect(await filter.evaluate((el: HTMLInputElement) => el.selectionStart)).toBe(3);
  await expect(row(tree, 'moons')).toBeVisible();
  await expect(row(tree, 'flights')).toHaveCount(0);
  await filter.fill('');
  await expect(row(tree, 'flights')).toBeVisible();

  const sort = view.getByRole('combobox', { name: 'Sort variables' });
  await sort.selectOption('name-asc');
  await expect.poll(() => topLevelNames(tree)).toEqual(['arr', 'flights', 'moons', 'zeta']);
  await sort.selectOption('name-desc');
  await expect.poll(() => topLevelNames(tree)).toEqual(['zeta', 'moons', 'flights', 'arr']);
  // Type groups the arrays, then the Map, then the number.
  await sort.selectOption('type');
  await expect.poll(() => topLevelNames(tree)).toEqual(['arr', 'moons', 'flights', 'zeta']);
  // Size puts the largest collection first and scalars last.
  await sort.selectOption('size');
  await expect.poll(() => topLevelNames(tree)).toEqual(['flights', 'moons', 'arr', 'zeta']);
});

test('pages a large Map inline and in Focus', async ({ page }) => {
  const { view, tree } = await openInspector(page);

  // Inline: the first 50 of 5,000 entries, with a pager that steps both ways.
  await tree.getByRole('button', { name: 'Expand flights' }).click();
  const pager = view.locator('.variable-pager-inner').first();
  await expect(pager.locator('.variable-pager-range')).toContainText('1–50 of 5,000');
  await expect(pager.locator('.variable-pager-index')).toHaveText('1/100');
  await step(pager, 'Next page of flights', '2/100');
  await expect(pager.locator('.variable-pager-range')).toContainText('51–100 of 5,000');
  await expect(row(tree, '"f0050"')).toBeVisible();
  await step(pager, 'Previous page of flights', '1/100');
  await expect(row(tree, '"f0000"')).toBeVisible();

  // Focus: breadcrumbs replace the tree's root, with a footer pager.
  await row(tree, 'flights').first().hover();
  const focusButton = view.getByRole('button', { name: 'Focus flights' }).first();
  await expect(focusButton).toBeVisible();
  await focusButton.click();
  const crumbs = view.getByRole('navigation', { name: 'Focused variable path' });
  await expect(crumbs).toContainText('Globals');
  await expect(crumbs.locator('[aria-current="location"]')).toHaveText('flights');
  const footer = view.locator('.inspector-footer-pager');
  const range = footer.locator('.variable-pager-range');
  const size = footer.getByRole('combobox', { name: 'Items per page for flights' });
  for (const n of ['25', '50', '100']) {
    await pageSize(footer, size, n, `1–${n} of 5,000`);
  }

  // Filter and sort run over all entries, not just the page.
  const focusedRows = tree.locator('[role="row"] .variable-name');
  await view.getByRole('searchbox', { name: 'Filter flights' }).fill('f49');
  await expect(range).toContainText('1–100 of 100 (5,000 total)');
  const sortFocused = view.getByRole('combobox', { name: 'Sort flights' });
  await sortFocused.selectOption('key:desc');
  await expect(focusedRows.first()).toHaveText('"f4999"');
  await sortFocused.selectOption('key:asc');
  await expect(focusedRows.first()).toHaveText('"f4900"');
  await sortFocused.selectOption('value:desc');
  await expect(focusedRows.first()).toHaveText('"f4999"');
  await sortFocused.selectOption('value:asc');
  await expect(focusedRows.first()).toHaveText('"f4900"');
  // Paging steps through the filtered entries.
  await pageSize(footer, size, '25', '1–25 of 100 (5,000 total)');
  await step(footer, 'Next page of flights', '2/4');
  await expect(range).toContainText('26–50 of 100 (5,000 total)');
  await expect(focusedRows.first()).toHaveText('"f4925"');

  // A page size above the total keeps the footer pager.
  await view.getByRole('searchbox', { name: 'Filter flights' }).fill('f499');
  await expect(range).toContainText('1–10 of 10 (5,000 total)');
  await size.selectOption('100');
  await expect(size).toHaveValue('100');
  await expect(range).toContainText('1–10 of 10 (5,000 total)');
  await expect(footer).toBeVisible();

  // Globals goes back to the unfocused list, without the filter.
  await crumbs.getByRole('button', { name: 'Globals' }).click();
  await expect(crumbs).toHaveCount(0);
  await expect(row(tree, 'moons')).toBeVisible();
  await expect(view.locator('.variable-pager-range').first()).toContainText('of 5,000');
  await expect(view.locator('.variable-pager-range').first()).not.toContainText('total');
});

test('clamps the pager and leaves Focus when a cell changes the Map', async ({ page }) => {
  const { view, tree } = await openInspector(page);

  // On page 2 of the inline Map, a cell shrinks it to 60 entries: still page 2.
  await tree.getByRole('button', { name: 'Expand flights' }).click();
  const pager = view.locator('.variable-pager-inner').first();
  await step(pager, 'Next page of flights', '2/100');
  await runInLastCell(page, 'for (const k of [...flights.keys()].slice(60)) flights.delete(k);');
  await expect(pager.locator('.variable-pager-range')).toContainText('51–60 of 60');
  await expect(pager.locator('.variable-pager-index')).toHaveText('2/2');

  // Shrunk to 10, page 2 no longer exists: the pager clamps to the first page.
  await runInLastCell(page, 'for (const k of [...flights.keys()].slice(10)) flights.delete(k);');
  await expect(row(tree, '"f0000"')).toBeVisible();
  await expect(row(tree, '"f0050"')).toHaveCount(0);

  // Focused on a variable that a cell deletes: back to Globals.
  await runInLastCell(page, 'globalThis.probes = new Map([["juno", 2011]]);');
  await expect(row(tree, 'probes')).toBeVisible();
  await row(tree, 'probes').first().hover();
  await view.getByRole('button', { name: 'Focus probes' }).first().click();
  const crumbs = view.getByRole('navigation', { name: 'Focused variable path' });
  await expect(crumbs.locator('[aria-current="location"]')).toHaveText('probes');
  await runInLastCell(page, 'delete globalThis.probes;');
  await expect(crumbs).toHaveCount(0);
  await expect(row(tree, 'moons')).toBeVisible();
  await expect(row(tree, 'probes')).toHaveCount(0);
});

test('evaluates read-only expressions and pins one', async ({ page }) => {
  const { view } = await openInspector(page);
  const input = view.getByRole('textbox', { name: 'Read-only expression' });
  const evalSection = view.getByRole('region', { name: 'Read-only expression inspector' });
  const expr = '[...flights.keys()].slice(0, 3)';

  // The result expands in the drawer.
  await input.fill(expr);
  await input.press('Enter');
  const result = evalSection.getByRole('treegrid', { name: 'Expression result' });
  await expect(result).toBeVisible({ timeout: 30_000 });
  await result.getByRole('button', { name: `Expand ${expr}` }).click();
  await expect(row(result, '0')).toContainText('"f0000"');
  await expect(row(result, '2')).toContainText('"f0002"');

  // A side effect is refused, with a hint at the non-mutating form.
  await input.fill('arr.sort()');
  await input.press('Enter');
  await expect(evalSection.getByText('Read-only blocked')).toBeVisible({ timeout: 30_000 });
  await expect(evalSection.locator('.inspector-eval-hint')).toContainText(
    'Try non-mutating .toSorted(',
  );

  // ↑ and ↓ walk the history; Esc dismisses the drawer.
  await input.fill('');
  await input.press('ArrowUp');
  await expect(input).toHaveValue('arr.sort()');
  await input.press('ArrowUp');
  await expect(input).toHaveValue(expr);
  await input.press('ArrowDown');
  await expect(input).toHaveValue('arr.sort()');
  await input.press('ArrowUp');
  await expect(input).toHaveValue(expr);
  await input.press('Escape');
  await expect(evalSection.locator('.inspector-eval-drawer')).toHaveCount(0);

  // Pin puts it in the Pinned section, which follows later cell runs.
  await input.fill('arr.length');
  await input.press('Enter');
  await expect(result).toBeVisible({ timeout: 30_000 });
  await evalSection.getByRole('button', { name: 'Pin arr.length' }).click();
  const pinned = view.getByRole('region', { name: 'Pinned expressions' });
  await expect(pinned).toContainText('arr.length');
  const pinnedValue = pinned.locator('.variable-value').first();
  await expect(pinnedValue).toHaveText('3');
  await runInLastCell(page, 'arr.push(4, 5);');
  await expect(pinnedValue).toHaveText('5');
});
