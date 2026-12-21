// A machine window (#701) against a second Ganymede server, through a
// stand-in for the app's mount (`mount-proxy.ts`): the page loads from the
// first server's origin with `?machine=<id>` and reaches the second server
// only through `/machines/<id>/`.
import { type ChildProcess, spawn } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { startMountProxy, type MountProxy } from './mount-proxy';
import { FIXTURE, GANYMEDE_URL, KERNEL, ROOT_DIR, TOKEN } from './env';
import { openNotebook, outputs, sidebarItem, waitForIdle } from './helpers';

const MACHINE_PORT = Number(process.env.E2E_MACHINE_PORT ?? 18889);
const PROXY_PORT = Number(process.env.E2E_PROXY_PORT ?? 14274);
const MACHINE_TOKEN = 'machine-token';
const ID = 'e2e-machine-1';
const NAME = 'Second';
const NOTEBOOK = 'Machine notes.ipynb';
const JOURNAL = 'journal/Agent day.ipynb';
const ROOT2 = join(tmpdir(), `ganymede-ui-e2e-machine-${process.pid}`);

let machine: ChildProcess;
let proxy: MountProxy;

test.beforeAll(async () => {
  const fixtures = join(dirname(fileURLToPath(import.meta.url)), 'fixtures');
  rmSync(ROOT2, { recursive: true, force: true });
  mkdirSync(join(ROOT2, 'journal'), { recursive: true });
  cpSync(join(fixtures, FIXTURE), join(ROOT2, NOTEBOOK));
  cpSync(join(fixtures, FIXTURE), join(ROOT2, JOURNAL));
  machine = spawn(
    process.env.GANYMEDE_BIN ?? 'ganymede',
    [
      'serve',
      '--port',
      String(MACHINE_PORT),
      '--token',
      MACHINE_TOKEN,
      '--root-dir',
      ROOT2,
      '--default-kernel',
      KERNEL,
    ],
    { stdio: ['ignore', 'ignore', 'inherit'] },
  );
  const deadline = Date.now() + 30_000;
  for (;;) {
    try {
      const res = await fetch(`http://127.0.0.1:${MACHINE_PORT}/api/status?token=${MACHINE_TOKEN}`);
      if (res.ok) break;
    } catch {
      // Not listening yet.
    }
    if (Date.now() > deadline) throw new Error('the second Ganymede server did not start');
    await new Promise(r => setTimeout(r, 200));
  }
  proxy = await startMountProxy({
    port: PROXY_PORT,
    app: new URL(GANYMEDE_URL),
    machineId: ID,
    machine: new URL(`http://127.0.0.1:${MACHINE_PORT}`),
    machineToken: MACHINE_TOKEN,
    // The machine lists an agent only while an MCP session holds its room;
    // the test checks the machine's own answer below.
    rooms: {
      rooms: [
        {
          path: JOURNAL,
          file_id: 'f1',
          format: 'json',
          type: 'notebook',
          clients: [{ name: 'Claude', kind: 'agent' }],
          last_change: { at: new Date().toISOString(), by: 'Claude', person: false },
        },
        {
          path: NOTEBOOK,
          file_id: 'f2',
          format: 'json',
          type: 'notebook',
          clients: [{ name: 'Thomas', kind: 'person' }],
          last_change: null,
        },
      ],
    },
  });
});

test.afterAll(async () => {
  await proxy?.stop();
  if (machine && machine.exitCode === null) {
    const exited = new Promise(r => machine.once('exit', r));
    machine.kill('SIGTERM');
    await Promise.race([exited, new Promise(r => setTimeout(r, 5_000))]);
    if (machine.exitCode === null) machine.kill('SIGKILL');
  }
  rmSync(ROOT2, { recursive: true, force: true });
});

test.afterEach(() => proxy.setDown(false));

/** The machine window's page, as the app loads it, signed in on the app's cookie. */
async function openMachineWindow(page: import('@playwright/test').Page, open = '') {
  // The first server trades the token for its login cookie, as the app's does.
  await page.goto(`${proxy.url}/?token=${TOKEN}`);
  await page.goto(
    `${proxy.url}/?kernels=server&machine=${ID}&machine_name=${NAME}${open ? `&open=${encodeURIComponent(open)}` : ''}`,
  );
}

test('lists the machine’s files, not this server’s, under a place label', async ({ page }) => {
  await openMachineWindow(page);
  const place = page.getByRole('status', { name: `Place: ${NAME}, reachable` });
  await expect(place).toBeVisible();
  await expect(place.locator('.visually-hidden')).toHaveText('reachable');
  await expect(page.getByRole('tablist', { name: 'Place' }).getByRole('tab')).toHaveText([
    'Files',
    'Journals',
    'Running',
    'Search',
  ]);
  await expect(sidebarItem(page, 'Machine notes')).toBeVisible();
  // This server's own notebooks are somewhere else.
  await expect(sidebarItem(page, 'Galilean moons')).toHaveCount(0);
  await expect(page.getByText(`Saved on ${NAME}`)).toBeVisible();
});

