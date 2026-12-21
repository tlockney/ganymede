// Interrupt for in-browser Pyodide Python kernels (#295):
// - When cross-origin isolated (COOP same-origin + COEP require-corp, as served
//   by `vite preview` and `npm run dev`), `GanymedePyodideKernel` passes a
//   SharedArrayBuffer to `pyodide.setInterruptBuffer`: interrupting `while True`
//   or `input()` raises `KeyboardInterrupt` in place and preserves kernel state.
// - When not cross-origin isolated (plain static server without COOP/COEP),
//   interrupt falls back to restarting the kernel with a notice explaining why,
//   and the kernel recovers cleanly for subsequent cells.
// - When cross-origin isolated but `SharedArrayBuffer` is missing, the kernel
//   takes the Comlink worker like a non-isolated page: cells run and interrupt
//   restarts the kernel (#1311).
import { existsSync, readFileSync, statSync } from 'node:fs';
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { dirname, extname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Locator, type Page } from '@playwright/test';
import {
  statusLine,
  useThisBrowser,
  waitForIdle,
  waitForReady,
  waitForServiceWorker,
  watchServiceWorker,
} from './helpers';

const HERE = dirname(fileURLToPath(import.meta.url));
const DIST = resolve(HERE, '..', 'dist');
const EXTERNAL_PY_HOSTS = /^https?:\/\/(cdn\.jsdelivr\.net|pypi\.org|files\.pythonhosted\.org)\//;

const MIME_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.json': 'application/json; charset=utf-8',
  '.webmanifest': 'application/manifest+json; charset=utf-8',
  '.woff2': 'font/woff2',
  '.wasm': 'application/wasm',
  '.zip': 'application/zip',
  '.whl': 'application/octet-stream',
};

/** Appends/fills code cell `index` and runs it with Shift+Enter; returns that cell. */
async function runCell(page: Page, code: string, index: number): Promise<Locator> {
  const cell = page.locator('.jp-CodeCell').nth(index);
  await expect(cell).toBeVisible({ timeout: 30_000 });
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
  return cell;
}

/** Opens a new browser notebook switched to the Python (Pyodide) kernel. */
async function openPyodideNotebook(page: Page, url: string) {
  await page.goto(url);
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });

  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });
}

/**
 * Serves `dist/` over HTTP with `extraHeaders` only. With none, the page has no
 * COOP/COEP, so `crossOriginIsolated` is false.
 */
async function startDistServer(
  extraHeaders: Record<string, string> = {},
): Promise<{ url: string; stop(): Promise<void> }> {
  const server: Server = createServer((req: IncomingMessage, res: ServerResponse) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const rel = parsed.pathname === '/' ? 'index.html' : parsed.pathname.replace(/^\/+/, '');
    const full = resolve(DIST, rel);
    if (
      (full !== DIST && !full.startsWith(`${DIST}/`)) ||
      !existsSync(full) ||
      !statSync(full).isFile()
    ) {
      res.writeHead(404).end('Not Found');
      return;
    }
    const contentType = MIME_TYPES[extname(full)] ?? 'application/octet-stream';
    res.writeHead(200, {
      'Content-Type': contentType,
      'Cache-Control': 'no-store',
      ...extraHeaders,
    });
    res.end(readFileSync(full));
  });

  await new Promise<void>(resolveListen => server.listen(0, '127.0.0.1', resolveListen));
  const address = server.address();
  if (!address || typeof address === 'string') {
    throw new Error('dist server failed to bind an ephemeral port');
  }

  return {
    url: `http://127.0.0.1:${address.port}`,
    stop: () =>
      new Promise<void>(resolveClose => {
        server.close(() => resolveClose());
        server.closeAllConnections();
      }),
  };
}

