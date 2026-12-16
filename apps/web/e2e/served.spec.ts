// The build served by Ganymede itself (`ganymede serve --static-dir dist`),
// on the server's origin: the printed token URL becomes a login cookie, and
// the app connects on it, saving through the `_xsrf` cookie the server sets.
import { copyFileSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { FIXTURE, GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import {
  openNotebook,
  outputs,
  removeFromServer,
  statusLine,
  waitForServiceWorker,
  watchServiceWorker,
} from './helpers';

test.use({ serviceWorkers: 'allow' });

const COPY = 'Served by Ganymede.ipynb';

test.beforeEach(() => {
  const fixtures = join(dirname(fileURLToPath(import.meta.url)), 'fixtures');
  copyFileSync(join(fixtures, FIXTURE), join(ROOT_DIR, COPY));
});
test.afterEach(() => removeFromServer(COPY));

test('opens from the URL ganymede serve prints, runs a cell and saves', async ({ page }) => {
  await page.goto(`${GANYMEDE_URL}/?token=${TOKEN}`);
  // The server took the token; the app connected on the cookie, no sheet.
  expect(new URL(page.url()).search).toBe('');
  await expect(page.getByText('Where should kernels run?')).toHaveCount(0);

  await openNotebook(page, COPY);
  // Opening it to read starts no kernel; the first run does.
  await expect(statusLine(page).locator('.status-dot')).toHaveClass(/\bs-none\b/);
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await expect(
    outputs(page).filter({ hasText: 'Ganymede is the largest moon in the solar system' }),
  ).toBeVisible();
  await page.keyboard.press('ControlOrMeta+s');

  await expect
    .poll(() => readFileSync(join(ROOT_DIR, COPY), 'utf8'))
    .toContain('Ganymede is the largest moon in the solar system');
});

// kernel.html opened in a browser, on the origin the notebook page's
// service worker controls. With a query, the precache missed it and the
// navigation fallback loaded the notebook app in its place, which once
// kept the Apple apps' kernel from starting (#518; since #557 their
// kernel web view has its own store, which no worker controls).
test('serves the kernel page, not the app, under the service worker', async ({ page }) => {
  await watchServiceWorker(page);
  await page.goto(`${GANYMEDE_URL}/?token=${TOKEN}`);
  await waitForServiceWorker(page);
  for (const path of ['/kernel.html', `/kernel.html?token=${TOKEN}`]) {
    await page.goto(`${GANYMEDE_URL}${path}`);
    await expect(page).toHaveTitle('Ganymede kernels');
    await expect
      .poll(() =>
        page.evaluate(() => typeof (window as { ganymedeKernelHost?: unknown }).ganymedeKernelHost),
      )
      .toBe('object');
  }

  // A kernel runs there, its Worker and chunks served through the worker.
  const posted: { op: string; json?: string }[] = [];
  await page.exposeFunction('toSwift', (m: { op: string; json?: string }) => posted.push(m));
  await page.evaluate(() => {
    (window as unknown as { webkit: unknown }).webkit = {
      messageHandlers: {
        kernelHost: {
          postMessage: (m: unknown) =>
            (window as unknown as { toSwift(m: unknown): void }).toSwift(
              JSON.parse(JSON.stringify(m)),
            ),
        },
      },
    };
  });
  const msgId = crypto.randomUUID();
  const execute = {
    header: {
      msg_id: msgId,
      msg_type: 'execute_request',
      session: 'e2e',
      username: '',
      date: new Date().toISOString(),
      version: '5.3',
    },
    parent_header: {},
    metadata: {},
    content: { code: '"Io".toUpperCase()', silent: false, store_history: true },
    buffers: [],
  };
  await page.evaluate(execute => {
    const host = (window as unknown as { ganymedeKernelHost: { deliver(m: unknown): void } })
      .ganymedeKernelHost;
    host.deliver({ kernel: 'k1', op: 'start', run: 1 });
    host.deliver({ kernel: 'k1', op: 'send', channel: 'shell', json: JSON.stringify(execute) });
  }, execute);
  await expect
    .poll(
      () =>
        posted
          .filter(m => m.json)
          .map(
            m =>
              JSON.parse(m.json!) as {
                parent_header: { msg_id?: string };
                content: { data?: Record<string, string> };
              },
          )
          .find(m => m.parent_header.msg_id === msgId && m.content.data)?.content.data?.[
          'text/plain'
        ],
      { timeout: 60_000 },
    )
    .toContain('IO');
});

// kernel.html names its hashed chunks, so a browser that cached it kept an
// old kernel after an update (#647): the server has it revalidated every
// time, and lets the hashed files under /assets stay in the cache.
test('kernel.html is revalidated each time, while hashed assets are cacheable', async ({
  request,
}) => {
  const url = `${GANYMEDE_URL}/kernel.html?token=${TOKEN}`;
  const first = await request.get(url);
  expect(first.status()).toBe(200);
  const control = first.headers()['cache-control'] ?? '';
  expect(control).toMatch(/no-cache|no-store|max-age=0/);
  expect(control).not.toMatch(/immutable|max-age=[1-9]/);
  const validator = first.headers()['etag'] ?? first.headers()['last-modified'];
  expect(validator).toBeTruthy();

  // The page names hashed files under /assets; those are not marked uncacheable.
  const html = await (await request.get(`${GANYMEDE_URL}/kernel.html?token=${TOKEN}`)).text();
  const asset = /\/assets\/[\w.-]+\.(?:js|css)/.exec(html)?.[0];
  expect(asset).toBeTruthy();
  const hashed = await request.get(`${GANYMEDE_URL}${asset}?token=${TOKEN}`);
  expect(hashed.status()).toBe(200);
  expect(hashed.headers()['cache-control'] ?? '').not.toMatch(/no-cache|no-store|max-age=0/);
  expect(hashed.headers()['etag'] ?? hashed.headers()['last-modified']).toBeTruthy();
});

// Ganymede sets `_xsrf` only on the HTML it serves, and the worker answers
// navigations from the precache, so a cleared or expired cookie was never
// set again: every write got a 403 (#1418). The app asks the server's page
// for a fresh one when a write finds none.
test('saves after the _xsrf cookie is gone, with the service worker in control (#1418)', async ({
  page,
}) => {
  await watchServiceWorker(page);
  await page.goto(`${GANYMEDE_URL}/?token=${TOKEN}`);
  await waitForServiceWorker(page);
  if (!(await page.evaluate(() => !!navigator.serviceWorker.controller))) {
    await page.reload();
  }
  expect(await page.evaluate(() => !!navigator.serviceWorker.controller)).toBe(true);

  await page.context().clearCookies({ name: '_xsrf' });
  expect(await page.evaluate(() => document.cookie)).not.toContain('_xsrf');

  await openNotebook(page, COPY);
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await expect(
    outputs(page).filter({ hasText: 'Ganymede is the largest moon in the solar system' }),
  ).toBeVisible();
  await page.keyboard.press('ControlOrMeta+s');

  await expect
    .poll(() => readFileSync(join(ROOT_DIR, COPY), 'utf8'))
    .toContain('Ganymede is the largest moon in the solar system');
});
