import type { Locator, Page } from '@playwright/test';
import { afterEach, describe, expect, it } from 'vitest';
import { tabKeysFor, tabTo } from './helpers';

const origPlatform = Object.getOwnPropertyDescriptor(process, 'platform')!;

function setPlatform(platform: NodeJS.Platform) {
  Object.defineProperty(process, 'platform', { value: platform, configurable: true });
}

/**
 * Simulates sequential Tab / Alt+Tab navigation over the current jsdom
 * `document.body`:
 * - On macOS WebKit with Full Keyboard Access off, plain `Tab` visits only
 *   text inputs and `[tabindex="0"]` non-buttons, while `Alt+Tab` visits all
 *   controls.
 * - On macOS WebKit with Full Keyboard Access on, plain `Tab` visits all
 *   controls, while `Alt+Tab` inverts the setting and skips `<button>`s.
 * - On Chromium, Firefox, and Linux WebKit, plain `Tab` visits all controls
 *   and `Alt+Tab` does not advance focus.
 */
function createFakePage(opts: {
  browserName: string | undefined;
  platform: NodeJS.Platform;
  fullKeyboardAccess?: boolean;
}) {
  const pressed: string[] = [];
  const fka = opts.fullKeyboardAccess ?? true;
  const isMacWebKit = opts.platform === 'darwin' && opts.browserName === 'webkit';

  const stopsFor = (key: string): HTMLElement[] => {
    const all = Array.from(
      document.body.querySelectorAll<HTMLElement>('button, input, [tabindex]'),
    );
    const enabled = all.filter(el => el.tabIndex >= 0 && !(el as HTMLButtonElement).disabled);
    const nonButtons = enabled.filter(el => el.tagName !== 'BUTTON');

    if (isMacWebKit) {
      if (key === 'Tab') return fka ? enabled : nonButtons;
      if (key === 'Alt+Tab') return fka ? nonButtons : enabled;
      return [];
    }
    return key === 'Tab' ? enabled : [];
  };

  const page = {
    context: () => ({
      browser: () =>
        opts.browserName
          ? { browserType: () => ({ name: () => opts.browserName as string }) }
          : null,
    }),
    evaluate: async <T>(fn: () => T): Promise<T> => fn(),
    keyboard: {
      press: async (key: string) => {
        pressed.push(key);
        const stops = stopsFor(key);
        if (stops.length === 0) return;

        const active = document.activeElement;
        if (!(active instanceof HTMLElement) || active === document.body) {
          stops[0].focus();
          return;
        }

        const idx = stops.indexOf(active);
        if (idx >= 0) {
          if (idx + 1 < stops.length) {
            stops[idx + 1].focus();
          } else {
            // Reached the end of the document: focus wraps via body/chrome.
            active.blur();
          }
          return;
        }

        // Focused element isn't a stop for this key: advance to the next stop
        // after it in document order, or wrap via body/chrome.
        const next = stops.find(
          el => !!(active.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING),
        );
        if (next) next.focus();
        else active.blur();
      },
    },
  } as unknown as Page;

  const locatorFor = (el: HTMLElement): Locator =>
    ({
      evaluate: async <T>(fn: (node: HTMLElement) => T): Promise<T> => fn(el),
    }) as unknown as Locator;

  return { page, pressed, locatorFor };
}

afterEach(() => {
  Object.defineProperty(process, 'platform', origPlatform);
  document.body.replaceChildren();
});

describe('tabKeysFor', () => {
  it('returns [Tab, Alt+Tab] only on macOS WebKit', () => {
    expect(tabKeysFor('webkit', 'darwin')).toEqual(['Tab', 'Alt+Tab']);
    expect(tabKeysFor('chromium', 'darwin')).toEqual(['Tab']);
    expect(tabKeysFor('webkit', 'linux')).toEqual(['Tab']);
    expect(tabKeysFor('chromium', 'linux')).toEqual(['Tab']);
    expect(tabKeysFor('firefox', 'darwin')).toEqual(['Tab']);
    expect(tabKeysFor(undefined, 'darwin')).toEqual(['Tab']);
  });
});

