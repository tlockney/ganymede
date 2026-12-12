import { mkdirSync, readdirSync, rmSync, statSync } from 'node:fs';
import { join, relative } from 'node:path';
import { expect, type Locator, type Page, type TestInfo } from '@playwright/test';
import { GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';

/** Selectors and steps the specs share. UI-level only: roles, visible text,
 * and JupyterLab's own `.jp-*` classes, so they survive changes to how the
 * notebook pane is built. */

/**
 * Wait until the server has finished closing rooms for `paths`, because
 * `DELETE /api/contents` triggers `Cmd::Removed` asynchronously on the room
 * actor, which writes any `file_gone` recovery copy right before removing
 * the room from `/api/collaboration/rooms` (#831).
 */
async function waitForRoomsClosed(paths: ReadonlySet<string>) {
  if (paths.size === 0) return;
  const deadline = Date.now() + 2_000;
  while (Date.now() < deadline) {
    const res = await fetch(`${GANYMEDE_URL}/api/collaboration/rooms?token=${TOKEN}`).catch(
      () => undefined,
    );
    if (!res?.ok) return;
    const body = (await res.json()) as { rooms?: Array<{ path?: string }> };
    const open = (body.rooms ?? []).some(r => typeof r.path === 'string' && paths.has(r.path));
    if (!open) return;
    await new Promise(resolve => setTimeout(resolve, 25));
  }
}

/**
 * Discard any server-held recovery copies for `path` (#831) so a later test
 * creating a notebook at the same path does not inherit them.
 */
export async function clearRecoveryCopies(path: string) {
  const res = await fetch(
    `${GANYMEDE_URL}/api/collaboration/recovery?path=${encodeURIComponent(path)}&token=${TOKEN}`,
  ).catch(() => undefined);
  if (!res?.ok) return;
  const body = (await res.json()) as { copies?: Array<{ id: string }> };
  for (const copy of body.copies ?? []) {
    await fetch(
      `${GANYMEDE_URL}/api/collaboration/recovery/${encodeURIComponent(copy.id)}?token=${TOKEN}`,
      { method: 'DELETE' },
    ).catch(() => {});
  }
}

/**
 * Delete files the test made in the server's folder through the contents
 * API, so the server closes their rooms (#183). A file deleted behind its
 * back keeps its room, and a later file at the same path joins it. Then
 * remove whatever is left (folders) from disk and clear any recovery copies
 * left behind when the room closed (#831).
 */
export async function removeFromServer(...names: string[]) {
  const files = (path: string): string[] => {
    try {
      if (!statSync(path).isDirectory()) return [path];
    } catch {
      return [];
    }
    return readdirSync(path).flatMap(f => files(join(path, f)));
  };
  const removedPaths = new Set<string>();
  for (const name of names) {
    removedPaths.add(name.split(/[\\/]/).join('/'));
    for (const file of files(join(ROOT_DIR, name))) {
      const rel = relative(ROOT_DIR, file).split(/[\\/]/);
      removedPaths.add(rel.join('/'));
      const parts = rel.map(encodeURIComponent);
      await fetch(`${GANYMEDE_URL}/api/contents/${parts.join('/')}?token=${TOKEN}`, {
        method: 'DELETE',
      }).catch(() => {});
    }
    rmSync(join(ROOT_DIR, name), { recursive: true, force: true });
  }
  await waitForRoomsClosed(removedPaths);
  for (const relPath of removedPaths) {
    await clearRecoveryCopies(relPath);
  }
}

export const notebookName = (file: string) => file.replace(/\.ipynb$/, '');

/** Open the app connected to the test server, as `ganymede serve` prints it. */
export async function openWithToken(page: Page) {
  await page.goto(`/?token=${TOKEN}`);
}

/**
 * The sidebar entry for a notebook (the "Running" list adds the kernel
 * name). In the sidebar: the toolbar's title is a button by that name too.
 */
export const sidebarItem = (page: Page, name: string) =>
  page.locator('.sidebar .folder-list').getByRole('button', { name, exact: true });

/**
 * The toolbar's status line (#801): "<saved> · <runs> · <kernel>", with the
 * kernel's state at the end only while it is not idle. Its dot carries
 * the state: `s-idle`, `s-busy`, `s-none` (no kernel started yet)...
 */
export const statusLine = (page: Page) => page.locator('.toolbar .status-line');

/** The kernel is idle: the status line has no state and its dot is green. */
export async function waitForIdle(page: Page, timeout = 60_000) {
  await expect(statusLine(page).locator('.status-dot')).toHaveClass(/\bs-idle\b/, { timeout });
}

/**
 * The notebook is ready to run: its kernel is idle, or none is running yet
 * and the first run starts one.
 */
export async function waitForReady(page: Page, timeout = 60_000) {
  await expect(statusLine(page).locator('.status-dot')).toHaveClass(/\bs-(idle|none)\b/, {
    timeout,
  });
}

const swRequests = new WeakMap<Page, string[]>();
const SW_LOG = 'e2e-sw-log';

/**
 * Records what happens to the page's service worker as it happens, for
 * `waitForServiceWorker`'s error: each `register` call and its outcome,
 * each worker's state changes (`redundant` is a failed install), and
 * same-origin requests that fail or answer 400 or more. Call it before the
 * page's first `goto`. A failed first install leaves no registration, so
 * the states at the end can't tell it from one that never started (#1331).
 * Playwright reports the service worker's own fetches (its precache) only
 * in Chromium, so on WebKit a failed precache fetch shows only as the
 * worker going `redundant` in the log, and an empty `requests` there
 * doesn't mean no fetch failed.
 */
export async function watchServiceWorker(page: Page) {
  const requests: string[] = [];
  swRequests.set(page, requests);
  const sameOrigin = (url: string) => {
    try {
      return new URL(url).origin === new URL(page.url()).origin;
    } catch {
      return false;
    }
  };
  const note = (line: string) => {
    requests.push(line);
    if (requests.length > 20) requests.shift();
  };
  page.context().on('requestfailed', req => {
    if (sameOrigin(req.url())) note(`failed ${req.url()}: ${req.failure()?.errorText ?? ''}`);
  });
  page.context().on('response', res => {
    if (res.status() >= 400 && sameOrigin(res.url())) note(`${res.status()} ${res.url()}`);
  });
  await page.addInitScript(key => {
    if (!('serviceWorker' in navigator)) return;
    const container = navigator.serviceWorker;
    const log = (line: string) => {
      try {
        const lines = JSON.parse(sessionStorage.getItem(key) ?? '[]') as string[];
        lines.push(`${Math.round(performance.now())}ms ${location.pathname} ${line}`);
        sessionStorage.setItem(key, JSON.stringify(lines.slice(-40)));
      } catch {
        // No session storage: the error then has the states alone.
      }
    };
    const track = (worker: ServiceWorker | null, label: string) => {
      if (!worker) return;
      log(`${label} ${worker.state}`);
      worker.addEventListener('statechange', () => log(`${label} -> ${worker.state}`));
    };
    const register = container.register.bind(container);
    container.register = async (...args: Parameters<ServiceWorkerContainer['register']>) => {
      log(`register ${String(args[0])}`);
      try {
        const registration = await register(...args);
        // Under `serviceWorkers: 'block'`, Playwright's stub resolves nothing.
        if (!registration) {
          log('register returned nothing (blocked)');
          return registration;
        }
        track(registration.installing, 'installing');
        track(registration.waiting, 'waiting');
        track(registration.active, 'active');
        registration.addEventListener('updatefound', () =>
          track(registration.installing, 'update installing'),
        );
        return registration;
      } catch (error) {
        log(`register rejected: ${String(error)}`);
        throw error;
      }
    };
    container.addEventListener('controllerchange', () => log('controllerchange'));
  }, SW_LOG);
}

type ServiceWorkerSeen = {
  supported: boolean;
  controller?: string | null;
  registrations?: {
    scope: string;
    installing: string | null;
    waiting: string | null;
    active: string | null;
  }[];
  log: string[];
};

/**
 * Waits until Workbox's service worker is active and, with `controlled`
 * (the default), controls the page. When it never gets there, the error
 * carries each registration's worker states and, if `watchServiceWorker`
 * ran before the page loaded, what happened to the worker and the failed
 * same-origin requests along the way (#1331).
 */
export async function waitForServiceWorker(
  page: Page,
  { controlled = true, timeout = 60_000 }: { controlled?: boolean; timeout?: number } = {},
) {
  const deadline = Date.now() + timeout;
  for (;;) {
    const seen: ServiceWorkerSeen = await page.evaluate(async key => {
      let log: string[] = [];
      try {
        log = JSON.parse(sessionStorage.getItem(key) ?? '[]') as string[];
      } catch {
        // No session storage.
      }
      if (!('serviceWorker' in navigator)) return { supported: false, log };
      const registrations = await navigator.serviceWorker.getRegistrations();
      return {
        supported: true,
        controller: navigator.serviceWorker.controller?.state ?? null,
        registrations: registrations.map(r => ({
          scope: r.scope,
          installing: r.installing?.state ?? null,
          waiting: r.waiting?.state ?? null,
          active: r.active?.state ?? null,
        })),
        log,
      };
    }, SW_LOG);
    const active = seen.registrations?.some(r => r.active === 'activated') ?? false;
    if (active && (!controlled || seen.controller)) return;
    if (Date.now() > deadline) {
      const requests = swRequests.get(page) ?? ['(not watched)'];
      throw new Error(
        `The service worker didn't ${controlled ? 'control the page' : 'activate'} in ${timeout}ms: ${JSON.stringify({ ...seen, requests })}`,
      );
    }
    await page.waitForTimeout(250);
  }
}

export async function openNotebook(page: Page, file: string) {
  const name = notebookName(file);
  await expect(sidebarItem(page, name)).toBeVisible();
  await sidebarItem(page, name).click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await waitForReady(page);
}

export const outputs = (page: Page) => page.locator('.jp-OutputArea-output');

/**
 * Put the notebook in command mode on the cell at `index` (#852 removed the
 * `[n]:` prompts the tests used to click). A code cell's editor takes a
 * click, and Escape leaves it for command mode with the cell still selected.
 * A Markdown cell drawn as text hides its editor (`display: none`), so click
 * the rendered Markdown, which selects the cell where it already is.
 */
export async function selectCell(page: Page, index = 0) {
  const cell = page.locator('.jp-Cell').nth(index);
  const editor = cell.locator('.jp-InputArea-editor:visible');
  if (await editor.count()) {
    await editor.first().click();
    await page.keyboard.press('Escape');
  } else {
    await cell.locator('.jp-MarkdownOutput').first().click();
  }
  await expect(cell).toHaveClass(/jp-mod-active/);
}

/** Save a full-page screenshot under test-results/screenshots and attach it. */
export async function screenshot(page: Page, testInfo: TestInfo, name: string) {
  const dir = join(testInfo.project.outputDir, 'screenshots');
  mkdirSync(dir, { recursive: true });
  const path = join(dir, `${name}.png`);
  // Let the last output finish laying out.
  await page.waitForTimeout(300);
  await page.screenshot({ path });
  await testInfo.attach(name, { path, contentType: 'image/png' });
}

/** The first screen with no saved connection (#815): three ways in, no sheet. */
export const tryButton = (page: Page) => page.getByRole('button', { name: 'Try a Notebook' });

/**
 * From the start screen, open the connection sheet ("Where should kernels
 * run?") with Connect to a Server…, as the first screen no longer opens it.
 */
export async function openConnectSheet(page: Page) {
  await page.getByRole('button', { name: 'Connect to a Server…' }).click();
  await expect(page.getByRole('dialog', { name: 'Where should kernels run?' })).toBeVisible();
}

/**
 * From the start screen, pick This browser in the sheet and connect: the
 * browser backend with no sample or notebook opened, for specs that make
 * their own notebooks.
 */
export async function useThisBrowser(page: Page) {
  await openConnectSheet(page);
  await page.getByRole('radio', { name: /This browser/ }).click();
  await page.getByRole('button', { name: 'Connect', exact: true }).click();
}

/** Key that advances keyboard focus across interactive controls. */
export type TabKey = 'Tab' | 'Alt+Tab';

/**
 * Keys `tabTo` tries in order to reach a target element. On macOS WebKit,
 * Option+Tab (`Alt+Tab`) inverts the system's Full Keyboard Access setting:
 * default macOS (including GitHub Actions `macos-latest`) skips `<button>`
 * elements on plain `Tab` and focuses them on `Alt+Tab`, whereas a Mac with
 * Keyboard Navigation enabled does the opposite. Trying `Tab` first and
 * falling back to `Alt+Tab` on macOS WebKit handles both settings without
 * changing Chromium or Linux WebKit.
 */
export function tabKeysFor(
  browserName: string | undefined,
  platform: NodeJS.Platform = process.platform,
): readonly [TabKey, ...TabKey[]] {
  return platform === 'darwin' && browserName === 'webkit' ? ['Tab', 'Alt+Tab'] : ['Tab'];
}

/**
 * Tab from the top of the page until `target` has focus: the sidebar and
 * toolbar come before the start screen in the tab order. Returns the key
 * (`'Tab'` or `'Alt+Tab'`) that reached `target`, and fails if it isn't
 * reached within `max` presses per key.
 */
export async function tabTo(page: Page, target: Locator, max = 20): Promise<TabKey> {
  const keys = tabKeysFor(page.context().browser()?.browserType().name());
  for (let k = 0; k < keys.length; k++) {
    if (k > 0) {
      // Reset focus before trying the fallback key so an element focused by
      // the previous pass (e.g. a later text input) does not strand the next
      // pass mid-document.
      await page.evaluate(() => {
        const active = document.activeElement;
        if (
          active &&
          active !== document.body &&
          typeof (active as HTMLElement).blur === 'function'
        ) {
          (active as HTMLElement).blur();
        }
      });
    }
    const key = keys[k];
    for (let i = 0; i < max; i++) {
      await page.keyboard.press(key);
      if (await target.evaluate(el => el === document.activeElement)) return key;
    }
  }
  await expect(target).toBeFocused({ timeout: 1000 });
  return keys[keys.length - 1];
}

/** Pick an item from one of the toolbar's menus: "More run actions", "Share" or "More". */
export async function toolbarMenu(page: Page, button: string, item: string | RegExp) {
  await page.getByRole('button', { name: button, exact: true }).click();
  await page.getByRole('menuitem', { name: item, exact: typeof item === 'string' }).click();
}

/** Run All, from the toolbar's run menu. */
export const runAll = (page: Page) => toolbarMenu(page, 'More run actions', 'Run All');
