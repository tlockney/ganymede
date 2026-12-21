// Open Example Notebooks (#414): the examples are copied into a new folder,
// the first opens, and their saved outputs show as trusted, with no Trust
// Notebook, in the browser's storage and on a server, which signs them.
import { expect, type Page, test } from '@playwright/test';
import {
  openWithToken,
  outputs,
  removeFromServer,
  runAll,
  sidebarItem,
  statusLine,
  useThisBrowser,
  waitForIdle,
  waitForReady,
} from './helpers';

async function openExamples(page: Page) {
  await page.getByRole('button', { name: 'Open Example Notebooks' }).click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await expect(page.getByRole('heading', { name: 'Start Here' }).first()).toBeVisible();
  await waitForReady(page);
}

/** The saved outputs render as a trusted notebook's do. */
async function expectTrustedOutputs(page: Page) {
  await expect(page.getByTitle('Trust Notebook')).toHaveCount(0);
  // SVG drawn by a cell, shown as an image.
  await expect(page.locator('[data-mime-type="image/svg+xml"]').first()).toBeVisible();
  // HTML, in a sandboxed frame: only trusted outputs get one.
  const frame = page.locator('[data-mime-type="text/html"] iframe').first();
  await expect(frame.contentFrame().getByText('Galilean moons')).toBeVisible();
}

test('the examples open, trusted, and run in this browser', async ({ page }) => {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });

  await openExamples(page);
  await expectTrustedOutputs(page);
  // Every notebook is in the new folder.
  await expect(sidebarItem(page, 'Examples')).toBeVisible();

  // The first code cell runs on the in-page kernel it asks for.
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);
  await expect(statusLine(page)).toHaveAccessibleName(/ · TypeScript \(cdp-kernel\)$/);
  await expect(
    outputs(page).filter({ hasText: "[ 'Io', 'Europa', 'Ganymede', 'Callisto' ]" }),
  ).toBeVisible();

  // The browser's storage keeps the file's lines split: every SVG still
  // draws, including Graphviz's, which starts with an XML prolog.
  await page.goto(`/?open=${encodeURIComponent('Examples/03 Charts and Diagrams.ipynb')}`);
  const svgs = page.locator('[data-mime-type="image/svg+xml"] img');
  await expect(svgs).toHaveCount(6, { timeout: 60_000 });
  await expect
    .poll(() => svgs.evaluateAll(imgs => imgs.map(i => (i as HTMLImageElement).naturalWidth > 0)))
    .toEqual([true, true, true, true, true, true]);
});

// The server's folder is shared with the other specs: leave it as it was.
test.afterAll(() => removeFromServer('Examples'));

test('the examples are signed on a server, so they stay trusted', async ({ page }) => {
  await openWithToken(page);
  await openExamples(page);
  await expectTrustedOutputs(page);
  // Read back from the server: its signature, not the page's flags.
  await page.reload();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await expectTrustedOutputs(page);
});

/** Opens one example in this browser's storage, after Open Example Notebooks made them. */
async function openExample(page: Page, name: string) {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });
  await openExamples(page);
  await page.goto(`/?open=${encodeURIComponent(`Examples/${name}.ipynb`)}`);
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
}

// The saved React, Preact and Lit output load their framework from esm.sh. Only
// react is in node_modules (no preact or lit), so the CDN cannot be vendored
// and the test runs only where E2E_NETWORK=1: the nightly WebKit run
// (web-e2e-webkit.yml) sets it on a step of its own for this test (#1432); the
// rest of that run and the required CI job stay offline.
test('07 UI Frameworks: the React table sorts, the Preact counter counts, the Lit moon moves', async ({
  page,
}) => {
  test.skip(process.env.E2E_NETWORK !== '1', 'needs the network (esm.sh); set E2E_NETWORK=1');
  test.setTimeout(180_000);
  await openExample(page, '07 UI Frameworks');
  // Saved outputs, trusted: no Trust Notebook, and a frame for each.
  await expect(page.getByTitle('Trust Notebook')).toHaveCount(0);
  const frames = page.locator('[data-mime-type="text/html"] iframe');
  await expect(frames).toHaveCount(4, { timeout: 60_000 });

  const react = frames.nth(1).contentFrame();
  const firstRow = react.locator('tbody tr').first();
  await expect(firstRow).toContainText('Io', { timeout: 90_000 });
  await react.getByRole('button', { name: 'Radius', exact: true }).click();
  await expect(firstRow).toContainText('Europa');
  await react.getByRole('button', { name: 'Name', exact: true }).click();
  await expect(firstRow).toContainText('Callisto');

  const preact = frames.nth(2).contentFrame();
  const count = preact.locator('strong');
  await expect(count).toHaveText('4', { timeout: 90_000 });
  await preact.getByRole('button', { name: '+' }).click();
  await preact.getByRole('button', { name: '+' }).click();
  await expect(count).toHaveText('6');
  await preact.getByRole('button', { name: '−' }).click();
  await expect(count).toHaveText('5');

  // The Lit moon goes around: its small circle changes place over time.
  const lit = frames.nth(3).contentFrame();
  const moon = lit.locator('moon-phase').locator('circle').nth(2);
  await expect(moon).toBeAttached({ timeout: 90_000 });
  const at = () => moon.evaluate(el => `${el.getAttribute('cx')},${el.getAttribute('cy')}`);
  const start = await at();
  await expect.poll(at, { timeout: 15_000 }).not.toBe(start);
});

test('08 Device runs top to bottom in the browser with no cell failing', async ({ page }) => {
  test.setTimeout(240_000);
  await openExample(page, '08 Device');
  await runAll(page);
  await waitForIdle(page, 180_000);
  const cells = page.locator('.jp-CodeCell');
  const total = await cells.count();
  expect(total).toBeGreaterThan(10);
  // Every cell ran, and none threw.
  await expect(
    page.locator('.jp-CodeCell .jp-InputPrompt').filter({ hasText: /\[\s*\]/ }),
  ).toHaveCount(0);
  await expect(
    page.locator('.jp-OutputArea-output[data-mime-type="application/vnd.jupyter.stderr"]'),
  ).toHaveCount(0);
  await expect(
    page.locator('.jp-OutputArea-output').filter({ hasText: /Error|Exception/ }),
  ).toHaveCount(0);
  // The calls that can't work here say so.
  await expect(
    outputs(page)
      .filter({ hasText: /No device here\.|doesn't offer|isn't available/ })
      .first(),
  ).toBeVisible();
});
