// The API Reference in the browser web app (#1178): the sidebar lists the
// reference's pages and headings with a filter, picking one shows it over
// the notebook in a frame, and Insert into notebook adds the example to the
// open TypeScript notebook and shows it again. Uses the in-browser kernel,
// so it needs no server, only the build (with `reference-index.json`).
import { expect, test } from '@playwright/test';
import { useThisBrowser, waitForReady, waitForServiceWorker, watchServiceWorker } from './helpers';

test('open the reference from the sidebar, filter, open an entry, and Insert into a TypeScript notebook (#1178)', async ({
  page,
}) => {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
  const cells = page.locator('.jp-Cell');
  const before = await cells.count();

  // A collapsed section of the sidebar, until opened.
  const toggle = page.getByRole('button', { name: 'API Reference' });
  await expect(toggle).toHaveAttribute('aria-expanded', 'false');
  await toggle.click();
  await expect(toggle).toHaveAttribute('aria-expanded', 'true');
  const pages = page.getByRole('list', { name: 'API reference pages' });
  await expect(pages).toBeVisible();
  await expect(pages.getByRole('button', { name: /^jupyter/ }).first()).toBeVisible();

  // The filter ignores case, spaces and dots.
  await page.getByRole('searchbox', { name: 'Filter API reference index' }).fill('Jupyter Display');
  const entry = pages.getByRole('button', { name: 'jupyter.display(obj, options?)' });
  await expect(entry).toBeVisible();
  await expect(pages.getByRole('button', { name: /^device\.info/ })).toHaveCount(0);

  // The entry opens in one frame over the notebook, which stays mounted.
  await entry.click();
  const frameElement = page.locator('iframe[title="API Reference"]');
  await expect(frameElement).toHaveCount(1);
  await expect(frameElement).toHaveAttribute(
    'src',
    /^reference\.html\?page=jupyter&theme=(light|dark)#jupyter-display-obj-options$/,
  );
  await expect(page.getByRole('region', { name: 'API Reference', exact: true })).toBeVisible();
  await expect(page.locator('main > .content')).toHaveClass(/reference-open/);
  await expect(cells).toHaveCount(before);

  // The notebook stays mounted but hidden: not seen, and Tab from Close
  // doesn't land in it (the frame, then out of the page).
  await expect(cells.first()).toBeHidden();
  const inNotebook = () =>
    page.evaluate(() => !!document.activeElement?.closest('.jp-Notebook, .jp-Cell'));
  await page.getByRole('button', { name: 'Close' }).focus();
  for (let i = 0; i < 4; i++) {
    await page.keyboard.press('Tab');
    expect(await inNotebook()).toBe(false);
  }

  const frame = page.frameLocator('iframe[title="API Reference"]');
  const heading = frame.locator('#jupyter-display-obj-options');
  await expect(heading).toBeVisible({ timeout: 60_000 });

  // The notebook is TypeScript, so Insert is enabled. The first example's
  // first line is what lands in the new cell.
  const example = frame.locator('.ref-example').first();
  await expect(example).toBeVisible();
  const firstLine = ((await example.locator('pre').innerText()).split('\n')[0] ?? '').trim();
  expect(firstLine).not.toBe('');
  const insert = example.getByRole('button', { name: 'Insert into notebook' });
  await expect(insert).toBeEnabled();
  await insert.click();

  // The reference closes and the notebook shows the new cell.
  await expect(frameElement).toHaveCount(0);
  await expect(page.locator('main > .content')).not.toHaveClass(/reference-open/);
  await expect(cells).toHaveCount(before + 1);
  await expect(cells.first()).toBeVisible();
  await expect(page.locator('.jp-Cell .cm-content', { hasText: firstLine }).first()).toBeVisible();
});

test('a shortcut pressed in the reference frame reaches the app, and ⌃⌥0 leaves the inspector open (#1259)', async ({
  page,
}) => {
  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
  const variables = page.getByRole('complementary', { name: 'Variables' });
  await expect(variables).toHaveCount(0);

  const content = page.locator('main > .content');
  const frameElement = page.locator('iframe[title="API Reference"]');
  const frame = page.frameLocator('iframe[title="API Reference"]');
  const openReference = async () => {
    const toggle = page.getByRole('button', { name: 'API Reference' });
    if ((await toggle.getAttribute('aria-expanded')) === 'false') await toggle.click();
    await page
      .getByRole('list', { name: 'API reference pages' })
      .getByRole('button', { name: /^jupyter/ })
      .first()
      .click();
    await expect(content).toHaveClass(/reference-open/);
    // Focus in the frame: the press is the frame's own keydown, which the
    // pane forwards to the app (with its key code, which the matcher reads).
    const body = frame.locator('body');
    await expect(frame.locator('h1, h2').first()).toBeVisible({ timeout: 60_000 });
    await body.click({ position: { x: 5, y: 5 } });
    expect(await frameElement.evaluate(el => el === document.activeElement)).toBe(true);
  };

  // ⌃⌥0 in the frame: the reference closes and the inspector opens.
  await openReference();
  await page.keyboard.press('Control+Alt+0');
  await expect(frameElement).toHaveCount(0);
  await expect(content).not.toHaveClass(/reference-open/);
  await expect(variables).toBeVisible();

  // Again with the inspector open under the reference: only the reference
  // closes, and the inspector is still there.
  await openReference();
  await page.keyboard.press('Control+Alt+0');
  await expect(frameElement).toHaveCount(0);
  await expect(content).not.toHaveClass(/reference-open/);
  await expect(variables).toBeVisible();

  // With no reference up, the key hides it.
  await page.locator('.jp-Cell').first().click();
  await page.keyboard.press('Control+Alt+0');
  await expect(variables).toHaveCount(0);
});

test.describe('offline', () => {
  test.use({ serviceWorkers: 'allow' });

  test('the contents are precached, so the sidebar lists them with no network (#1178)', async ({
    page,
    context,
  }) => {
    await watchServiceWorker(page);
    await page.goto('/');
    await waitForServiceWorker(page, { controlled: false });
    const precached = await page.evaluate(async () => {
      await navigator.serviceWorker.ready;
      const urls: string[] = [];
      for (const name of await caches.keys()) {
        for (const req of await (await caches.open(name)).keys()) urls.push(req.url);
      }
      return urls;
    });
    // Precache keys carry a revision in the query.
    const paths = precached.map(u => new URL(u).pathname);
    expect(paths).toContain('/reference-index.json');
    expect(paths).toContain('/reference.html');

    // Reloaded offline, the app and its index come from the cache.
    await context.setOffline(true);
    await page.reload();
    await page.getByRole('button', { name: 'API Reference' }).click();
    await expect(page.getByText('API reference isn’t bundled in this build.')).toHaveCount(0);
    await expect(
      page.getByRole('list', { name: 'API reference pages' }).getByRole('button').first(),
    ).toBeVisible({ timeout: 60_000 });
  });
});
