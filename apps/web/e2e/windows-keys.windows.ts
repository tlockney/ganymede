// The Windows keyboard-layout check of #1302 (#1390, a spike): real Chrome on
// a real Windows desktop, real OS key strokes (SendInput scan codes) under a
// Russian, a Greek and a German input layout. Synthetic browser events skip
// the OS layout, so no other spec can say what Chrome reports for left
// Ctrl+Alt or AltGr there.
//
// Not a `*.spec.ts`, so `npm run e2e` never picks it up (it needs Windows, a
// desktop and Chrome). Run by `playwright.windows.config.ts`, from
// `.github/workflows/web-windows-keyboard-layouts.yml`. Uses the in-browser kernel,
// so it needs only the build, no Ganymede server.
import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { chromium, expect, test, type Page } from '@playwright/test';
import { APP_URL } from './env';
import { useThisBrowser, waitForReady } from './helpers';

const HELPER = fileURLToPath(new URL('../scripts/win-input.ps1', import.meta.url));
const OUT = process.env.WINDOWS_KEYS_OUT ?? 'windows-keys-results';

const RUSSIAN = '00000419';
const GREEK = '00000408';
const GERMAN = '00000407';
const US = '00000409';

interface KeyEvent {
  type: string;
  key: string;
  code: string;
  ctrl: boolean;
  alt: boolean;
  altGraph: boolean;
  trusted: boolean;
}

/** Runs scripts/win-input.ps1; its error text and exit code become the thrown error. */
function winInput(action: 'focus' | 'layout' | 'keys', title: string, extra: string[] = []) {
  try {
    execFileSync(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        HELPER,
        '-Action',
        action,
        '-Title',
        title,
        ...extra,
      ],
      { stdio: 'pipe', timeout: 30_000 },
    );
  } catch (e) {
    const err = e as { status?: number; stderr?: Buffer; message: string };
    throw new Error(
      `win-input.ps1 ${action} failed (exit ${err.status}): ${err.stderr?.toString() || err.message}`,
      { cause: e },
    );
  }
}

/** The OS window's title is the page's, plus " - Google Chrome". */
async function osTitle(page: Page) {
  return page.title();
}

async function layout(page: Page, klid: string) {
  await page.bringToFront();
  winInput('layout', await osTitle(page), ['-Klid', klid]);
}

async function press(page: Page, keys: string) {
  await page.bringToFront();
  winInput('keys', await osTitle(page), ['-Keys', keys]);
}

const keyEvents = (page: Page) =>
  page.evaluate(() => (window as unknown as { __keys: KeyEvent[] }).__keys);

/**
 * Proves the OS layout reached Chrome: the recorded keydown for physical key
 * `code` must carry the layout's character as `key`. The script's layout
 * request can succeed while Chrome still reports the old layout; this catches it.
 */
async function expectKeydown(page: Page, code: string, key: string) {
  const downs = (await keyEvents(page)).filter(e => e.type === 'keydown' && e.code === code);
  const seen = downs.map(e => `${e.key} (altGraph ${e.altGraph})`).join(', ') || 'none';
  console.log(`keydown ${code}: ${seen}`);
  expect(
    downs.some(e => e.key === key),
    `a ${code} keydown with key ${key}; saw ${seen}`,
  ).toBe(true);
}

test.skip(process.platform !== 'win32', 'needs Windows: real Chrome, a desktop and SendInput');

