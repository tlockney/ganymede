// The server's kernels and the page's in one list: what the Mac app does
// (`kernels=both`, #185), so cells can run in the app's own kernel and reach
// its bridges. A notebook starts on the server's cdp-node kernel, then moves
// to the in-page TypeScript kernel and back, keeping one notebook open.
import { readdirSync } from 'node:fs';
import { type APIRequestContext, expect, type Page, test } from '@playwright/test';
import { GANYMEDE_URL, KERNEL, ROOT_DIR, TOKEN } from './env';
import { outputs, removeFromServer, statusLine, waitForReady } from './helpers';

const notebooks = () => new Set(readdirSync(ROOT_DIR).filter(f => f.endsWith('.ipynb')));
let before: Set<string>;

test.beforeEach(() => {
  before = notebooks();
});
test.afterEach(async () => {
  await removeFromServer(...[...notebooks()].filter(f => !before.has(f)));
});

/** Waits until `name` is the notebook's kernel and it is idle (no state after the name). */
async function idleOn(page: Page, name: string) {
  await expect(statusLine(page)).toHaveAccessibleName(new RegExp(` · ${escapeRegExp(name)}$`), {
    timeout: 60_000,
  });
}

const escapeRegExp = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Reads `KERNEL`'s display name from Ganymede's `/api/kernelspecs` endpoint. */
async function serverKernelDisplayName(request: APIRequestContext): Promise<string> {
  const res = await request.get(`${GANYMEDE_URL}/api/kernelspecs?token=${TOKEN}`);
  expect(res.ok()).toBe(true);
  const body: unknown = await res.json();
  if (typeof body !== 'object' || body === null || !('kernelspecs' in body)) {
    throw new Error('Missing kernelspecs in /api/kernelspecs response');
  }
  const specs = body.kernelspecs;
  if (typeof specs !== 'object' || specs === null || !(KERNEL in specs)) {
    throw new Error(`Missing kernelspec ${KERNEL} in /api/kernelspecs response`);
  }
  const entry = (specs as Record<string, unknown>)[KERNEL];
  if (typeof entry !== 'object' || entry === null || !('spec' in entry)) {
    throw new Error(`Missing spec for ${KERNEL}`);
  }
  const spec = entry.spec;
  if (
    typeof spec !== 'object' ||
    spec === null ||
    !('display_name' in spec) ||
    typeof spec.display_name !== 'string'
  ) {
    throw new Error(`Missing display_name for ${KERNEL}`);
  }
  return spec.display_name;
}

/** Exact label regex for a kernel menuitem (which may start with ✓ or end with ◆). */
const kernelMenuItemPattern = (displayName: string) =>
  new RegExp(`^[✓\\s]*${escapeRegExp(displayName)}[◆\\s]*$`);

/** The kernels the status line's menu offers, with the menu open. */
async function openKernels(page: Page) {
  await statusLine(page).click();
  return page.getByRole('menu', { name: 'Notebook and Kernel' }).getByRole('menuitemradio');
}

/** Picks a kernel from the status line's menu; returns its name there, without the ◆ mark. */
async function chooseKernel(
  page: Page,
  which: 'server' | 'page',
  serverDisplayName: string,
): Promise<string> {
  const items = await openKernels(page);
  const item =
    which === 'page'
      ? items.filter({ hasText: 'TypeScript (cdp-kernel, in app)' })
      : items
          .filter({ hasNotText: 'in app' })
          .filter({ hasText: kernelMenuItemPattern(serverDisplayName) });
  await expect(item).toHaveCount(1);
  const name = (await item.innerText()).replace(/^✓/, '').replace(/◆$/, '').trim();
  await item.click();
  return name;
}

async function run(page: Page, code: string) {
  const cell = page.locator('.jp-Cell').last();
  await cell.locator('.cm-content').click();
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.type(code);
  // Typing can land elsewhere if the notebook re-renders mid-switch.
  await expect(cell.locator('.cm-content')).toHaveText(code);
  await page.keyboard.press('Shift+Enter');
}

test("lists the server's kernels and the page's, and moves between them", async ({
  page,
  request,
}) => {
  const serverDisplayName = await serverKernelDisplayName(request);
  await page.goto(`${GANYMEDE_URL}/?token=${TOKEN}&kernels=both`);
  await expect.poll(() => new URL(page.url()).search).toBe('');
  await expect(page.getByText('and kernels in this page')).toBeVisible({ timeout: 60_000 });

  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  // At least the configured server kernel plus both in-app kernels (TypeScript and Pyodide).
  const items = await openKernels(page);
  await expect(items.filter({ hasText: 'in app' })).toHaveCount(2);
  await expect(items.filter({ hasText: 'TypeScript (cdp-kernel, in app)' })).toHaveCount(1);
  await expect(items.filter({ hasText: 'Python (Pyodide, in app)' })).toHaveCount(1);
  const serverItems = items.filter({ hasNotText: 'in app' });
  await expect.poll(() => serverItems.count()).toBeGreaterThanOrEqual(1);
  await expect(
    serverItems.filter({ hasText: kernelMenuItemPattern(serverDisplayName) }),
  ).toHaveCount(1);
  await page.keyboard.press('Escape');

  // The server's kernel: Node has `process`.
  const serverKernel = await chooseKernel(page, 'server', serverDisplayName);
  await idleOn(page, serverKernel);
  await expect(statusLine(page)).toHaveAccessibleName(/ · Runs on /);
  await run(page, 'typeof process');
  await expect(outputs(page).filter({ hasText: 'object' })).toBeVisible({ timeout: 60_000 });

  // The page's TypeScript kernel runs in a browser Worker: no `process`.
  const pageKernel = await chooseKernel(page, 'page', serverDisplayName);
  // The old kernel shows as idle until the switch is done, so wait for the new one.
  await idleOn(page, pageKernel);
  await expect(statusLine(page)).toHaveAccessibleName(/ · Runs here · /);
  await run(page, 'const where: string = typeof process; where');
  await expect(outputs(page).filter({ hasText: 'undefined' })).toBeVisible({ timeout: 60_000 });

  // And back to the server.
  await chooseKernel(page, 'server', serverDisplayName);
  await idleOn(page, serverKernel);
  await run(page, '"on " + typeof process');
  await expect(outputs(page).filter({ hasText: 'on object' })).toBeVisible({ timeout: 60_000 });
});