test.describe('cross-origin isolated Pyodide interrupt', () => {
  test.use({ serviceWorkers: 'allow' });

  test('interrupts while True and input() with KeyboardInterrupt in place and preserves state', async ({
    page,
  }) => {
    test.setTimeout(240_000);

    const externalRequests: string[] = [];
    const pageErrors: Error[] = [];
    page.on('pageerror', err => pageErrors.push(err));
    await page.context().route(EXTERNAL_PY_HOSTS, route => {
      externalRequests.push(route.request().url());
      return route.abort();
    });

    await watchServiceWorker(page);
    await openPyodideNotebook(page, '/');

    // Confirm COOP/COEP isolation holds on first load and once Workbox's
    // service worker claims the page (serving cached index.html on reload).
    await waitForServiceWorker(page);
    const isolation = await page.evaluate(async () => {
      await navigator.serviceWorker.ready;
      if (!navigator.serviceWorker.controller) {
        await new Promise<void>(resolve =>
          navigator.serviceWorker.addEventListener('controllerchange', () => resolve(), {
            once: true,
          }),
        );
      }
      return {
        isolated: self.crossOriginIsolated,
        hasSharedArrayBuffer: typeof SharedArrayBuffer === 'function',
        controlled: Boolean(navigator.serviceWorker.controller),
      };
    });
    expect(isolation.isolated).toBe(true);
    expect(isolation.hasSharedArrayBuffer).toBe(true);
    expect(isolation.controlled).toBe(true);

    // 1. Seed kernel state.
    const cell0 = await runCell(page, 'x = 42\nprint("READY", x)', 0);
    await expect(
      cell0.locator('.jp-OutputArea-output').filter({ hasText: 'READY 42' }),
    ).toBeVisible({ timeout: 120_000 });
    await waitForIdle(page, 60_000);

    // 2. Run an infinite loop, wait for Python to emit a marker so executeRequest
    //    has definitely started and cleared the interrupt buffer, then interrupt.
    const cell1 = await runCell(page, 'print("RUNNING", flush=True)\nwhile True:\n    pass', 1);
    await expect(cell1.locator('.jp-OutputArea-output').filter({ hasText: 'RUNNING' })).toBeVisible(
      { timeout: 30_000 },
    );
    const interruptBtn = page
      .locator('.toolbar')
      .getByRole('button', { name: 'Interrupt', exact: true });
    await expect(interruptBtn).toBeEnabled({ timeout: 10_000 });
    await interruptBtn.click();

    await expect(
      cell1.locator('.jp-OutputArea-output').filter({ hasText: 'KeyboardInterrupt' }),
    ).toBeVisible({ timeout: 30_000 });
    await waitForIdle(page, 30_000);
    // In-place interrupt keeps the kernel alive: no state-reset notice.
    await expect(page.getByRole('alert')).toHaveCount(0);

    // 3. Subsequent cell runs cleanly (interruptBuffer reset to 0) and sees x = 42.
    const cell2 = await runCell(page, 'print("STILL", x)', 2);
    await expect(
      cell2.locator('.jp-OutputArea-output').filter({ hasText: 'STILL 42' }),
    ).toBeVisible({ timeout: 30_000 });
    await waitForIdle(page, 30_000);

    // 4. Interrupting a cell blocked in input() raises KeyboardInterrupt and leaves state intact.
    const cell3 = await runCell(page, 'ans = input("Wait: ")\nprint("AFTER" + "_PROMPT", ans)', 3);
    await expect(cell3.locator('.jp-Stdin-input')).toBeVisible({ timeout: 30_000 });
    await expect(interruptBtn).toBeEnabled({ timeout: 10_000 });
    await interruptBtn.click();

    await expect(
      cell3.locator('.jp-OutputArea-output').filter({ hasText: 'KeyboardInterrupt' }),
    ).toBeVisible({ timeout: 30_000 });
    await expect(
      cell3.locator('.jp-OutputArea-output').filter({ hasText: 'AFTER_PROMPT' }),
    ).toHaveCount(0);
    await waitForIdle(page, 30_000);

    const cell4 = await runCell(page, 'print("AFTER_INPUT", x)', 4);
    await expect(
      cell4.locator('.jp-OutputArea-output').filter({ hasText: 'AFTER_INPUT 42' }),
    ).toBeVisible({ timeout: 30_000 });
    await waitForIdle(page, 30_000);

    // Confirm a reload served through Workbox's precache still stays cross-origin isolated.
    await page.reload();
    await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
    const afterReload = await page.evaluate(() => ({
      isolated: self.crossOriginIsolated,
      controlled: Boolean(navigator.serviceWorker.controller),
    }));
    expect(afterReload.isolated).toBe(true);
    expect(afterReload.controlled).toBe(true);

    expect(externalRequests).toEqual([]);
    expect(pageErrors).toEqual([]);
  });
});

