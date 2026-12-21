// TypeScript language features (#676) and in-app kernel offline persistence (#668) on WebKit.
import { expect, test } from '@playwright/test';
import {
  outputs,
  removeFromServer,
  waitForIdle,
  waitForReady,
  watchServiceWorker,
} from './helpers';
import { openNewBrowserNotebook, openNewServerNotebook, runPaletteCommand } from './webkit-helpers';

test.use({ serviceWorkers: 'allow' });

test.afterEach(async () => {
  await removeFromServer('Untitled.ipynb');
});

for (const mode of ['server', 'browser'] as const) {
  test(`signature help + Escape keeps edit mode, F12 goes to definition, and F2 renames across cells on ${mode} kernel (#676)`, async ({
    page,
  }) => {
    if (mode === 'server') {
      await openNewServerNotebook(page);
    } else {
      await openNewBrowserNotebook(page);
    }

    // Cell 0: function definition.
    const cell0 = page.locator('.jp-Cell .cm-content').first();
    await cell0.click();
    await page.keyboard.insertText(
      'function orbit(name: string, days: number): string { return `${name}:${days}`; }',
    );
    await page.keyboard.press('Shift+Enter');
    await waitForIdle(page);

    // Cell 1: signature help via `orbit(` (retry once TS finishes cold-starting).
    const cell1 = page.locator('.jp-Cell .cm-content').nth(1);
    await cell1.click();
    const sigTooltip = page.locator('.cm-signature-help');
    await expect(async () => {
      await page.keyboard.press('ControlOrMeta+a');
      await page.keyboard.press('Backspace');
      await page.keyboard.type('orbit(');
      await expect(sigTooltip).toBeVisible({ timeout: 2_000 });
    }).toPass({ timeout: 30_000 });
    await expect(sigTooltip).toContainText('name: string');
    await expect(cell1.locator('..')).toBeVisible();

    // Escape closes signature help WITHOUT leaving edit mode.
    await page.keyboard.press('Escape');
    await expect(sigTooltip).toHaveCount(0);
    const stillFocused = await page.evaluate(
      () => document.activeElement?.closest('.cm-editor') !== null,
    );
    expect(stillFocused).toBe(true);

    // Finish call, commit cell 1, and move onto `orbit` identifier to test F12 + F2.
    await page.keyboard.insertText('"Io", 1.77);');
    await page.keyboard.press('Home');
    await page.keyboard.press('ArrowRight');

    // F12 jumps back to definition in cell 0.
    await page.keyboard.press('F12');
    await expect(page.locator('.jp-Cell').first()).toHaveClass(/jp-mod-active/);

    // F2 opens rename prompt and renames both declaration and call site.
    await page.keyboard.press('F2');
    const renameInput = page.locator('.rename-prompt input');
    await expect(renameInput).toBeVisible();
    await renameInput.fill('spin');
    await renameInput.press('Enter');

    await expect(cell0).toContainText('function spin(');
    await expect(cell1).toContainText('spin("Io", 1.77);');

    // Run all cells so the renamed definition in cell 0 executes before the new call in cell 2.
    await cell1.click();
    await runPaletteCommand(page, 'Insert Code Cell');
    const cell2 = page.locator('.jp-Cell .cm-content').nth(2);
    await cell2.click();
    await page.keyboard.insertText('spin("Europa", 3.55)');
    await runPaletteCommand(page, 'Run All Cells');
    await waitForIdle(page);
    await expect(outputs(page).filter({ hasText: 'Europa:3.55' })).toBeVisible();
  });
}

for (const mode of ['server', 'browser'] as const) {
  test(`⌘-click goes to the definition, ⌘Z undoes a rename in one cell only, and F2 on a global shows a notice on ${mode} kernel (#399)`, async ({
    page,
  }) => {
    if (mode === 'server') {
      await openNewServerNotebook(page);
    } else {
      await openNewBrowserNotebook(page);
    }
    const cells = page.locator('.jp-Cell');
    const code = (n: number) => page.locator('.jp-Cell .cm-content').nth(n);

    await code(0).click();
    await page.keyboard.insertText('const moon = "Io";');
    await page.keyboard.press('Shift+Enter');
    await waitForIdle(page);
    // The language service answers once the kernel does: retry the first ask.
    await code(1).click();
    await page.keyboard.insertText('moon.length');
    await page.keyboard.press('Escape');
    await runPaletteCommand(page, 'Insert Code Cell');
    await code(2).click();
    await page.keyboard.insertText('process');
    await expect(cells).toHaveCount(3);

    // ⌘-click (Ctrl-click off the Mac) on `moon` in the later cell selects the
    // definition in the first cell.
    const usage = cells.nth(1).locator('.cm-line').first();
    await expect(async () => {
      await usage.click({ position: { x: 12, y: 8 }, modifiers: ['ControlOrMeta'] });
      await expect(cells.first()).toHaveClass(/jp-mod-active/, { timeout: 2_000 });
    }).toPass({ timeout: 30_000 });
    await expect.poll(() => page.evaluate(() => window.getSelection()?.toString())).toBe('moon');

    // F2 renames in both cells; the cursor is on the declaration in cell 0.
    await page.keyboard.press('F2');
    const renameInput = page.locator('.rename-prompt input');
    await expect(renameInput).toBeVisible();
    await renameInput.fill('planet');
    await renameInput.press('Enter');
    await expect(code(0)).toContainText('const planet = "Io";');
    await expect(code(1)).toContainText('planet.length');

    // ⌘Z in the first cell undoes that cell only.
    await code(0).click();
    await page.keyboard.press('ControlOrMeta+z');
    await expect(code(0)).toContainText('const moon = "Io";');
    await expect(code(1)).toContainText('planet.length');

    // A global the kernel owns can't be renamed: a notice, and nothing changes.
    await code(2).click();
    await page.keyboard.press('Home');
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('F2');
    await expect(renameInput).toBeVisible();
    await renameInput.fill('proc');
    await renameInput.press('Enter');
    await expect(page.getByText(/Can.t rename/)).toBeVisible({ timeout: 30_000 });
    await expect(page.locator('.rename-prompt')).toHaveCount(0);
    await expect(code(2)).toHaveText('process');
    await expect(code(0)).toContainText('const moon = "Io";');
    await expect(code(1)).toContainText('planet.length');
  });
}

