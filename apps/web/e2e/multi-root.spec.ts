// Multi-root server (`ganymede serve --mount Alpha=... --mount Beta=...`)
// against the production build served from `--static-dir dist` (#465).
import { type ChildProcess, spawn } from 'node:child_process';
import { copyFileSync, mkdirSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { FIXTURE, GANYMEDE_BIN, KERNEL } from './env';
import { openNotebook, outputs, sidebarItem } from './helpers';

const HERE = dirname(fileURLToPath(import.meta.url));
const FIXTURES = join(HERE, 'fixtures');
const DIST = join(HERE, '..', 'dist');

const MULTI_PORT = Number(process.env.E2E_MULTI_ROOT_PORT ?? 18890);
const MULTI_TOKEN = 'multi-root-token';
const MULTI_URL = `http://127.0.0.1:${MULTI_PORT}`;

const BASE = join(tmpdir(), `ganymede-ui-e2e-multi-${process.pid}`);
const CONFIG_DIR = join(BASE, 'config');
const DIR_A = join(BASE, 'alpha');
const DIR_B = join(BASE, 'beta');
const NOTE_A = 'Alpha Notes.ipynb';
const NOTE_B = 'Beta Notes.ipynb';

let server: ChildProcess;

test.beforeAll(async () => {
  rmSync(BASE, { recursive: true, force: true });
  mkdirSync(CONFIG_DIR, { recursive: true });
  mkdirSync(DIR_A, { recursive: true });
  mkdirSync(DIR_B, { recursive: true });
  copyFileSync(join(FIXTURES, FIXTURE), join(DIR_A, NOTE_A));
  copyFileSync(join(FIXTURES, FIXTURE), join(DIR_B, NOTE_B));

  server = spawn(
    GANYMEDE_BIN,
    [
      'serve',
      '--port',
      String(MULTI_PORT),
      '--token',
      MULTI_TOKEN,
      '--mount',
      `Alpha=${DIR_A}`,
      '--mount',
      `Beta=${DIR_B}`,
      '--default-kernel',
      KERNEL,
      '--static-dir',
      DIST,
    ],
    {
      stdio: ['ignore', 'ignore', 'inherit'],
      // Isolate from any developer config (GANYMEDE_CONFIG_DIR, XDG_CONFIG_HOME,
      // %APPDATA%, or legacy JUPYTER_CONFIG_DIR) that sets root_dir, which
      // cannot be combined with --mount.
      env: {
        ...process.env,
        GANYMEDE_CONFIG_DIR: CONFIG_DIR,
        JUPYTER_CONFIG_DIR: CONFIG_DIR,
        XDG_CONFIG_HOME: CONFIG_DIR,
      },
    },
  );

  await new Promise<void>((resolve, reject) => {
    server.once('spawn', resolve);
    server.once('error', e =>
      reject(new Error(`could not start ${GANYMEDE_BIN} (set GANYMEDE_BIN): ${e.message}`)),
    );
  });

  const deadline = Date.now() + 30_000;
  for (;;) {
    if (server.exitCode !== null || server.signalCode !== null) {
      throw new Error(`multi-root ganymede serve exited (${server.exitCode ?? server.signalCode})`);
    }
    try {
      const res = await fetch(`${MULTI_URL}/api/status?token=${MULTI_TOKEN}`);
      if (res.ok) break;
    } catch {
      // Not listening yet.
    }
    if (Date.now() > deadline) {
      server.kill('SIGTERM');
      throw new Error('multi-root Ganymede server did not start');
    }
    await new Promise(r => setTimeout(r, 200));
  }
});

test.afterAll(async () => {
  if (server?.pid !== undefined && server.exitCode === null && server.signalCode === null) {
    const exited = new Promise(r => server.once('exit', r));
    server.kill('SIGTERM');
    await Promise.race([exited, new Promise(r => setTimeout(r, 5_000))]);
    if (server.exitCode === null && server.signalCode === null) server.kill('SIGKILL');
  }
  rmSync(BASE, { recursive: true, force: true });
});

test('lists mounts at a read-only virtual root without rename or delete on mount roots', async ({
  page,
}) => {
  const res = await fetch(`${MULTI_URL}/api/mounts?token=${MULTI_TOKEN}`);
  expect(res.ok).toBe(true);
  const mounts = (await res.json()) as Array<Record<string, unknown>>;
  expect(mounts).toEqual([
    { name: 'Alpha', writable: true },
    { name: 'Beta', writable: true },
  ]);

  await page.goto(`${MULTI_URL}/?token=${MULTI_TOKEN}`);
  await expect(sidebarItem(page, 'Alpha')).toBeVisible();
  await expect(sidebarItem(page, 'Beta')).toBeVisible();

  // Virtual root "" is read-only: the sidebar's + button is disabled there.
  await expect(
    page.locator('.sidebar').getByRole('button', { name: /New Notebook/ }),
  ).toBeDisabled();

  // Mount roots only allow creating inside the mount, not renaming or deleting the mount itself.
  await page.getByRole('button', { name: 'Actions for Alpha' }).click();
  await expect(page.getByRole('menuitem', { name: 'New Notebook in “Alpha”' })).toBeVisible();
  await expect(page.getByRole('menuitem', { name: 'New Folder in “Alpha”' })).toBeVisible();
  await expect(page.getByRole('menuitem', { name: 'Rename' })).toHaveCount(0);
  await expect(page.getByRole('menuitem', { name: 'Delete…' })).toHaveCount(0);
  await page.keyboard.press('Escape');

  // Entering a writable mount re-enables the sidebar's New Notebook button.
  await sidebarItem(page, 'Alpha').click();
  await expect(sidebarItem(page, 'Alpha Notes')).toBeVisible();
  await expect(
    page.locator('.sidebar').getByRole('button', { name: 'New Notebook' }),
  ).toBeEnabled();
});

test('opens, runs a cell, and saves notebooks in both mounts', async ({ page }) => {
  await page.goto(`${MULTI_URL}/?token=${MULTI_TOKEN}`);

  // Mount Alpha
  await sidebarItem(page, 'Alpha').click();
  await openNotebook(page, NOTE_A);
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await expect(
    outputs(page).filter({ hasText: 'Ganymede is the largest moon in the solar system' }),
  ).toBeVisible();
  await page.keyboard.press('ControlOrMeta+s');
  await expect
    .poll(() => readFileSync(join(DIR_A, NOTE_A), 'utf8'))
    .toContain('Ganymede is the largest moon in the solar system');

  // Back to virtual root, then into Mount Beta
  await page
    .locator('.sidebar .sidebar-section-header')
    .getByRole('button', { name: 'Alpha' })
    .click();
  await expect(sidebarItem(page, 'Beta')).toBeVisible();
  await sidebarItem(page, 'Beta').click();
  await openNotebook(page, NOTE_B);
  await page.locator('.jp-CodeCell').first().click();
  await page.keyboard.press('Shift+Enter');
  await expect(
    outputs(page).filter({ hasText: 'Ganymede is the largest moon in the solar system' }),
  ).toBeVisible();
  await page.keyboard.press('ControlOrMeta+s');
  await expect
    .poll(() => readFileSync(join(DIR_B, NOTE_B), 'utf8'))
    .toContain('Ganymede is the largest moon in the solar system');
});

test('disables EmptyState New Notebook at read-only root, enables it in a mount, and routes examples to a writable mount', async ({
  page,
}) => {
  await page.goto(`${MULTI_URL}/?token=${MULTI_TOKEN}`);
  await expect(sidebarItem(page, 'Alpha')).toBeVisible();

  const emptyNew = page.locator('.empty-state').getByRole('button', { name: 'New Notebook' });
  await expect(emptyNew).toBeDisabled();

  // Open Example Notebooks from the virtual root resolves to the first writable mount (Alpha).
  await page
    .locator('.empty-state')
    .getByRole('button', { name: 'Open Example Notebooks' })
    .click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect.poll(() => readdirSync(DIR_A).includes('Examples')).toBe(true);

  // Entering Alpha enables EmptyState New Notebook and creates a notebook in Alpha.
  await page.goto(`${MULTI_URL}/?token=${MULTI_TOKEN}`);
  await sidebarItem(page, 'Alpha').click();
  await expect(emptyNew).toBeEnabled();
  await emptyNew.click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect.poll(() => readdirSync(DIR_A).some(f => /^Untitled.*\.ipynb$/.test(f))).toBe(true);
});
