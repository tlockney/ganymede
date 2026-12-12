// The in-browser Pyodide Python kernel (#291): served from the app's own build
// under `pyodide/` (not precached by Workbox, cached on first use), with zero
// requests to jsDelivr or PyPI during startup or when importing bundled packages.
// Needs no server, only the production build.
import { expect, test, type Locator, type Page } from '@playwright/test';
import {
  outputs,
  statusLine,
  toolbarMenu,
  useThisBrowser,
  waitForIdle,
  waitForReady,
  waitForServiceWorker,
  watchServiceWorker,
} from './helpers';

test.use({ serviceWorkers: 'allow' });

const EXTERNAL_PY_HOSTS = /^https?:\/\/(cdn\.jsdelivr\.net|pypi\.org|files\.pythonhosted\.org)\//;

/** Appends a code cell at the end, types `code`, and runs it with Shift+Enter; returns that cell. */
async function runCell(page: Page, code: string, index: number): Promise<Locator> {
  const cell = page.locator('.jp-CodeCell').nth(index);
  await expect(cell).toBeVisible({ timeout: 30_000 });
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
  return cell;
}

test('runs Python (Pyodide) offline: execute, input(), matplotlib, ipywidgets, DriveFS, restart', async ({
  page,
}) => {
  test.setTimeout(240_000);

  const externalRequests: string[] = [];
  const pyodideFetched: string[] = [];

  // Monitor every request from page, Workers, and service worker.
  page.context().on('request', req => {
    const url = req.url();
    if (EXTERNAL_PY_HOSTS.test(url)) externalRequests.push(url);
    if (url.includes('/pyodide/')) pyodideFetched.push(url);
  });
  // Hard-block external Pyodide/PyPI hosts so any accidental fetch fails immediately.
  await page.context().route(EXTERNAL_PY_HOSTS, route => {
    externalRequests.push(route.request().url());
    return route.abort();
  });

  await watchServiceWorker(page);
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });

  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  // Pyodide files must NOT be in Workbox's precache or fetched before Python is selected.
  await waitForServiceWorker(page, { controlled: false });
  const precache = await page.evaluate(async () => {
    await navigator.serviceWorker.ready;
    const urls: string[] = [];
    for (const name of await caches.keys()) {
      for (const req of await (await caches.open(name)).keys()) urls.push(req.url);
    }
    const sw = await (await fetch('/sw.js')).text();
    return {
      pyodideCached: urls.filter(u => u.includes('/pyodide/')),
      inManifest: /pyodide\/pyodide-/.test(sw),
    };
  });
  expect(precache.pyodideCached).toEqual([]);
  expect(precache.inManifest).toBe(false);
  expect(pyodideFetched).toEqual([]);

  // Pick Python (Pyodide) from the status line kernel picker.
  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });

  // 1. Basic Python execution + variable persistence.
  const cell0 = await runCell(page, 'marker = "PYTHON_PYODIDE_MARKER"\nx = 1 + 1\nx', 0);
  await expect(cell0.locator('.jp-OutputArea-output').filter({ hasText: '2' })).toBeVisible({
    timeout: 120_000,
  });
  await waitForIdle(page, 60_000);

  const cell1 = await runCell(page, 'x * 21', 1);
  await expect(cell1.locator('.jp-OutputArea-output').filter({ hasText: '42' })).toBeVisible({
    timeout: 60_000,
  });
  await waitForIdle(page, 30_000);

  // 2. input() prompt & reply relayed through ServiceWorkerBridge.
  const cell2 = await runCell(page, 'moon = input("Moon: ")\nprint(f"Hello, {moon}!")', 2);
  const stdinInput = cell2.locator('.jp-Stdin-input');
  await expect(stdinInput).toBeVisible({ timeout: 30_000 });
  await expect(cell2.locator('.jp-Stdin-prompt')).toContainText('Moon:');
  await stdinInput.fill('Ganymede');
  await stdinInput.press('Enter');
  await expect(
    cell2.locator('.jp-OutputArea-output').filter({ hasText: 'Hello, Ganymede!' }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);

  // 3. matplotlib (+ numpy & pandas) producing image/png display output offline.
  const cell3 = await runCell(
    page,
    [
      'import numpy as np',
      'import pandas as pd',
      'import matplotlib.pyplot as plt',
      'df = pd.DataFrame({"x": np.arange(4), "y": np.arange(4) ** 2})',
      'plt.figure(figsize=(3, 2))',
      'plt.plot(df["x"], df["y"])',
      'plt.show()',
    ].join('\n'),
    3,
  );
  const plotImg = cell3.locator('.jp-OutputArea-output img[src^="data:image/png;base64,"]');
  await expect(plotImg).toBeVisible({ timeout: 90_000 });
  const naturalWidth = await plotImg.evaluate((img: HTMLImageElement) => img.naturalWidth);
  expect(naturalWidth).toBeGreaterThan(0);
  await waitForIdle(page, 30_000);

  // 4. ipywidgets IntSlider rendering and two-way interaction.
  const cell4 = await runCell(
    page,
    [
      'import ipywidgets as widgets',
      'slider = widgets.IntSlider(value=7, min=0, max=10, description="Level:")',
      'slider',
    ].join('\n'),
    4,
  );
  const sliderWidget = cell4.locator('.widget-slider');
  await expect(sliderWidget).toBeVisible({ timeout: 60_000 });
  await expect(sliderWidget.locator('.widget-label')).toHaveText('Level:');
  await expect(sliderWidget.locator('.widget-readout')).toHaveText('7');
  await waitForIdle(page, 30_000);

  // Move the slider handle right (7 -> 8) and confirm Python sees the updated value.
  const handle = sliderWidget.locator('.noUi-handle');
  await handle.focus();
  await page.keyboard.press('ArrowRight');
  await expect(sliderWidget.locator('.widget-readout')).toHaveText('8', { timeout: 10_000 });

  const cell5 = await runCell(page, 'slider.value', 5);
  await expect(cell5.locator('.jp-OutputArea-output').filter({ hasText: '8' })).toBeVisible({
    timeout: 30_000,
  });
  await waitForIdle(page, 30_000);

  // 5. Save the notebook to IndexedDB, then read it back from Python via DriveFS open().
  await page.keyboard.press('Escape');
  await toolbarMenu(page, 'More', 'Save');
  await expect(statusLine(page)).toHaveAccessibleName(/^Saved in this browser/, {
    timeout: 30_000,
  });

  const cell6 = await runCell(
    page,
    [
      'import json, os',
      'with open("Untitled.ipynb", encoding="utf-8") as f:',
      '    raw = f.read()',
      'nb = json.loads(raw)',
      'print(os.getcwd(), "PYTHON_PYODIDE_MARKER" in raw, len(nb["cells"]) >= 6)',
    ].join('\n'),
    6,
  );
  await expect(
    cell6.locator('.jp-OutputArea-output').filter({ hasText: '/drive True True' }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);

  // 6. Kernel restart clears variables cleanly.
  await page.keyboard.press('Escape');
  await toolbarMenu(page, 'More run actions', 'Restart Kernel');
  await waitForIdle(page, 120_000);

  const cell7 = await runCell(page, 'print("x_defined" if "x" in globals() else "x_cleared")', 7);
  await expect(cell7.locator('.jp-OutputArea-output').filter({ hasText: 'x_cleared' })).toBeVisible(
    { timeout: 90_000 },
  );
  await waitForIdle(page, 30_000);

  // Confirm Pyodide assets came from this app and were cached on first use, with ZERO external fetches.
  expect(pyodideFetched.some(u => u.endsWith('/pyodide.mjs'))).toBe(true);
  expect(pyodideFetched.some(u => u.includes('/pyodide-lock.json'))).toBe(true);
  expect(externalRequests).toEqual([]);

  const cachedPyodide = await page.evaluate(async () => {
    const cache = await caches.open('pyodide');
    return (await cache.keys()).map(r => r.url);
  });
  expect(cachedPyodide.some(u => u.endsWith('/pyodide.asm.wasm'))).toBe(true);

  // Keep `outputs` referenced to ensure standard output container exists.
  expect(await outputs(page).count()).toBeGreaterThan(0);
});
