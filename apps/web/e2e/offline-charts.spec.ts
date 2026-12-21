// jupyter.chart in the browser kernel draws with no network (ganymede#747,
// decision 7): the app serves vega, vega-lite and linkedom itself
// (scripts/kernel-modules.ts) and maps cdp-kernel's specifiers to them.
// And nothing fetches DuckDB until something uses it (#794).
import { expect, test } from '@playwright/test';
import { useThisBrowser, waitForReady } from './helpers';

test('a chart draws with the CDN unreachable', async ({ page }) => {
  const cdn: string[] = [];
  await page.context().route(/^https:\/\/esm\.sh\//, route => {
    cdn.push(route.request().url());
    return route.abort();
  });
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  await page.locator('.jp-CodeCell').last().locator('.cm-content').click();
  await page.keyboard.insertText(
    'jupyter.chart({ mark: "bar", data: { values: [{ a: "x", b: 1 }, { a: "y", b: 2 }] }, encoding: { x: { field: "a" }, y: { field: "b", type: "quantitative" } } })',
  );
  await page.keyboard.press('Shift+Enter');
  await expect(page.locator('[data-mime-type="image/svg+xml"] img').first()).toBeVisible({
    timeout: 60_000,
  });
  expect(cdn).toEqual([]);
});

// #794: the page used to fetch DuckDB's 36 MB from jsDelivr on its first visit
// online, whether or not anything used it.
test('TypeScript and a chart run with no network, and nothing asks for DuckDB', async ({
  page,
}) => {
  const away: string[] = [];
  await page.context().route(
    url => !['127.0.0.1', 'localhost'].includes(url.hostname),
    route => {
      away.push(route.request().url());
      return route.abort();
    },
  );
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  const cell = page.locator('.jp-CodeCell').first();
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText('const answer: number = 6 * 7;\nanswer');
  await page.keyboard.press('Shift+Enter');
  await expect(cell.locator('.jp-OutputArea-output')).toHaveText('42', { timeout: 60_000 });

  await page.locator('.jp-CodeCell').last().locator('.cm-content').click();
  await page.keyboard.insertText(
    'jupyter.chart({ mark: "bar", data: { values: [{ a: "x", b: 1 }] }, encoding: { x: { field: "a" }, y: { field: "b", type: "quantitative" } } })',
  );
  await page.keyboard.press('Shift+Enter');
  await expect(page.locator('[data-mime-type="image/svg+xml"] img').first()).toBeVisible({
    timeout: 60_000,
  });
  // The old page fetched DuckDB as it loaded, long before this.
  expect(away).toEqual([]);
  expect(
    await page.evaluate(async () => (await caches.keys()).filter(n => n.startsWith('duckdb-'))),
  ).toEqual([]);
});

// #1386: a Vega-Lite mime bundle (what altair emits) draws as a chart in the
// app, in the dark theme, with nothing fetched.
test('a Vega-Lite display draws offline in the dark theme', async ({ page }) => {
  await page.emulateMedia({ colorScheme: 'dark' });
  const away: string[] = [];
  await page.context().route(
    url => !['127.0.0.1', 'localhost'].includes(url.hostname),
    route => {
      away.push(route.request().url());
      return route.abort();
    },
  );
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  await page.locator('.jp-CodeCell').last().locator('.cm-content').click();
  await page.keyboard.insertText(
    'await jupyter.display({ "application/vnd.vegalite.v5+json": { data: { values: [{ a: "x", b: 1 }, { a: "y", b: 2 }] }, mark: "bar", encoding: { x: { field: "a", type: "nominal" }, y: { field: "b", type: "quantitative" } } } }, { raw: true });',
  );
  await page.keyboard.press('Shift+Enter');
  const chart = page.locator('.jp-RenderedVega img');
  await expect(chart.first()).toBeVisible({ timeout: 60_000 });
  expect(
    await chart.first().evaluate(img => (img as HTMLImageElement).naturalWidth),
  ).toBeGreaterThan(0);
  // The SVG's text color is the dark theme's light text, not black.
  const svgText = await chart
    .first()
    .evaluate(async img => (await fetch((img as HTMLImageElement).src)).text());
  const color = /<svg[^>]*\scolor="([^"]+)"/.exec(svgText)?.[1] ?? '';
  // The app's text variable is a hex color (#f5f5f7 in the dark theme).
  const hex = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(color);
  expect(hex, `color="${color}"`).not.toBeNull();
  expect(Math.min(...hex!.slice(1).map(h => parseInt(h, 16)))).toBeGreaterThan(128);
  expect(away).toEqual([]);
});
