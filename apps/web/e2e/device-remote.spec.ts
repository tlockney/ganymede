// `device` from a server kernel (#568): a cell on the real
// cdp-node kernel behind `ganymede serve` calls connectDevice(jupyter.comm),
// and the page answers it through a stand-in for the app's `deviceRemote`
// handler, or, with no handler, with web APIs behind a click
// (ganymede-ui#384). Checks the whole comm path: the announce, the session
// match, the calls comm the page opens back, and comm messages read while
// the cell awaits them (kernel subshells, cdp-kernel 0.8.0).
import { readdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { expect, type Page, test } from '@playwright/test';
import { APP_URL, GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import { openWithToken, outputs, removeFromServer, waitForReady } from './helpers';

const notebooks = () => new Set(readdirSync(ROOT_DIR).filter(f => f.endsWith('.ipynb')));
let before: Set<string>;
test.beforeEach(() => {
  before = notebooks();
});
// The new notebooks' kernels go too: the next test's notebook takes the
// same name, and would rejoin a kernel that already linked to a page.
test.afterEach(async () => {
  const added = [...notebooks()].filter(f => !before.has(f));
  const api = (path: string) => `${GANYMEDE_URL}${path}?token=${TOKEN}`;
  const sessions: { id: string; path: string }[] = await (await fetch(api('/api/sessions'))).json();
  for (const s of sessions) {
    if (added.includes(s.path)) await fetch(api(`/api/sessions/${s.id}`), { method: 'DELETE' });
  }
  await removeFromServer(...added);
});

// The kernel imports the package's built remote module from this checkout.
const REMOTE = pathToFileURL(resolve('node_modules/@tlockney/ganymede-device/dist/remote.js')).href;

/** The app's remote handler, as DeviceBridge answers: records each message. */
function fakeApp() {
  const sent: unknown[] = [];
  (window as unknown as { deviceSent: unknown[] }).deviceSent = sent;
  (window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      deviceRemote: {
        async postMessage(m: Record<string, unknown>) {
          sent.push(m);
          if (m.method === 'hello') {
            return {
              result: {
                platform: 'ipados',
                appVersion: 'e2e',
                capabilities: ['clipboard.readText', 'sound.player'],
              },
            };
          }
          if (m.method === 'clipboard.readText') return { result: 'from the app' };
          return { result: null };
        },
      },
    },
  };
}

async function newNotebook(page: Page) {
  await openWithToken(page);
  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);
}

async function run(page: Page, code: string) {
  const cell = page.locator('.jp-Cell').last();
  await cell.locator('.cm-content').click();
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.insertText(code);
  await expect(cell.locator('.cm-content')).toHaveText(code);
  await page.keyboard.press('Shift+Enter');
}

const cell = (tail: string) =>
  `const { connectDevice } = await import(${JSON.stringify(REMOTE)}); ` +
  `const device = await connectDevice(jupyter.comm); ${tail}`;

test('a server kernel reaches the app through the page', async ({ page }) => {
  await page.addInitScript(fakeApp);
  await newNotebook(page);
  await run(
    page,
    cell('[await device.clipboard.readText(), device.has("sound.player")].join(" ")'),
  );
  await expect(outputs(page).filter({ hasText: 'from the app false' })).toBeVisible({
    timeout: 60_000,
  });
  const methods = await page.evaluate(() =>
    (window as unknown as { deviceSent: { method?: string }[] }).deviceSent.map(m => m.method),
  );
  expect(methods).toEqual(['hello', 'clipboard.readText']);
});

test('in a browser the page answers with web APIs, after a click', async ({
  page,
  context,
  browserName,
}) => {
  test.skip(
    browserName === 'webkit',
    'Playwright WebKit does not support clipboard-read/clipboard-write grantPermissions',
  );
  await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: APP_URL });
  await newNotebook(page);
  await run(
    page,
    cell(
      'await device.clipboard.writeText("from the browser"); ' +
        '[await device.clipboard.readText(), (await device.files.pick()).length].join(" ")',
    ),
  );
  const prompt = page.locator('.device-prompt');
  // The prompt previews the text it would copy (#389).
  await expect(prompt.locator('.device-prompt-preview')).toHaveText('“from the browser”', {
    timeout: 60_000,
  });
  await prompt.getByRole('button', { name: 'Copy to clipboard' }).click();
  await prompt.getByRole('button', { name: 'Paste from clipboard' }).click();
  // Dismissed: the picker answers [] as on the device.
  await expect(prompt.getByRole('button', { name: 'Choose a file' })).toBeVisible();
  await prompt.getByRole('button', { name: 'Dismiss' }).click();
  await expect(outputs(page).filter({ hasText: 'from the browser 0' })).toBeVisible({
    timeout: 60_000,
  });
  await expect(prompt).toHaveCount(0);
});

test('in any browser a ui dialog is answered in the modal and a file pick can be dismissed', async ({
  page,
}) => {
  // No clipboard permission is granted or needed, so this also runs on WebKit.
  await newNotebook(page);
  await run(
    page,
    cell(
      '[await device.ui.confirm("Go ahead?", { title: "Check" }), ' +
        '(await device.files.pick()).length].join(" ")',
    ),
  );
  const dialog = page.getByRole('dialog', { name: 'Check' });
  await expect(dialog).toBeVisible({ timeout: 60_000 });
  await expect(dialog).toContainText('Go ahead?');
  await dialog.getByRole('button', { name: 'OK' }).click();
  await expect(dialog).toHaveCount(0);
  const prompt = page.locator('.device-prompt');
  await expect(prompt.getByRole('button', { name: 'Choose a file' })).toBeVisible();
  await prompt.getByRole('button', { name: 'Dismiss' }).click();
  await expect(outputs(page).filter({ hasText: 'true 0' })).toBeVisible({ timeout: 60_000 });
  await expect(prompt).toHaveCount(0);
});

