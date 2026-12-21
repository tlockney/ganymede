// The example widgets after Run All (#417): the saved counter shows before
// any cell runs, and after Run All a click reaches the kernel and a kernel
// `set` reaches the button, through a `blob:` module in a sandboxed frame.
// Its own file so the touch WebKit projects can run it with taps
// (RESPONSIVE_WEBKIT_SPECS in playwright.config.ts).
import { expect, type Locator, test } from '@playwright/test';
import { outputs, runAll, toolbarMenu, useThisBrowser, waitForIdle, waitForReady } from './helpers';

test('06 Widgets: after Run All a tap reaches the kernel and a kernel set reaches the button', async ({
  page,
  hasTouch,
}) => {
  test.setTimeout(180_000);
  const press = (target: Locator) => (hasTouch ? target.tap() : target.click());
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
    timeout: 60_000,
  });
  await page.getByRole('button', { name: 'Open Example Notebooks' }).click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await page.goto(`/?open=${encodeURIComponent('Examples/06 Widgets.ipynb')}`);
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  // Saved state, before any cell runs.
  const frame = page.locator('.gn-AnyWidget iframe').first();
  await expect(frame.contentFrame().getByRole('button', { name: 'Clicked 10 times' })).toBeVisible({
    timeout: 60_000,
  });

  await runAll(page);
  await waitForIdle(page, 120_000);
  const button = frame.contentFrame().getByRole('button', { name: 'Clicked 10 times' });
  await expect(button).toBeVisible({ timeout: 60_000 });

  // The view to the kernel.
  await press(button);
  await expect(
    frame.contentFrame().getByRole('button', { name: 'Clicked 11 times' }),
  ).toBeVisible();

  // A new cell at the end asks the kernel, then sets the count from its side.
  const runCell = async (code: string) => {
    const before = await page.locator('.jp-CodeCell').count();
    await page
      .locator('.jp-CodeCell')
      .last()
      .click({ position: { x: 4, y: 4 } });
    await toolbarMenu(page, 'More', 'Insert Code Cell');
    await expect(page.locator('.jp-CodeCell')).toHaveCount(before + 1);
    await page.keyboard.press('Enter');
    await page.keyboard.insertText(code);
    await page.keyboard.press('Shift+Enter');
  };
  await runCell('`kernel sees ${counter.get("count")}`');
  await expect(outputs(page).filter({ hasText: 'kernel sees 11' })).toBeVisible({
    timeout: 60_000,
  });
  // The kernel to the view.
  await runCell('counter.set("count", 42); "set"');
  await expect(frame.contentFrame().getByRole('button', { name: 'Clicked 42 times' })).toBeVisible({
    timeout: 30_000,
  });
});
