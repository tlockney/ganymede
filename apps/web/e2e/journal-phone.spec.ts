// The journal on a phone (#816): no sideways scroll, the earlier-versions
// panel inside the screen, 44 px buttons and the collapsing composer. Kept
// apart from journal.spec.ts so the two iPhone WebKit projects can run just
// these (IPHONE_WEBKIT_SPECS in playwright.config.ts).
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { ROOT_DIR } from './env';
import { openWithToken, removeFromServer, sidebarItem } from './helpers';

const FILE = 'Journal phone e2e.ipynb';

const agent = (mode: string, extra: Record<string, unknown> = {}) => ({
  ganymede: { agent: { by: 'claude-code', mode, at: '2026-11-19T10:00:00Z', ...extra } },
});

test.beforeEach(() => {
  const notebook = {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: { kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' } },
    cells: [
      { cell_type: 'markdown', id: 'n1', source: '# Trend', metadata: agent('note') },
      {
        cell_type: 'code',
        id: 'c1',
        source: 'const rows = [1, 2, 3];\nrows.length',
        execution_count: 1,
        metadata: agent('executed', {
          history: [{ source: 'const rows = [1];', by: 'claude-code', at: '2026-11-19T09:00:00Z' }],
        }),
        outputs: [
          {
            output_type: 'execute_result',
            execution_count: 1,
            data: { 'text/plain': '3' },
            metadata: {},
          },
        ],
      },
      { cell_type: 'markdown', id: 'p1', source: 'A person’s remark', metadata: {} },
    ],
  };
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook));
});

test.afterEach(async () => {
  await removeFromServer(FILE);
});

test('fits a phone: no sideways scroll and 44 px buttons', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 800 });
  await openWithToken(page);
  // The sidebar starts closed at this width and floats when shown; its
  // entry opens the file. Closed, it is still in the page, off to the side,
  // so `isVisible` can't tell whether to open it: open it always.
  await page.getByRole('button', { name: 'Show Sidebar' }).click();
  await sidebarItem(page, 'Journal phone e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal).toBeVisible();
  const overflow = await journal.evaluate(el => el.scrollWidth - el.clientWidth);
  expect(overflow).toBeLessThanOrEqual(0);
  // The earlier-versions panel stays inside the page.
  await journal.getByRole('button', { name: /Revision 2/ }).click();
  const panel = journal.getByRole('region', { name: 'Earlier versions' });
  await expect(panel).toBeVisible();
  const box = await panel.boundingBox();
  expect(box!.x).toBeGreaterThanOrEqual(0);
  expect(box!.x + box!.width).toBeLessThanOrEqual(390);
  expect(await journal.evaluate(el => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);
  expect(
    await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth),
  ).toBeLessThanOrEqual(0);
  await journal.getByRole('button', { name: /Revision 2/ }).click();
  // The composer is two buttons until one is used (#816).
  await expect(journal.getByRole('textbox', { name: 'Write to the journal' })).toHaveCount(0);
  for (const name of ['Add note', 'Ask the agent', 'Open as Notebook']) {
    const box = await journal.getByRole('button', { name }).boundingBox();
    expect(box!.height).toBeGreaterThanOrEqual(44);
  }
});

test('writes a note from the phone composer, which collapses again (#816)', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 800 });
  await openWithToken(page);
  await page.getByRole('button', { name: 'Show Sidebar' }).click();
  await sidebarItem(page, 'Journal phone e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  const add = journal.getByRole('button', { name: 'Add note' });
  const ask = journal.getByRole('button', { name: 'Ask the agent' });
  // Side by side, across the width.
  const [a, b] = [(await add.boundingBox())!, (await ask.boundingBox())!];
  expect(Math.abs(a.y - b.y)).toBeLessThan(1);
  expect(a.width + b.width).toBeGreaterThan(390 * 0.8);

  await add.click();
  const field = journal.getByRole('textbox', { name: 'Write to the journal' });
  await expect(field).toBeFocused();
  await expect(field).toHaveAttribute('placeholder', 'A note for the journal');
  await field.fill('Saw it on the phone');
  // Cancel keeps the draft for the next time.
  await journal.getByRole('button', { name: 'Cancel' }).click();
  await expect(field).toHaveCount(0);
  await add.click();
  await expect(field).toHaveValue('Saw it on the phone');
  await journal.getByRole('button', { name: 'Add Note' }).click();
  const cells = journal.getByRole('article');
  await expect(cells).toHaveCount(4);
  await expect(cells.nth(3)).toContainText('Saw it on the phone');
  await expect(field).toHaveCount(0);
  await expect(add).toBeVisible();
});
