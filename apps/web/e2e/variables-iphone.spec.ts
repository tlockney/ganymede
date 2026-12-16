// The Variables inspector on an iPhone-sized touch screen (#1202, checks
// moved from #273): rows stay on one line with no horizontal overflow, Focus
// and the 25/50/100 footer pager work by tap, Copy Value, Copy Expression and
// Focus respond, the toolbar stays compact, and a pinned expression expands
// and unpins by tap. It runs on Chromium (phone viewport) and on webkit-desktop;
// the clipboard readback runs on Chromium only, as WebKit's Playwright can't
// grant clipboard reads (the copy buttons are still tapped on both).
import { expect, type Locator, test } from '@playwright/test';
import { openNotebook, openWithToken, runAll, toolbarMenu, waitForIdle } from './helpers';
import { pageSize, row, step, useDataNotebook } from './inspector-helpers';

useDataNotebook('Inspector.ipynb');

test.use({
  viewport: { width: 390, height: 844 },
  hasTouch: true,
});

const overflows = (el: Locator) => el.evaluate(node => node.scrollWidth > node.clientWidth + 1);

test('rows, toolbar and the paging, Focus and copy buttons work by touch without horizontal overflow', async ({
  page,
  context,
  browserName,
}) => {
  if (browserName === 'chromium') {
    await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  }
  const readClipboard = () => page.evaluate(() => navigator.clipboard.readText());
  await openWithToken(page);
  // On a phone the sidebar starts hidden; it is how a notebook opens.
  await page.getByRole('button', { name: 'Show Sidebar' }).tap();
  await openNotebook(page, 'Inspector.ipynb');
  await runAll(page);
  await waitForIdle(page);
  await toolbarMenu(page, 'More', 'Show Variables');
  const view = page.getByRole('complementary', { name: 'Variables' });
  const tree = view.getByRole('treegrid', { name: 'Variables', exact: true });
  await expect(row(tree, 'moons')).toBeVisible({ timeout: 30_000 });
  await expect(view).toBeVisible();

  // Nothing is wider than the phone: the inspector, its toolbar, the page.
  expect(await overflows(view)).toBe(false);
  expect(await overflows(view.locator('.inspector-body'))).toBe(false);
  expect(await overflows(view.locator('.inspector-controls'))).toBe(false);
  expect(await overflows(page.locator('html'))).toBe(false);
  const box = (await view.boundingBox())!;
  expect(box.x + box.width).toBeLessThanOrEqual(390 + 1);
  for (const control of [
    view.getByRole('searchbox', { name: 'Filter variables' }),
    view.getByRole('combobox', { name: 'Sort variables' }),
    view.locator('.inspector-fn-toggle'),
  ]) {
    const b = (await control.boundingBox())!;
    expect(b.x).toBeGreaterThanOrEqual(0);
    expect(b.x + b.width).toBeLessThanOrEqual(390);
  }

  // Compact rows: one line each.
  const heights = await tree
    .locator('[role="row"][aria-level="1"]')
    .evaluateAll(rows => rows.map(r => Math.round(r.getBoundingClientRect().height)));
  for (const h of heights) expect(h).toBeLessThanOrEqual(32);

  // Copy Value and Copy Expression put the value and the expression on the clipboard.
  const moons = row(tree, 'moons');
  await moons.getByRole('button', { name: 'Copy expression for moons' }).tap();
  if (browserName === 'chromium') await expect.poll(readClipboard).toBe('moons');
  await expect(view.getByRole('navigation', { name: 'Focused variable path' })).toHaveCount(0);
  // Two taps close together make a double-tap, which Focuses the row: wait it out.
  await page.waitForTimeout(700);
  await moons.getByRole('button', { name: 'Copy value of moons' }).tap();
  if (browserName === 'chromium') await expect.poll(readClipboard).toContain('Europa');

  await expect(view.getByRole('navigation', { name: 'Focused variable path' })).toHaveCount(0);
  // Focus by tap: breadcrumbs and the footer pager, then 25 per page.
  await view.getByRole('button', { name: 'Focus flights' }).first().tap();
  const crumbs = view.getByRole('navigation', { name: 'Focused variable path' });
  await expect(crumbs).toContainText('flights');
  expect(await overflows(crumbs)).toBe(false);
  const footer = view.locator('.inspector-footer-pager');
  const size = footer.getByRole('combobox', { name: 'Items per page for flights' });
  await expect(footer).toBeVisible();
  expect(await overflows(footer)).toBe(false);
  await pageSize(footer, size, '25', '1–25 of 5,000');
  await step(footer, 'Next page of flights', '2/200');
  await pageSize(footer, size, '100', '1–100 of 5,000');
  await crumbs.getByRole('button', { name: 'Globals' }).tap();
  await expect(crumbs).toHaveCount(0);

  // The expression bar: pin a result, expand it, and unpin it, by tap.
  const input = view.getByRole('textbox', { name: 'Read-only expression' });
  await input.fill('moons');
  await input.press('Enter');
  const evalSection = view.getByRole('region', { name: 'Read-only expression inspector' });
  await evalSection.getByRole('button', { name: 'Pin moons' }).tap();
  const pinned = view.getByRole('region', { name: 'Pinned expressions' });
  await expect(pinned).toBeVisible();
  expect(await overflows(pinned)).toBe(false);
  await pinned.getByRole('button', { name: 'Expand moons' }).tap();
  await expect(pinned).toContainText('Europa');
  await pinned.getByRole('button', { name: 'Unpin moons' }).tap();
  await expect(pinned).toHaveCount(0);
  expect(await overflows(page.locator('html'))).toBe(false);
});
