// waitForServiceWorker's error is what a WebKit run that never got a
// service worker leaves to go on (#1331), so check that it is built and
// tells the two outcomes apart: a worker that never comes, and a first
// install that fails.
import { expect, test, type Page } from '@playwright/test';
import { waitForServiceWorker, watchServiceWorker } from './helpers';

type Seen = {
  supported: boolean;
  registrations?: unknown[];
  log: string[];
  requests: string[];
};

async function waitError(page: Page, timeout: number) {
  const error = await waitForServiceWorker(page, { timeout }).then(
    () => undefined,
    (e: unknown) => (e instanceof Error ? e.message : String(e)),
  );
  expect(error).toMatch(
    new RegExp(`^The service worker didn't control the page in ${timeout}ms: \\{`),
  );
  return JSON.parse(error!.slice(error!.indexOf('{'))) as Seen;
}

test.describe('never comes', () => {
  // With service workers blocked, none ever comes.
  test.use({ serviceWorkers: 'block' });

  test('a service worker that never comes fails the wait with what was seen', async ({ page }) => {
    await watchServiceWorker(page);
    await page.goto('/');
    const seen = await waitError(page, 2_000);
    expect(Array.isArray(seen.log)).toBe(true);
    expect(Array.isArray(seen.requests)).toBe(true);
    expect(seen.log.some(line => / -> /.test(line))).toBe(false);
    if (seen.supported) expect(seen.registrations).toEqual([]);
  });
});

test.describe('install fails', () => {
  test.use({ serviceWorkers: 'allow' });

  test('a failed first install fails the wait with redundant and the 404', async ({
    page,
    browserName,
  }) => {
    // Playwright routes a service worker's own fetches only in Chromium.
    test.skip(browserName !== 'chromium', 'service worker fetches are routed only in Chromium');
    // Answer the worker's own precache fetches of built assets with a 404,
    // so Workbox's install fails. The worker's script and the scripts it
    // imports, and the page's own requests, go through.
    await page
      .context()
      .route('**/assets/**', route =>
        route.request().serviceWorker()
          ? route.fulfill({ status: 404, body: '' })
          : route.continue(),
      );
    await watchServiceWorker(page);
    await page.goto('/');
    const seen = await waitError(page, 5_000);
    expect(seen.log.some(line => /-> redundant/.test(line))).toBe(true);
    expect(seen.requests.some(line => line.startsWith('404 '))).toBe(true);
  });
});
