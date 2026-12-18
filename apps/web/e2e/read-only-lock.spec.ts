// A notebook another Ganymede server on this machine has open (#839, #399):
// the second server's page shows it read-only, and takes it back when the
// first server lets go: when it stops, or when its page closes the notebook.
// A second `ganymede serve` runs on the same folder.
import { type ChildProcess, spawn } from 'node:child_process';
import { copyFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Browser, type BrowserContext, type Page } from '@playwright/test';
import { FIXTURE, GANYMEDE_BIN, GANYMEDE_PORT, KERNEL, ROOT_DIR } from './env';
import {
  openNotebook,
  openWithToken,
  removeFromServer,
  statusLine,
  waitForIdle,
  toolbarMenu,
} from './helpers';

const HERE = dirname(fileURLToPath(import.meta.url));
const DIST = join(HERE, '..', 'dist');
const PORT = Number(process.env.E2E_LOCK_PORT ?? GANYMEDE_PORT + 100);
const TOKEN = 'lock-token';
const URL2 = `http://127.0.0.1:${PORT}`;
const CONFIG_DIR = join(tmpdir(), `ganymede-ui-e2e-lock-${process.pid}`);
const NAME = 'Lock test';
const FILE = `${NAME}.ipynb`;
const BANNER = 'Read-only · Another Ganymede server on this machine has this notebook open.';

let second: ChildProcess | undefined;
/** Each test's browser contexts, closed after it so no page holds a room into the next. */
let contexts: BrowserContext[] = [];

/** A page in a new browser context of its own. */
async function newPage(browser: Browser): Promise<Page> {
  const context = await browser.newContext();
  contexts.push(context);
  return context.newPage();
}

/** Starts the second `ganymede serve` on the test folder. */
async function startSecond() {
  rmSync(CONFIG_DIR, { recursive: true, force: true });
  mkdirSync(CONFIG_DIR, { recursive: true });
  const child = spawn(
    GANYMEDE_BIN,
    [
      'serve',
      // Without it `serve` attaches to the running server for this folder.
      '--own-server',
      '--port',
      String(PORT),
      '--token',
      TOKEN,
      '--root-dir',
      ROOT_DIR,
      '--default-kernel',
      KERNEL,
      '--static-dir',
      DIST,
    ],
    {
      stdio: ['ignore', 'ignore', 'inherit'],
      env: {
        ...process.env,
        GANYMEDE_CONFIG_DIR: CONFIG_DIR,
        JUPYTER_CONFIG_DIR: CONFIG_DIR,
        XDG_CONFIG_HOME: CONFIG_DIR,
      },
    },
  );
  second = child;
  await new Promise<void>((resolve, reject) => {
    child.once('spawn', resolve);
    child.once('error', e => reject(new Error(`could not start ${GANYMEDE_BIN}: ${e.message}`)));
  });
  const deadline = Date.now() + 30_000;
  for (;;) {
    if (child.exitCode !== null) throw new Error(`second ganymede serve exited ${child.exitCode}`);
    try {
      if ((await fetch(`${URL2}/api/status?token=${TOKEN}`)).ok) return;
    } catch {
      // Not listening yet.
    }
    if (Date.now() > deadline) throw new Error('the second Ganymede server did not start');
    await new Promise(r => setTimeout(r, 200));
  }
}

/** Stops the second server, as quitting it does: its notebooks are let go. */
async function stopSecond() {
  const child = second;
  second = undefined;
  if (child?.pid !== undefined && child.exitCode === null) {
    const exited = new Promise(r => child.once('exit', r));
    child.kill('SIGTERM');
    await Promise.race([exited, new Promise(r => setTimeout(r, 5_000))]);
    if (child.exitCode === null) child.kill('SIGKILL');
  }
}

test.beforeEach(async () => {
  await startSecond();
  copyFileSync(join(ROOT_DIR, FIXTURE), join(ROOT_DIR, FILE));
});

test.afterEach(async () => {
  try {
    await Promise.all(contexts.map(c => c.close()));
  } finally {
    contexts = [];
    await stopSecond();
    rmSync(CONFIG_DIR, { recursive: true, force: true });
    await removeFromServer(FILE);
  }
});

const banner = (page: Page) => page.getByRole('status').filter({ hasText: BANNER });
const firstCode = (page: Page) => page.locator('.jp-CodeCell .cm-content').first();

/** The page for the second server, with `FILE` open. */
async function openOnSecond(page: Page) {
  await page.goto(`${URL2}/?token=${TOKEN}`);
  await openNotebook(page, FILE);
}

