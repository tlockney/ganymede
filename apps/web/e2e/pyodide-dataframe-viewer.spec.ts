// A pandas DataFrame on the in-page Pyodide kernel in the expanded Variables
// viewer (#1310, #1202): the kernel's inspector gives the frame a
// `application/vnd.dataresource+json` bundle, so the viewer opens it in the
// interactive Table view, and its Raw view shows pandas' own HTML. A notebook
// made in the app is trusted, so that HTML is in the sandboxed output frame;
// the untrusted, sanitized path is in variable-viewer.spec.ts (#1253).
// Needs no server, only the production build, like pyodide-kernel.spec.ts.
import { expect, test } from '@playwright/test';
import { statusLine, toolbarMenu, useThisBrowser, waitForIdle, waitForReady } from './helpers';
import { row } from './inspector-helpers';

test.use({ serviceWorkers: 'allow' });

test('shows a pandas DataFrame in Table and Raw (#1310)', async ({ page }) => {
  test.setTimeout(240_000);
  await page.setViewportSize({ width: 1280, height: 800 });

  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });

  const cell = page.locator('.jp-CodeCell').first();
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(
    [
      'import pandas as pd',
      'moons = pd.DataFrame({',
      '    "moon": ["Io", "Europa", "Ganymede", "Callisto"],',
      '    "radius_km": [1821.6, 1560.8, 2634.1, 2410.3],',
      '})',
      'moons.shape',
    ].join('\n'),
  );
  await page.keyboard.press('Shift+Enter');
  await expect(cell.locator('.jp-OutputArea-output').filter({ hasText: '(4, 2)' })).toBeVisible({
    timeout: 120_000,
  });
  await waitForIdle(page, 60_000);
  // Made here and run here: nothing for the person to trust.
  await expect(page.getByTitle('Trust Notebook')).toHaveCount(0);

  await toolbarMenu(page, 'More', 'Show Variables');
  const view = page.getByRole('complementary', { name: 'Variables' });
  const tree = view.getByRole('treegrid', { name: 'Variables', exact: true });
  await expect(row(tree, 'moons')).toBeVisible({ timeout: 30_000 });
  await row(tree, 'moons').first().hover();
  const open = view.getByRole('button', { name: 'Open moons in modal' }).first();
  await expect(open).toBeVisible();
  await open.click();
  const dialog = page.getByRole('dialog', { name: 'moons' });
  await expect(dialog).toBeVisible();

  // Table: the interactive table, with the frame's columns and its four rows.
  const tableButton = dialog.getByRole('button', { name: 'Table', exact: true });
  await expect(tableButton).toHaveAttribute('aria-pressed', 'true', { timeout: 30_000 });
  const table = dialog.locator('.expanded-table-host table');
  await expect(table.locator('thead .gm-table-name')).toHaveText(['moon', 'radius_km'], {
    timeout: 30_000,
  });
  const rows = table.locator('tbody tr');
  await expect(rows).toHaveCount(4);
  await expect(rows.nth(2).locator('td')).toHaveText(['Ganymede', '2634.1']);
  // Sorting by radius: smallest first, then largest first.
  const byRadius = table.getByRole('button', { name: /^radius_km/ });
  await byRadius.click();
  await expect(rows.first().locator('td').first()).toHaveText('Europa');
  await byRadius.click();
  await expect(rows.first().locator('td').first()).toHaveText('Ganymede');

  // Raw: pandas' HTML table, in the sandboxed frame that can't reach the app.
  const title = await page.title();
  await dialog.getByRole('button', { name: 'Raw', exact: true }).click();
  await expect(dialog.locator('.variable-modal-raw-kind')).toHaveText('HTML', {
    timeout: 30_000,
  });
  const frame = dialog.locator('iframe.gn-OutputFrame');
  await expect(frame).toHaveAttribute('sandbox', /allow-scripts/);
  await expect(frame).not.toHaveAttribute('sandbox', /allow-same-origin/);
  const html = frame.contentFrame().locator('table.dataframe');
  await expect(html.locator('thead th')).toContainText(['moon', 'radius_km']);
  await expect(html.locator('tbody tr')).toHaveCount(4);
  await expect(html.locator('tbody tr').nth(2)).toContainText('Ganymede');
  expect(await page.title()).toBe(title);
});