test('opens a notebook live in the machine’s room, on its kernel, and saves there', async ({
  page,
}) => {
  await openMachineWindow(page);
  await openNotebook(page, NOTEBOOK);
  await expect(page).toHaveTitle(`Machine notes · ${NAME}`);
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await expect(
    outputs(page).filter({ hasText: 'Ganymede is the largest moon in the solar system' }),
  ).toBeVisible();
  await page.keyboard.press('ControlOrMeta+s');
  // Saved on the machine; nothing of it on the server that served the page.
  await expect
    .poll(() => readFileSync(join(ROOT2, NOTEBOOK), 'utf8'))
    .toContain('Ganymede is the largest moon in the solar system');
  expect(existsSync(join(ROOT_DIR, NOTEBOOK))).toBe(false);
  // Recents are the machine's own.
  const recents = await page.evaluate(() => localStorage.getItem('ganymede-ui:recents'));
  expect(JSON.parse(recents!)).toEqual({ [`machine:${ID}`]: [NOTEBOOK] });
});

test('lists the journals and opens one', async ({ page }) => {
  await openMachineWindow(page);
  await page.getByRole('tab', { name: 'Journals' }).click();
  const list = page.getByRole('list', { name: 'Journals' });
  // The room an agent is in; the person's notebook is not a journal.
  await expect(list.getByRole('listitem')).toHaveCount(1);
  await expect(list.getByText('Claude')).toBeVisible();
  await expect(list.getByText('running')).toBeVisible();
  // The machine's own list came through the mount, with no agent in it.
  expect(proxy.machineRooms()).toBeDefined();
  const own = proxy.machineRooms() as {
    status: number;
    body: { rooms: { clients: { kind: string }[] }[] };
  };
  expect(own.status).toBe(200);
  expect(Array.isArray(own.body.rooms)).toBe(true);
  expect(own.body.rooms.flatMap(r => r.clients).filter(c => c.kind === 'agent')).toEqual([]);
  await list.getByRole('button', { name: /Agent day/ }).click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect(page).toHaveTitle(`Agent day · ${NAME}`);
});

test('says journals are not available on a machine without the rooms list', async ({ page }) => {
  proxy.setRoomsStatus(404);
  try {
    await openMachineWindow(page);
    await page.getByRole('tab', { name: 'Journals' }).click();
    await expect(page.getByText('Journals aren’t available on this server.')).toBeVisible();
    await expect(page.getByRole('list', { name: 'Journals' })).toHaveCount(0);
  } finally {
    proxy.setRoomsStatus(undefined);
  }
});

test('goes read-only with a banner while the machine is away, and editable when it is back', async ({
  page,
}) => {
  await openMachineWindow(page);
  await openNotebook(page, NOTEBOOK);
  const cells = page.locator('.jp-Cell');
  const before = await cells.count();
  // Not the text-filtered locator for the end: after 30 s the text turns to
  // "isn't running" and a filter on the old text would match nothing (#1383).
  const banner = page.locator('.machine-banner');
  await expect(banner).toHaveCount(0);

  proxy.setDown(true);
  await expect(banner).toHaveText(`${NAME} went offline · Reconnecting…`);
  // The reachability dot follows (within its backoff).
  const offline = page.getByRole('status', { name: `Place: ${NAME}, offline` });
  await expect(offline).toBeVisible({ timeout: 45_000 });
  // The hidden state text is what a screen reader announces (#775).
  await expect(offline.locator('.visually-hidden')).toHaveText('offline');
  // The machine's kernel went with it, and JupyterLab says so in a dialog.
  const dialog = page.locator('dialog.jp-Dialog');
  await dialog
    .getByRole('button', { name: 'Ok' })
    .click({ timeout: 10_000 })
    .catch(() => {});
  await expect(dialog).toHaveCount(0);
  // Command-mode edits do nothing: no cell is added or deleted.
  // Not the first cell: the kernel's notice covers it.
  await cells.nth(2).click();
  await page.keyboard.press('Escape');
  await page.keyboard.press('b');
  // Insert-below did nothing; the count is read after the key has had its turn.
  await page.waitForTimeout(300);
  await expect(cells).toHaveCount(before);
  await page.keyboard.press('d');
  await page.keyboard.press('d');
  await page.waitForTimeout(300);
  await expect(cells).toHaveCount(before);
  await page.keyboard.press('a');
  await page.waitForTimeout(300);
  await expect(cells).toHaveCount(before);
  // The toolbar's insert does nothing either.
  await page.getByRole('button', { name: 'More', exact: true }).click();
  const insert = page.getByRole('menuitem', { name: 'Insert Code Cell' });
  await expect(insert).toBeVisible();
  await insert.click({ force: true });
  await page.keyboard.press('Escape');
  await page.waitForTimeout(300);
  await expect(cells).toHaveCount(before);
  // Typing in a cell does not change it.
  const editor = cells.nth(2).locator('.cm-content').first();
  await expect(editor).toBeVisible();
  const text = await editor.innerText();
  await editor.click({ force: true });
  await page.keyboard.type('zzqq');
  await page.waitForTimeout(300);
  expect(await editor.innerText()).toBe(text);
  // So does text inserted without key events (an IME, a paste, dictation).
  await page.keyboard.insertText('zzqq');
  await page.waitForTimeout(300);
  expect(await editor.innerText()).toBe(text);

  proxy.setDown(false);
  await expect(banner).toHaveCount(0, { timeout: 45_000 });
  await page.keyboard.press('Escape');
  await page.keyboard.press('b');
  await expect(cells).toHaveCount(before + 1);
  // Put the notebook back as it was, so the file stays as the fixture had it.
  writeFileSync(join(ROOT2, NOTEBOOK), readFileSync(join(ROOT2, JOURNAL)));
});