test('a notebook the first server has open is read-only on the second: banner, no edits, no runs, live edits arrive', async ({
  browser,
}) => {
  test.setTimeout(180_000);
  const a = await newPage(browser);
  const b = await newPage(browser);
  await openWithToken(a);
  await openNotebook(a, FILE);
  await openOnSecond(b);

  await expect(banner(b)).toBeVisible();
  await expect(banner(a)).toHaveCount(0);

  // Typing is undone, not kept.
  const before = await firstCode(b).innerText();
  await firstCode(b).click();
  await b.keyboard.press('ControlOrMeta+End');
  await b.keyboard.type('// typed on the second server');
  await expect(firstCode(b)).not.toContainText('typed on the second server');
  expect(await firstCode(b).innerText()).toBe(before);

  // The owner runs a cell with Shift+Enter: output and an execution count.
  const sinceRun = Date.now();
  await firstCode(a).click();
  await a.keyboard.press('Shift+Enter');
  await waitForIdle(a);
  await expect(a.locator('.jp-CodeCell').first().locator('.gn-exec-count')).toHaveText(/\d+/);
  const ranIn = Date.now() - sinceRun;

  // Run, Run All, the cell's Run button and the shortcut do nothing here.
  await expect(b.getByRole('button', { name: 'Run Cell', exact: true })).toBeDisabled();
  const cellRuns = await b.getByRole('button', { name: 'Run cell', exact: true }).all();
  expect(cellRuns).toHaveLength(3);
  for (const run of cellRuns) await expect(run).toBeDisabled();
  await b.getByRole('button', { name: 'More run actions', exact: true }).click();
  await expect(b.getByRole('menuitem', { name: 'Run All', exact: true })).toBeDisabled();
  await b.keyboard.press('Escape');
  // The owner ran only the first cell, so the second has no output here unless
  // this page runs it. Wait as long as the owner's run took, and at least 3 s.
  const second = b.locator('.jp-CodeCell').nth(1);
  const count = second.locator('.gn-exec-count');
  const countBefore = await count.innerText();
  await second.locator('.cm-content').click();
  await b.keyboard.press('Shift+Enter');
  await b.waitForTimeout(Math.max(3_000, ranIn * 2));
  await expect(second.locator('.jp-OutputArea-output')).toHaveCount(0);
  await expect(count).toHaveText(countBefore);
  await expect(statusLine(b).locator('.status-dot')).not.toHaveClass(/\bs-busy\b/);

  // Save and Rename are off in the palette.
  await toolbarMenu(b, 'More', 'Command Palette…');
  const palette = b.getByRole('dialog', { name: 'Command palette' });
  await palette.getByRole('combobox', { name: 'Command' }).fill('Save');
  await expect(palette.getByRole('option', { name: /^Save File\b/ })).toBeDisabled();
  await palette.getByRole('combobox', { name: 'Command' }).fill('Rename');
  await expect(palette.getByRole('option', { name: /Rename Notebook…/ })).toBeDisabled();
  await b.keyboard.press('Escape');

  // The first server's edits arrive live.
  await firstCode(a).click();
  await a.keyboard.press('ControlOrMeta+End');
  await a.keyboard.type('// typed on the first server');
  await expect(firstCode(b)).toContainText('typed on the first server');
  await expect(banner(b)).toBeVisible();
});

test('when the server that owns the notebook stops, the other becomes editable and runnable within seconds, without a reload', async ({
  browser,
}) => {
  test.setTimeout(180_000);
  const owner = await newPage(browser);
  const reader = await newPage(browser);
  await openOnSecond(owner);
  await openWithToken(reader);
  await openNotebook(reader, FILE);
  await expect(banner(reader)).toBeVisible();
  await expect(banner(owner)).toHaveCount(0);
  await expect(reader.getByRole('button', { name: 'Run Cell', exact: true })).toBeDisabled();

  // The owner quits; the banner goes and no reload is needed.
  await stopSecond();
  await expect(banner(reader)).toHaveCount(0, { timeout: 10_000 });
  await expect(reader.getByRole('button', { name: 'Run Cell', exact: true })).toBeEnabled();
  await firstCode(reader).click();
  await reader.keyboard.press('ControlOrMeta+End');
  await reader.keyboard.type('\n"now editable"');
  await expect(firstCode(reader)).toContainText('now editable');
  await reader.keyboard.press('Shift+Enter');
  await waitForIdle(reader);
  await expect(reader.locator('.jp-OutputArea-output').first()).toBeVisible();
});

test('when the page that owns the notebook closes it, the other becomes editable within seconds, the server still running', async ({
  browser,
}) => {
  test.setTimeout(180_000);
  const owner = await newPage(browser);
  const reader = await newPage(browser);
  await openOnSecond(owner);
  await openWithToken(reader);
  await openNotebook(reader, FILE);
  await expect(banner(reader)).toBeVisible();
  await expect(banner(owner)).toHaveCount(0);

  // The owner closes the notebook; its server keeps running (#1419).
  await toolbarMenu(owner, 'More', 'Command Palette…');
  const palette = owner.getByRole('dialog', { name: 'Command palette' });
  await palette.getByRole('combobox', { name: 'Command' }).fill('Close Notebook');
  await palette.getByRole('option', { name: /^Close Notebook\b/ }).click();
  await expect(owner.locator('.jp-Notebook')).toHaveCount(0);

  await expect(banner(reader)).toHaveCount(0, { timeout: 10_000 });
  // Released by the close, not by the server going away.
  expect((await fetch(`${URL2}/api/status?token=${TOKEN}`)).ok).toBe(true);
  await expect(reader.getByRole('button', { name: 'Run Cell', exact: true })).toBeEnabled();
  await firstCode(reader).click();
  await reader.keyboard.press('ControlOrMeta+End');
  await reader.keyboard.type('\n"editable after close"');
  await expect(firstCode(reader)).toContainText('editable after close');
});

test('the order reversed: opened on the second server first, the first server shows it read-only', async ({
  browser,
}) => {
  test.setTimeout(180_000);
  const a = await newPage(browser);
  const b = await newPage(browser);
  await openOnSecond(b);
  await expect(banner(b)).toHaveCount(0);
  await openWithToken(a);
  await openNotebook(a, FILE);

  await expect(banner(a)).toBeVisible();
  await expect(banner(b)).toHaveCount(0);
  await expect(a.getByRole('button', { name: 'Run Cell', exact: true })).toBeDisabled();
  await firstCode(a).click();
  await a.keyboard.press('ControlOrMeta+End');
  await a.keyboard.type('// typed on the read-only side');
  await expect(firstCode(a)).not.toContainText('read-only side');
  // The other side is editable and its edits arrive.
  await firstCode(b).click();
  await b.keyboard.press('ControlOrMeta+End');
  await b.keyboard.type('// typed on the owner');
  await expect(firstCode(a)).toContainText('typed on the owner');
});