test('in-app browser kernel shows TS2322 diagnostics on hover and keeps TypeScript tools working offline after reload (#668)', async ({
  page,
  context,
}) => {
  // A worker keeps the controller its page had when it started, so a language
  // worker started before Workbox's worker controls the page fetches TypeScript
  // past it. The page warms `kernel-typescript` once the controller arrives
  // (#1333). Hold the service worker's script until typed help has started, so
  // this test always takes that path.
  let releaseServiceWorker!: () => void;
  const serviceWorkerHeld = new Promise<void>(resolve => (releaseServiceWorker = resolve));
  await context.route('**/sw.js', async route => {
    await serviceWorkerHeld;
    await route.continue();
  });
  await watchServiceWorker(page);
  await openNewBrowserNotebook(page);

  // Start the in-app worker by running a typed binding first, matching real notebook editing.
  const cell0 = page.locator('.jp-Cell .cm-content').first();
  await cell0.click();
  await page.keyboard.type('const n: number = 1;');
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);

  const cell1 = page.locator('.jp-Cell .cm-content').nth(1);
  await cell1.click();
  // Inserted whole, not typed key by key: a lint pass over a partly typed line
  // marks other errors (TS2304 on `cons`), and the hover below could find one
  // of those. The mark is the one over `badMoon`, where TS2322 lies.
  await page.keyboard.insertText('const badMoon: string = n;');

  const lintMark = page
    .locator('.jp-Cell')
    .nth(1)
    .locator('.cm-lintRange-error', { hasText: 'badMoon' })
    .first();
  await expect(lintMark).toBeVisible({ timeout: 60_000 });
  await lintMark.hover();
  await expect(page.locator('.cm-tooltip-lint')).toContainText(
    "Type 'number' is not assignable to type 'string'",
  );
  // The language worker started while nothing controlled the page.
  expect(await page.evaluate(() => navigator.serviceWorker.controller === null)).toBe(true);
  releaseServiceWorker();

  // Wait for Workbox Service Worker controller + settled `kernel-typescript` Cache Storage assets.
  await expect
    .poll(() =>
      page.evaluate(async () => {
        await navigator.serviceWorker.ready;
        if (!navigator.serviceWorker.controller) return false;
        if (!(await caches.has('kernel-typescript'))) return false;
        const cache = await caches.open('kernel-typescript');
        const firstKeys = await cache.keys();
        const urls = firstKeys.map(req => new URL(req.url).pathname);
        const hasCore =
          urls.some(u => u.endsWith('/typescript.js')) &&
          urls.some(u => u.endsWith('/lib.es5.d.ts')) &&
          urls.some(u => u.endsWith('/lib.esnext.d.ts')) &&
          urls.some(u => u.endsWith('/runtime/display.d.mts'));
        if (!hasCore) return false;
        await new Promise(r => setTimeout(r, 250));
        return (await cache.keys()).length === firstKeys.length;
      }),
    )
    .toBe(true);

  await context.setOffline(true);
  try {
    await page.reload();
    await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
      timeout: 60_000,
    });
    await page.getByRole('button', { name: 'New Notebook' }).first().click();
    await expect(page.locator('.jp-Cell')).toHaveCount(1);
    await waitForReady(page);

    const offlineCell0 = page.locator('.jp-Cell .cm-content').first();
    await offlineCell0.click();
    await page.keyboard.type('const offN: number = 99;');
    await page.keyboard.press('Shift+Enter');
    await waitForIdle(page);

    const offlineCell1 = page.locator('.jp-Cell .cm-content').nth(1);
    // As above: the whole line at once, and the mark over `offMoon`. The
    // nightly WebKit run at 943d343 hovered a stale TS2304 mark on `cons` left by
    // a lint pass over the half-typed line.
    const offlineLint = page
      .locator('.jp-Cell')
      .nth(1)
      .locator('.cm-lintRange-error', { hasText: 'offMoon' })
      .first();
    await expect(async () => {
      await offlineCell1.click();
      await page.keyboard.press('ControlOrMeta+a');
      await page.keyboard.press('Backspace');
      await page.keyboard.insertText('const offMoon: string = offN;');
      await expect(offlineLint).toBeVisible({ timeout: 10_000 });
    }).toPass({ timeout: 60_000 });
    await offlineLint.hover();
    await expect(page.locator('.cm-tooltip-lint')).toContainText(
      "Type 'number' is not assignable to type 'string'",
    );

    // Signature help also keeps working offline from the cached compiler.
    await expect(async () => {
      await page.keyboard.press('ControlOrMeta+a');
      await page.keyboard.press('Backspace');
      await page.keyboard.insertText('function track(id: number): number { return id; }\n');
      await page.keyboard.type('track(');
      await expect(page.locator('.cm-signature-help')).toBeVisible({ timeout: 2_000 });
    }).toPass({ timeout: 30_000 });
    await expect(page.locator('.cm-signature-help')).toContainText('id: number');
  } finally {
    await context.setOffline(false);
  }
});