test('Ctrl+Alt+S and Ctrl+Alt+0 under Russian and Greek, AltGr+0 under German (#1390)', async () => {
  mkdirSync(OUT, { recursive: true });
  const browser = await chromium.launch({
    channel: 'chrome',
    headless: false,
    args: ['--window-position=0,0', '--window-size=1400,900'],
  });
  const context = await browser.newContext({ viewport: null });
  // Every keydown/keyup, before the app's own listeners, with what the OS made of it.
  await context.addInitScript(() => {
    const w = window as unknown as { __keys: unknown[] };
    w.__keys = [];
    for (const type of ['keydown', 'keyup']) {
      window.addEventListener(
        type,
        e => {
          const k = e as KeyboardEvent;
          w.__keys.push({
            type,
            key: k.key,
            code: k.code,
            ctrl: k.ctrlKey,
            alt: k.altKey,
            altGraph: k.getModifierState('AltGraph'),
            trusted: k.isTrusted,
          });
        },
        true,
      );
    }
  });
  const page = await context.newPage();
  const all: Record<string, KeyEvent[]> = {};
  const record = async (name: string) => {
    all[name] = await keyEvents(page);
    writeFileSync(`${OUT}/key-events.json`, JSON.stringify(all, null, 2));
    await page.screenshot({ path: `${OUT}/${name}.png` });
  };
  const clearEvents = () =>
    page.evaluate(() => ((window as unknown as { __keys: unknown[] }).__keys.length = 0));

  try {
    await page.goto(APP_URL);
    await useThisBrowser(page);
    await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
      timeout: 60_000,
    });
    await page.getByRole('button', { name: 'New Notebook' }).first().click();
    await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
    await waitForReady(page);

    const sidebarOpen = () =>
      page
        .locator('.window.sidebar-collapsed')
        .count()
        .then(n => n === 0);
    const inspectorOpen = () =>
      page
        .locator('aside.inspector')
        .count()
        .then(n => n > 0);
    expect(await sidebarOpen(), 'the sidebar starts open').toBe(true);
    expect(await inspectorOpen(), 'the inspector starts closed').toBe(false);

    // zero: what Ctrl+Alt+0 makes. Russian has nothing on AltGr+0, so the
    // shortcut runs. Greek types ° on AltGr+0, and Windows sends left
    // Ctrl+Alt as AltGr, so Chrome reports AltGraph and the AltGr rule keeps
    // the key for text (seen on the first run of this job; #1411). With
    // ctrlKey false, matches() already rejects the key, so this step doesn't
    // reach the isAltGrText guard; German below does.
    for (const [name, klid, sKey, zero] of [
      ['russian', RUSSIAN, 'ы', null],
      ['greek', GREEK, 'σ', '°'],
    ] as const) {
      await test.step(`${name}: left Ctrl+Alt+S toggles the sidebar`, async () => {
        await layout(page, klid);
        await clearEvents();
        await press(page, 'lctrl+lalt+s');
        await expectKeydown(page, 'KeyS', sKey);
        await expect.poll(sidebarOpen, { timeout: 10_000 }).toBe(false);
        await clearEvents();
        await press(page, 'lctrl+lalt+s');
        await expectKeydown(page, 'KeyS', sKey);
        await expect.poll(sidebarOpen, { timeout: 10_000 }).toBe(true);
        await record(`${name}-ctrl-alt-s`);
      });
      if (zero === null) {
        await test.step(`${name}: left Ctrl+Alt+0 toggles the inspector`, async () => {
          await clearEvents();
          await press(page, 'lctrl+lalt+0');
          await expect.poll(inspectorOpen, { timeout: 10_000 }).toBe(true);
          await press(page, 'lctrl+lalt+0');
          await expect.poll(inspectorOpen, { timeout: 10_000 }).toBe(false);
          await record(`${name}-ctrl-alt-0`);
        });
      } else {
        await test.step(`${name}: left Ctrl+Alt+0 is AltGr+0 (${zero}) and leaves the inspector`, async () => {
          await clearEvents();
          await press(page, 'lctrl+lalt+0');
          await expectKeydown(page, 'Digit0', zero);
          const altGraph = await keyEvents(page).then(es =>
            es.some(e => e.type === 'keydown' && e.code === 'Digit0' && e.altGraph),
          );
          expect(altGraph, 'Chrome reports AltGraph on the Digit0 keydown').toBe(true);
          // Give a wrongly handled toggle time to show.
          await page.waitForTimeout(500);
          expect(await inspectorOpen(), `Ctrl+Alt+0 under ${name} left the inspector closed`).toBe(
            false,
          );
          await record(`${name}-ctrl-alt-0`);
        });
      }
    }

    await test.step('german: AltGr+0 types } and does not toggle the inspector', async () => {
      await layout(page, GERMAN);
      const editor = page.locator('.jp-Cell .cm-content').first();
      await editor.click();
      expect(await editor.innerText(), 'the cell starts with no }').not.toContain('}');
      await clearEvents();
      await press(page, 'ralt+0');
      await expectKeydown(page, 'Digit0', '}');
      await expect.poll(() => editor.innerText(), { timeout: 10_000 }).toContain('}');
      // Give a wrongly handled toggle time to show.
      await page.waitForTimeout(500);
      expect(await inspectorOpen(), 'AltGr+0 left the inspector closed').toBe(false);
      await record('german-altgr-0');
    });
  } finally {
    await record('final').catch(() => {});
    try {
      await layout(page, US);
    } catch {
      // Best effort: the runner is thrown away.
    }
    await browser.close();
  }
});