test.describe('non-isolated Pyodide interrupt fallback', () => {
  test.use({ serviceWorkers: 'allow' });

  let server: { url: string; stop(): Promise<void> };

  test.beforeAll(async () => {
    server = await startDistServer();
  });

  test.afterAll(async () => {
    await server?.stop();
  });

  test('falls back to restarting the kernel with a notice and recovers cleanly', async ({
    page,
  }) => {
    test.setTimeout(240_000);

    const externalRequests: string[] = [];
    const pageErrors: Error[] = [];
    page.on('pageerror', err => pageErrors.push(err));
    await page.context().route(EXTERNAL_PY_HOSTS, route => {
      externalRequests.push(route.request().url());
      return route.abort();
    });

    await openPyodideNotebook(page, `${server.url}/`);
    expect(await page.evaluate(() => self.crossOriginIsolated)).toBe(false);

    // 1. Seed kernel state.
    const cell0 = await runCell(page, 'x = 42\nprint("BEFORE", x)', 0);
    await expect(
      cell0.locator('.jp-OutputArea-output').filter({ hasText: 'BEFORE 42' }),
    ).toBeVisible({ timeout: 120_000 });
    await waitForIdle(page, 60_000);

    // 2. Run an infinite loop, wait for Python to emit a marker, then click Interrupt.
    const cell1 = await runCell(page, 'print("RUNNING", flush=True)\nwhile True:\n    pass', 1);
    await expect(cell1.locator('.jp-OutputArea-output').filter({ hasText: 'RUNNING' })).toBeVisible(
      { timeout: 30_000 },
    );
    const interruptBtn = page
      .locator('.toolbar')
      .getByRole('button', { name: 'Interrupt', exact: true });
    await expect(interruptBtn).toBeEnabled({ timeout: 10_000 });
    await interruptBtn.click();

    // 3. Fallback restart notice explains cross-origin isolation wasn't active.
    const alert = page.getByRole('alert');
    await expect(alert).toContainText('Interrupting Python restarted the kernel.', {
      timeout: 30_000,
    });
    await expect(alert).toContainText(/cross-origin isolated/i);
    await expect(alert.getByRole('button', { name: 'Restart & Run All' })).toBeVisible();

    // 4. Restarted kernel comes back idle, notice stays visible, and new cells run cleanly.
    await waitForIdle(page, 120_000);
    await expect(alert).toContainText('Interrupting Python restarted the kernel.');

    const cell2 = await runCell(page, 'print("AFTER", "x" in globals())', 2);
    await expect(
      cell2.locator('.jp-OutputArea-output').filter({ hasText: 'AFTER False' }),
    ).toBeVisible({ timeout: 90_000 });
    await waitForIdle(page, 30_000);

    expect(externalRequests).toEqual([]);
    expect(pageErrors).toEqual([]);
  });
});

