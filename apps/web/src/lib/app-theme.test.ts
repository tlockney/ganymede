import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  DEFAULT_THEME_ID,
  DEFAULT_THEME_SETTING,
  THEME_STORAGE_KEY,
  THEMES,
  activeColorScheme,
  applyTheme,
  catalogTheme,
  normalizeThemeSetting,
  onThemeChange,
  resetThemeForTests,
  resolveColorScheme,
  saveThemeSetting,
  startTheme,
  themeSetting,
} from './app-theme';

function fakeMatchMedia(dark: boolean) {
  const listeners = new Set<() => void>();
  const mq = {
    get matches() {
      return dark;
    },
    media: '(prefers-color-scheme: dark)',
    addEventListener: vi.fn((_: string, l: () => void) => listeners.add(l)),
    removeEventListener: vi.fn((_: string, l: () => void) => listeners.delete(l)),
  };
  vi.stubGlobal(
    'matchMedia',
    vi.fn(() => mq),
  );
  return {
    mq,
    set(next: boolean) {
      dark = next;
      listeners.forEach(l => l());
    },
  };
}

afterEach(() => {
  localStorage.clear();
  delete window.ganymedeTheme;
  delete window.ganymedeSetTheme;
  document.head.querySelectorAll('meta[name="theme-color"]').forEach(el => el.remove());
  resetThemeForTests();
  vi.unstubAllGlobals();
});

describe('theme catalog', () => {
  it('ships four curated themes with Ganymede as the default', () => {
    expect(DEFAULT_THEME_ID).toBe('ganymede');
    expect(THEMES.map(t => t.id)).toEqual(['ganymede', 'tahoe', 'solarized', 'nord']);
    for (const theme of THEMES) {
      expect(theme.name).toBeTruthy();
      expect(theme.description).toBeTruthy();
      expect(theme.swatches.light.length).toBe(4);
      expect(theme.swatches.dark.length).toBe(4);
    }
  });
});

describe('normalizeThemeSetting and resolveColorScheme', () => {
  it('falls back cleanly for missing or invalid input', () => {
    expect(normalizeThemeSetting(null)).toEqual(DEFAULT_THEME_SETTING);
    expect(normalizeThemeSetting('nord')).toEqual(DEFAULT_THEME_SETTING);
    expect(normalizeThemeSetting({ theme: 'unknown', appearance: 'midnight' })).toEqual(
      DEFAULT_THEME_SETTING,
    );
  });

  it('keeps valid theme IDs and appearances', () => {
    expect(normalizeThemeSetting({ theme: 'solarized', appearance: 'dark' })).toEqual({
      theme: 'solarized',
      appearance: 'dark',
    });
    expect(normalizeThemeSetting({ theme: 'tahoe', appearance: 'light' })).toEqual({
      theme: 'tahoe',
      appearance: 'light',
    });
  });

  it('resolves appearance against OS dark-mode preference', () => {
    expect(resolveColorScheme('system', false)).toBe('light');
    expect(resolveColorScheme('system', true)).toBe('dark');
    expect(resolveColorScheme('light', true)).toBe('light');
    expect(resolveColorScheme('dark', false)).toBe('dark');
  });
});

describe('applyTheme', () => {
  it('sets dataset attributes, CSS custom properties, color-scheme, and theme-color meta tags', () => {
    fakeMatchMedia(false);
    const lightMeta = document.createElement('meta');
    lightMeta.name = 'theme-color';
    lightMeta.setAttribute('media', '(prefers-color-scheme: light)');
    lightMeta.content = '#fbf9f5';
    const darkMeta = document.createElement('meta');
    darkMeta.name = 'theme-color';
    darkMeta.setAttribute('media', '(prefers-color-scheme: dark)');
    darkMeta.content = '#181c2f';
    document.head.append(lightMeta, darkMeta);

    const solarized = catalogTheme('solarized')!;
    const notified = vi.fn();
    const stop = onThemeChange(notified);

    const applied = applyTheme({ theme: 'solarized', appearance: 'dark' });
    expect(applied).toEqual({
      setting: { theme: 'solarized', appearance: 'dark' },
      scheme: 'dark',
    });
    expect(document.documentElement.dataset.theme).toBe('solarized');
    expect(document.documentElement.dataset.scheme).toBe('dark');
    expect(document.documentElement.style.colorScheme).toBe('dark');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      solarized.dark.page.windowBg,
    );
    expect(document.documentElement.style.getPropertyValue('--accent-fill')).toBe(
      solarized.dark.page.accentFill,
    );
    expect(document.documentElement.style.getPropertyValue('--editor-number')).toBe(
      solarized.dark.page.editorNumber,
    );
    // Forced dark sets both media-qualified theme-color metas to the dark window surface.
    expect(lightMeta.content).toBe(solarized.dark.page.windowBg);
    expect(darkMeta.content).toBe(solarized.dark.page.windowBg);
    expect(notified).toHaveBeenCalledWith(applied);

    // Switching back to system gives each media meta its own light/dark surface.
    applyTheme({ theme: 'solarized', appearance: 'system' });
    expect(lightMeta.content).toBe(solarized.light.page.windowBg);
    expect(darkMeta.content).toBe(solarized.dark.page.windowBg);
    expect(document.documentElement.dataset.scheme).toBe('light');

    stop();
  });
});

describe('themeSetting, saveThemeSetting and startTheme', () => {
  it('prefers the native app bridge over localStorage', () => {
    const storage = { getItem: () => JSON.stringify({ theme: 'nord', appearance: 'dark' }) };
    expect(
      themeSetting({ ganymedeTheme: { theme: 'tahoe', appearance: 'light' } }, storage),
    ).toEqual({
      setting: { theme: 'tahoe', appearance: 'light' },
      owner: 'app',
    });
    expect(themeSetting({}, storage)).toEqual({
      setting: { theme: 'nord', appearance: 'dark' },
      owner: 'page',
    });
    expect(themeSetting({}, { getItem: () => '{bad' })).toEqual({
      setting: DEFAULT_THEME_SETTING,
      owner: 'page',
    });
  });

  it('persists browser settings and reapplies on OS appearance flips when appearance is system', () => {
    const media = fakeMatchMedia(false);
    const stop = startTheme(window, document);

    saveThemeSetting({ theme: 'nord', appearance: 'system' });
    expect(JSON.parse(localStorage.getItem(THEME_STORAGE_KEY)!)).toEqual({
      theme: 'nord',
      appearance: 'system',
    });
    expect(document.documentElement.dataset.theme).toBe('nord');
    expect(document.documentElement.dataset.scheme).toBe('light');
    expect(activeColorScheme()).toBe('light');

    media.set(true);
    expect(document.documentElement.dataset.scheme).toBe('dark');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('nord')!.dark.page.windowBg,
    );
    expect(activeColorScheme()).toBe('dark');

    // Native app bridge updates live and forces light despite dark OS.
    window.ganymedeSetTheme!({ theme: 'tahoe', appearance: 'light' });
    expect(window.ganymedeTheme).toEqual({ theme: 'tahoe', appearance: 'light' });
    expect(document.documentElement.dataset.theme).toBe('tahoe');
    expect(document.documentElement.dataset.scheme).toBe('light');
    expect(activeColorScheme()).toBe('light');

    stop();
  });
});
