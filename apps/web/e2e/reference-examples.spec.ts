// Copy and Insert into notebook on the offline API reference's examples
// (#1186): the actions sit in a row above each code block, so they cover no
// line of code, and showing them on hover or focus moves nothing.
import { expect, type Page, test } from '@playwright/test';

/**
 * Gives the page the app's `referenceExample` handler, as the iPad and Mac
 * apps' web views do, so its examples get an Insert button. It stays disabled
 * until the app says a notebook can take it, which nothing here does (#1211).
 */
async function withAppHandler(page: Page): Promise<void> {
  await page.addInitScript(() => {
    (window as unknown as { webkit: unknown }).webkit = {
      messageHandlers: { referenceExample: { postMessage() {} } },
    };
  });
}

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
  await withAppHandler(page);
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

  // Insert is disabled (no notebook), and a pointer keeps its tooltip: the
  // line that says why is there but not shown (#1211).
  const insert = example.getByRole('button', { name: 'Insert into notebook' });
  await expect(insert).toBeDisabled();
  await expect(insert).toHaveAttribute('title', 'Open a TypeScript notebook to insert');
  const hint = example.locator('.ref-example-hint');
  await expect(hint).toHaveCount(1);
  await expect(hint).toHaveText('Open a TypeScript notebook to insert');
  await expect(hint).toBeHidden();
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

  test('a disabled Insert says why in a visible line (#1211)', async ({ page }) => {
    await withAppHandler(page);
    await openReference(page);
    const example = page.locator('.ref-example').first();
    await expect(example.getByRole('button', { name: 'Insert into notebook' })).toBeDisabled();
    const hint = example.locator('.ref-example-hint');
    await expect(hint).toHaveCount(1);
    await expect(hint).toHaveText('Open a TypeScript notebook to insert');
    await expect(hint).toBeVisible();
  });
});
