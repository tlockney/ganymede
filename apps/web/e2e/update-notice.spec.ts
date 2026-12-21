import { expect, test } from '@playwright/test';
import { TOKEN } from './env';
import { openNotebook, screenshot } from './helpers';

const UPDATE_AVAILABLE = {
  enabled: true,
  running: '0.18.0',
  latest: '0.19.0',
  update_available: true,
  checked_at: '2026-11-28T01:00:00Z',
  last_check_failed: false,
  main_build: false,
};

test.describe('server update notice (#826)', () => {
  for (const colorScheme of ['light', 'dark'] as const) {
    test(`shows notice in ${colorScheme} theme and captures screenshot`, async ({
      page,
    }, testInfo) => {
      await page.emulateMedia({ colorScheme });
      await page.route('**/api/update*', route =>
        route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify(UPDATE_AVAILABLE),
        }),
      );
      await page.goto(`/?token=${TOKEN}`);
      await openNotebook(page, 'Orbits.ipynb');

      const notice = page.getByRole('status', { name: 'Server update available' });
      await expect(notice).toBeVisible();
      await expect(notice).toContainText(
        'Ganymede 0.19.0 is available (running 0.18.0). Run ganymede update.',
      );
      await screenshot(page, testInfo, `update-notice-${colorScheme}`);
    });
  }

  test('dismisses per version and re-shows for a newer release', async ({ page }) => {
    let latest = '0.19.0';
    await page.route('**/api/update*', route =>
      route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ ...UPDATE_AVAILABLE, latest }),
      }),
    );

    await page.goto(`/?token=${TOKEN}`);
    const notice = page.getByRole('status', { name: 'Server update available' });
    await expect(notice).toBeVisible();

    await notice.getByRole('button', { name: 'Dismiss' }).click();
    await expect(notice).toBeHidden();

    // Reload stays dismissed for 0.19.0.
    await page.reload();
    await page.waitForTimeout(300);
    await expect(notice).toBeHidden();

    // A newer release surfaces again.
    latest = '0.20.0';
    await page.reload();
    await expect(notice).toBeVisible();
    await expect(notice).toContainText('Ganymede 0.20.0 is available (running 0.18.0).');
  });

  test('stays hidden in native chrome without requesting /api/update', async ({ page }) => {
    let updateRequests = 0;
    await page.route('**/api/update*', route => {
      updateRequests += 1;
      return route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify(UPDATE_AVAILABLE),
      });
    });

    await page.goto(`/?token=${TOKEN}&chrome=native`);
    await page.waitForTimeout(500);
    await expect(page.getByRole('status', { name: 'Server update available' })).toBeHidden();
    expect(updateRequests).toBe(0);
  });
});