test('a second page on the same kernel is not asked when the first page’s cell calls connectDevice', async ({
  page,
  context,
}) => {
  await page.addInitScript(fakeApp);
  await newNotebook(page);
  const added = [...notebooks()].filter(f => !before.has(f));
  expect(added).toHaveLength(1);

  // The second page opens the same notebook, so it joins the same kernel.
  const second = await context.newPage();
  await second.addInitScript(fakeApp);
  await second.goto(`/?open=${encodeURIComponent(added[0])}`);
  await expect(second.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(second);

  await run(
    page,
    cell('device.has("clipboard.readText") + " " + (await device.clipboard.readText())'),
  );
  await expect(outputs(page).filter({ hasText: 'true from the app' })).toBeVisible({
    timeout: 60_000,
  });
  const sent = (p: Page) =>
    p.evaluate(() =>
      (window as unknown as { deviceSent: { method?: string }[] }).deviceSent.map(m => m.method),
    );
  expect(await sent(page)).toEqual(['hello', 'clipboard.readText']);
  // The other page saw the cell's output, and its app was never asked.
  await expect(outputs(second).filter({ hasText: 'true from the app' })).toBeVisible({
    timeout: 60_000,
  });
  expect(await sent(second)).toEqual([]);
});

// #1222: a server kernel that keeps asking can be muted from its dialog.
// The page's other prompts for the server close, its later calls fail
// `unavailable` with no dialog, and reloading the page unmutes it.
test('muting the server from a dialog turns its later calls away', async ({ page }) => {
  // Every device dialog that shows, by its words, even one that shows and
  // goes at once.
  await page.addInitScript(() => {
    const shown: string[] = [];
    (window as unknown as { dialogsShown: string[] }).dialogsShown = shown;
    new MutationObserver(records => {
      for (const r of records) {
        for (const node of r.addedNodes) {
          if (!(node instanceof Element)) continue;
          const dialogs = node.matches('.device-dialog')
            ? [node]
            : [...node.querySelectorAll('.device-dialog')];
          for (const d of dialogs)
            shown.push(d.querySelector('.device-dialog-message, h2')?.textContent ?? '');
        }
      }
    }).observe(document, { childList: true, subtree: true });
  });
  await newNotebook(page);
  await run(
    page,
    cell(
      'const codes = []; ' +
        'for (const m of ["first", "second"]) { ' +
        'try { await device.ui.alert(m); codes.push("ok"); } catch (e) { codes.push(e.code); } } ' +
        '"codes: " + codes.join(" ")',
    ),
  );
  const dialog = page.getByRole('dialog', { name: 'first' });
  await expect(dialog).toBeVisible({ timeout: 60_000 });
  await dialog.getByRole('button', { name: /^Mute .+ for this session$/ }).click();
  await expect(outputs(page).filter({ hasText: 'codes: unavailable unavailable' })).toBeVisible({
    timeout: 60_000,
  });
  await expect(page.locator('.device-dialog')).toHaveCount(0);
  expect(
    await page.evaluate(() => (window as unknown as { dialogsShown: string[] }).dialogsShown),
  ).toEqual(['first']);

  // Reloading the page unmutes: a new notebook on the same server is
  // answered again. (A new one: a kernel still linked to the page that
  // went away fails its next call `disconnected`, mute or not.)
  await newNotebook(page);
  await run(page, cell('await device.ui.alert("again"); "answered"'));
  const again = page.getByRole('dialog', { name: 'again' });
  await expect(again).toBeVisible({ timeout: 60_000 });
  await again.getByRole('button', { name: 'OK' }).click();
  await expect(outputs(page).filter({ hasText: 'answered' })).toBeVisible({ timeout: 60_000 });
});

// #1222, through the pane's own wiring: a click-through prompt (the
// clipboard's) offers the mute too. The waiting call and the next one on
// the same link both fail `unavailable`, saying how to unmute.
test('muting the server from a click-through prompt fails its calls', async ({ page }) => {
  await newNotebook(page);
  await run(
    page,
    cell(
      'const out = []; ' +
        'for (const t of ["a", "b"]) { ' +
        'try { await device.clipboard.writeText(t); out.push("ok"); } ' +
        'catch (e) { out.push(e.code + ": " + e.message); } } ' +
        '"results: " + out.join(" | ")',
    ),
  );
  const prompt = page.locator('.device-prompt');
  await expect(prompt).toBeVisible({ timeout: 60_000 });
  await prompt.getByRole('button', { name: /^Mute .+ for this session$/ }).click();
  await expect(prompt).toHaveCount(0);
  await expect(
    outputs(page).filter({
      hasText:
        /results: unavailable: .*reload the page to unmute.* \| unavailable: .*reload the page to unmute/,
    }),
  ).toBeVisible({ timeout: 60_000 });
  await expect(prompt).toHaveCount(0);
});
