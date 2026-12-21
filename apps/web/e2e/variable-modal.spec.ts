// The expanded Variables viewer (#1105) is a dialog over the notebook wider
// than a phone (#1134): inset from the window, with a backdrop around it that
// closes it. A phone keeps the full-window layout.
import { expect, test } from '@playwright/test';
import { FIXTURE } from './env';
import { openNotebook, openWithToken, outputs, runAll, toolbarMenu, waitForIdle } from './helpers';

test('shows the expanded viewer as a dialog over the notebook', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 800 });
  await openWithToken(page);
  await openNotebook(page, FIXTURE);
  await runAll(page);
  await expect(outputs(page).first()).toBeVisible({ timeout: 60_000 });
  await waitForIdle(page);

  await toolbarMenu(page, 'More', 'Show Variables');
  const view = page.getByRole('complementary', { name: 'Variables' });
  const moons = view.getByRole('row').filter({ hasText: /^▸?moons/ });
  await expect(moons).toBeVisible({ timeout: 30_000 });
  const open = async () => {
    await moons.hover();
    await view.getByRole('button', { name: 'Open moons in modal' }).click({ force: true });
  };
  await open();

  const dialog = page.getByRole('dialog', { name: 'moons' });
  await expect(dialog).toBeVisible();
  const box = (await dialog.boundingBox())!;
  expect(box.x).toBeGreaterThanOrEqual(24);
  expect(box.y).toBeGreaterThanOrEqual(24);
  expect(box.width).toBeLessThanOrEqual(1100);
  expect(box.x + box.width).toBeLessThanOrEqual(1280 - 24);
  expect(box.y + box.height).toBeLessThanOrEqual(800 - 24);
  // Centered: equal gaps left and right.
  expect(Math.abs(box.x - (1280 - box.x - box.width))).toBeLessThanOrEqual(1);

  // The window's corner is the backdrop, and clicking it closes the viewer.
  const corner = await page.evaluate(() =>
    document.elementFromPoint(5, 5)?.classList.contains('variable-modal-backdrop'),
  );
  expect(corner).toBe(true);
  await page.mouse.click(5, 5);
  await expect(dialog).toHaveCount(0);

  // A taller window caps the height at 860px, centered vertically.
  await open();
  await page.setViewportSize({ width: 1280, height: 1000 });
  await expect.poll(async () => (await dialog.boundingBox())!.height).toBe(860);
  const tall = (await dialog.boundingBox())!;
  expect(Math.abs(tall.y - (1000 - tall.y - tall.height))).toBeLessThanOrEqual(1);
  await page.keyboard.press('Escape');
  await expect(dialog).toHaveCount(0);

  // A phone keeps the full-window layout, with no backdrop.
  await page.setViewportSize({ width: 1280, height: 800 });
  await open();
  await expect(dialog).toBeVisible();
  await page.setViewportSize({ width: 390, height: 800 });
  await expect
    .poll(async () => {
      const b = (await dialog.boundingBox())!;
      return [b.x, b.y, b.width, b.height];
    })
    .toEqual([0, 0, 390, 800]);
  await expect(page.locator('.variable-modal-backdrop')).toBeHidden();
});