/**
 * Retry is the button on top at its centre, not covered by a notice floating
 * over the pane (the "connection lost" notice shows in this state, #1383).
 */
async function expectRetryOnTop(page: import('@playwright/test').Page, withNotice: boolean) {
  const retry = page.locator('.machine-banner .banner-retry');
  // The kernel's connection gives up after a while, which raises the notice.
  if (withNotice) await expect(page.locator('.pane-notice')).toBeVisible({ timeout: 60_000 });
  const onTop = await retry.evaluate(button => {
    const r = button.getBoundingClientRect();
    const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
    return hit !== null && button.contains(hit);
  });
  expect(onTop).toBe(true);
}

/** Retry while the machine is away reaches the machine: one more websocket upgrade. */
async function clickRetryAndExpectAttempt(banner: import('@playwright/test').Locator) {
  const before = proxy.upgrades();
  await banner.getByRole('button', { name: 'Retry' }).click();
  await expect.poll(() => proxy.upgrades(), { timeout: 2_000 }).toBeGreaterThan(before);
}

test("says the machine's server isn't running after 30 s away, and Retry reconnects (#1383)", async ({
  page,
}) => {
  test.setTimeout(120_000);
  await openMachineWindow(page);
  await openNotebook(page, NOTEBOOK);
  const cells = page.locator('.jp-Cell');
  const before = await cells.count();
  const banner = page.locator('.machine-banner');
  // A running kernel: when its connection gives up, the "connection lost"
  // notice floats over the pane, where Retry is.
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);

  proxy.setDown(true);
  // A dropped connection sends no shutdown close, so it reads Reconnecting… first.
  await expect(banner).toHaveText(`${NAME} went offline · Reconnecting…`);
  await expect(banner).toHaveText(
    `${NAME}'s server isn't running. The notebook is read-only until it's back.Retry`,
    { timeout: 45_000 },
  );
  // Retry while the machine is still away: an attempt that fails leaves the
  // banner as it was. Clicked before the machine is back, since the reconnect
  // loop can win the race and take the banner (and its button) away first.
  await expectRetryOnTop(page, true);
  await clickRetryAndExpectAttempt(banner);
  await expect(banner).toContainText("isn't running");

  proxy.setDown(false);
  await expect(banner).toHaveCount(0, { timeout: 30_000 });
  await page.locator('.jp-Cell').nth(2).click();
  await page.keyboard.press('Escape');
  await page.keyboard.press('b');
  await expect(cells).toHaveCount(before + 1);
  writeFileSync(join(ROOT2, NOTEBOOK), readFileSync(join(ROOT2, JOURNAL)));
});

test("says the machine's server isn't running at once when it shuts down (#1383)", async ({
  page,
}) => {
  await openMachineWindow(page);
  await openNotebook(page, NOTEBOOK);
  const banner = page.locator('.machine-banner');
  await expect(banner).toHaveCount(0);

  // The server's 1001 close, not a dropped connection: no 30 s wait.
  proxy.shutdown();
  await expect(banner).toHaveText(
    `${NAME}'s server isn't running. The notebook is read-only until it's back.Retry`,
    { timeout: 5_000 },
  );
  await expect(banner).not.toContainText('Reconnecting');

  // As above: Retry while still away keeps the stopped banner, then it goes
  // when the machine is back.
  await expectRetryOnTop(page, false);
  await clickRetryAndExpectAttempt(banner);
  await expect(banner).toContainText("isn't running");

  proxy.setDown(false);
  await expect(banner).toHaveCount(0, { timeout: 30_000 });
});

test.describe('on a touch screen', () => {
  test.use({ hasTouch: true, isMobile: true });

  test('Retry is a full-size touch target (#1383)', async ({ page }) => {
    await openMachineWindow(page);
    await openNotebook(page, NOTEBOOK);
    proxy.shutdown();
    const retry = page.locator('.machine-banner .banner-retry');
    await expect(retry).toBeVisible({ timeout: 5_000 });
    expect(await page.evaluate(() => matchMedia('(pointer: coarse)').matches)).toBe(true);
    const box = await retry.boundingBox();
    expect(box?.height).toBeGreaterThanOrEqual(32);

    proxy.setDown(false);
    await expect(page.locator('.machine-banner')).toHaveCount(0, { timeout: 30_000 });
  });
});