describe('tabTo', () => {
  it('returns Tab on pass 1 for Chromium, Linux WebKit, and macOS WebKit with FKA on', async () => {
    for (const cfg of [
      { browserName: 'chromium', platform: 'linux' as const, fullKeyboardAccess: true },
      { browserName: 'webkit', platform: 'linux' as const, fullKeyboardAccess: true },
      { browserName: 'webkit', platform: 'darwin' as const, fullKeyboardAccess: true },
    ]) {
      setPlatform(cfg.platform);
      document.body.innerHTML =
        '<button id="a">A</button><button id="target">Try a Notebook</button>';
      const target = document.getElementById('target')!;
      const { page, pressed, locatorFor } = createFakePage(cfg);

      const key = await tabTo(page, locatorFor(target), 5);
      expect(key).toBe('Tab');
      expect(document.activeElement).toBe(target);
      expect(pressed).toEqual(['Tab', 'Tab']);
    }
  });

  it('falls back to Alt+Tab on macOS WebKit when Full Keyboard Access is off', async () => {
    setPlatform('darwin');
    document.body.innerHTML =
      '<button id="a">A</button><button id="target">Try a Notebook</button>';
    const target = document.getElementById('target')!;
    const { page, pressed, locatorFor } = createFakePage({
      browserName: 'webkit',
      platform: 'darwin',
      fullKeyboardAccess: false,
    });

    const key = await tabTo(page, locatorFor(target), 3);
    expect(key).toBe('Alt+Tab');
    expect(document.activeElement).toBe(target);
    expect(pressed).toEqual(['Tab', 'Tab', 'Tab', 'Alt+Tab', 'Alt+Tab']);
  });

  it('keeps plain Tab on pass 1 for non-button [tabindex=0] targets on macOS WebKit with FKA off', async () => {
    setPlatform('darwin');
    document.body.innerHTML =
      '<button id="a">A</button><button id="b">B</button><div id="cell" tabindex="0">Cell</div>';
    const cell = document.getElementById('cell')!;
    const { page, pressed, locatorFor } = createFakePage({
      browserName: 'webkit',
      platform: 'darwin',
      fullKeyboardAccess: false,
    });

    const key = await tabTo(page, locatorFor(cell), 5);
    expect(key).toBe('Tab');
    expect(document.activeElement).toBe(cell);
    expect(pressed).toEqual(['Tab']);
  });

  it('resets focus before the Alt+Tab fallback pass so a mid-page element focused by pass 1 does not strand pass 2', async () => {
    setPlatform('darwin');
    document.body.innerHTML = [
      '<button id="a">A</button>',
      '<button id="b">B</button>',
      '<button id="target">Try a Notebook</button>',
      '<input id="later" type="text" />',
    ].join('');
    const target = document.getElementById('target')!;
    const { page, pressed, locatorFor } = createFakePage({
      browserName: 'webkit',
      platform: 'darwin',
      fullKeyboardAccess: false,
    });

    // Pass 1 (max=3) lands on `#later` on press 1, blurs to body on press 2,
    // and lands on `#later` again on press 3. Without resetting focus before
    // pass 2, Alt+Tab from `#later` would wrap through body -> `#a` -> `#b`
    // and miss `#target` within max=3 presses.
    const key = await tabTo(page, locatorFor(target), 3);
    expect(key).toBe('Alt+Tab');
    expect(document.activeElement).toBe(target);
    expect(pressed).toEqual(['Tab', 'Tab', 'Tab', 'Alt+Tab', 'Alt+Tab', 'Alt+Tab']);
  });

  it('fails cleanly when neither key can focus the target', async () => {
    setPlatform('darwin');
    document.body.innerHTML =
      '<button id="a">A</button><button id="unreachable" tabindex="-1">Hidden</button>';
    const unreachable = document.getElementById('unreachable')!;
    const { page, pressed, locatorFor } = createFakePage({
      browserName: 'webkit',
      platform: 'darwin',
      fullKeyboardAccess: false,
    });

    await expect(tabTo(page, locatorFor(unreachable), 2)).rejects.toThrow();
    expect(pressed).toEqual(['Tab', 'Tab', 'Alt+Tab', 'Alt+Tab']);
    expect(document.activeElement).not.toBe(unreachable);
  });
});