test.describe('isolated page without SharedArrayBuffer (#1311)', () => {
  test.use({ serviceWorkers: 'allow' });

  let server: { url: string; stop(): Promise<void> };

  test.beforeAll(async () => {
    server = await startDistServer({
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
    });
  });

  test.afterAll(async () => {
    await server?.stop();
  });

  test('runs cells on the Comlink worker and interrupt restarts the kernel', async ({ page }) => {
    test.setTimeout(240_000);

    const externalRequests: string[] = [];
    const pageErrors: Error[] = [];
    page.on('pageerror', err => pageErrors.push(err));
    await page.context().route(EXTERNAL_PY_HOSTS, route => {
      externalRequests.push(route.request().url());
      return route.abort();
    });
    // Browsers such as Safari can be isolated with no SharedArrayBuffer; remove it here.
    await page.addInitScript(() => {
      delete (globalThis as { SharedArrayBuffer?: unknown }).SharedArrayBuffer;
    });

    await openPyodideNotebook(page, `${server.url}/`);
    const isolation = await page.evaluate(() => ({
      isolated: self.crossOriginIsolated,
      sharedArrayBuffer: typeof SharedArrayBuffer,
    }));
    expect(isolation).toEqual({ isolated: true, sharedArrayBuffer: 'undefined' });

    const cell0 = await runCell(page, 'print("NO_SAB", 6*7)', 0);
    await expect(
      cell0.locator('.jp-OutputArea-output').filter({ hasText: 'NO_SAB 42' }),
    ).toBeVisible({ timeout: 120_000 });
    await waitForIdle(page, 60_000);

    // Without SharedArrayBuffer interrupt can't happen in place: it restarts the kernel.
    const cell1 = await runCell(page, 'print("RUNNING", flush=True)\nwhile True:\n    pass', 1);
    await expect(cell1.locator('.jp-OutputArea-output').filter({ hasText: 'RUNNING' })).toBeVisible(
      { timeout: 30_000 },
    );
    const interruptBtn = page
      .locator('.toolbar')
      .getByRole('button', { name: 'Interrupt', exact: true });
    await expect(interruptBtn).toBeEnabled({ timeout: 10_000 });
    await interruptBtn.click();
    await expect(page.getByRole('alert')).toContainText(
      'Interrupting Python restarted the kernel.',
      { timeout: 30_000 },
    );
    await waitForIdle(page, 120_000);

    // The restarted kernel runs cells again.
    const cell2 = await runCell(page, 'print("RECOVERED", 6*7)', 2);
    await expect(
      cell2.locator('.jp-OutputArea-output').filter({ hasText: 'RECOVERED 42' }),
    ).toBeVisible({ timeout: 90_000 });
    await waitForIdle(page, 30_000);

    expect(externalRequests).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  // Without the service worker the Comlink worker can't mount /drive. lite.ts
  // used to mount it on any isolated page, so cwd became /drive, which isn't a
  // directory, and every write failed with OSError 28.
  test.describe('with service workers blocked', () => {
    test.use({ serviceWorkers: 'block' });

    test('starts in /home/pyodide and writes files in memory', async ({ page }) => {
      test.setTimeout(240_000);

      const externalRequests: string[] = [];
      const pageErrors: Error[] = [];
      page.on('pageerror', err => pageErrors.push(err));
      await page.context().route(EXTERNAL_PY_HOSTS, route => {
        externalRequests.push(route.request().url());
        return route.abort();
      });
      await page.addInitScript(() => {
        delete (globalThis as { SharedArrayBuffer?: unknown }).SharedArrayBuffer;
      });

      await openPyodideNotebook(page, `${server.url}/`);
      expect(
        await page.evaluate(
          () => 'serviceWorker' in navigator && navigator.serviceWorker.controller,
        ),
      ).toBeFalsy();

      const cell0 = await runCell(
        page,
        [
          'import os',
          'print("CWD", os.getcwd())',
          'with open("x1311.txt", "w") as f:',
          '    f.write("hello")',
          'print("WROTE", open("x1311.txt").read(), "x1311.txt" in os.listdir("."))',
        ].join('\n'),
        0,
      );
      const output = cell0.locator('.jp-OutputArea-output');
      await expect(output.filter({ hasText: 'WROTE hello True' })).toBeVisible({
        timeout: 120_000,
      });
      await expect(output.filter({ hasText: 'CWD /home/pyodide' })).toBeVisible();
      await expect(output.filter({ hasText: 'OSError' })).toHaveCount(0);
      await waitForIdle(page, 60_000);

      expect(externalRequests).toEqual([]);
      expect(pageErrors).toEqual([]);
    });
  });
});
