// Copy and Insert into notebook on the offline API reference's examples
// (#1186): the actions sit in a row above each code block, so they cover no
// line of code, and showing them on hover or focus moves nothing.
import { expect, type Page, test } from '@playwright/test';

async function openReference(page: Page): Promise<void> {
  await page.goto('/reference.html?page=jupyter');
  await expect(page.locator('.ref-example').first()).toBeVisible();
}

/** How many examples have their actions row clear of the code below it. */
function actionsAboveCode(page: Page): Promise<{ total: number; above: number }> {
  return page.evaluate(() => {
    const examples = Array.from(document.querySelectorAll('.ref-example'));
    let above = 0;
    for (const example of examples) {
      const actions = example.querySelector('.ref-example-actions')!.getBoundingClientRect();
      const pre = example.querySelector('pre')!.getBoundingClientRect();
      if (actions.bottom <= pre.top + 0.5) above++;
    }
    return { total: examples.length, above };
  });
}

test('pointer: actions show on hover and focus, above the code, moving nothing (#1186)', async ({
  page,
}) => {
  await openReference(page);
  const { total, above } = await actionsAboveCode(page);
  expect(total).toBeGreaterThan(0);
  expect(above).toBe(total);

  const example = page.locator('.ref-example').first();
  const actions = example.locator('.ref-example-actions');
  await example.scrollIntoViewIfNeeded();
  await expect(actions).toHaveCSS('opacity', '0');

  const height = await page.evaluate(() => document.body.scrollHeight);
  await example.hover();
  await expect(actions).toHaveCSS('opacity', '1');
  expect(await page.evaluate(() => document.body.scrollHeight)).toBe(height);

  await page.mouse.move(0, 0);
  await expect(actions).toHaveCSS('opacity', '0');
  await example.getByRole('button', { name: 'Copy' }).focus();
  await expect(actions).toHaveCSS('opacity', '1');
});

test.describe('touch', () => {
  test.use({ viewport: { width: 820, height: 1180 }, hasTouch: true, isMobile: true });

  test('actions always show, in a row above the code (#1186)', async ({ page }) => {
    await openReference(page);
    const { total, above } = await actionsAboveCode(page);
    expect(total).toBeGreaterThan(0);
    expect(above).toBe(total);
    await expect(page.locator('.ref-example-actions').first()).toHaveCSS('opacity', '1');
  });
});
