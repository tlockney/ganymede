/**
 * UI theming (#856): curated themes with verified light and dark variants,
 * plus an orthogonal appearance setting (System, Light, Dark).
 *
 * The theme catalog lives in `public/themes/catalog.json` and is shared with
 * the Apple apps (`apps/apple/Sources/Ganymede/AppTheme.swift`). In the Mac, iPad
 * and iPhone apps the app owns the setting: it injects `window.ganymedeTheme`
 * before the page loads and calls `window.ganymedeSetTheme` when it changes.
 * In a browser the Settings sheet stores it in `localStorage`.
 */
import catalogJson from '../../public/themes/catalog.json';

export type Scheme = 'light' | 'dark';
export type Appearance = 'system' | 'light' | 'dark';

export type ThemePageTokens = {
  accent: string;
  accentSoft: string;
  accentFill: string;
  onAccent: string;
  accentText: string;
  windowBg: string;
  sidebarBg: string;
  sidebarSolid: string;
  toolbarBg: string;
  text: string;
  heading: string;
  text2: string;
  text3: string;
  metaColor: string;
  separator: string;
  cellBg: string;
  cellOutputBg: string;
  cellBorder: string;
  hover: string;
  selected: string;
  controlBg: string;
  controlBgHover: string;
  green: string;
  orange: string;
  onWarning: string;
  red: string;
  gray: string;
  ready: string;
  sheetBg: string;
  shadowSheet: string;
  shadowNotice: string;
  backdropGlow1: string;
  backdropGlow2: string;
  editorNumber: string;
};

export type ThemeChromeTokens = {
  accentColor: string;
  sidebarTint: string;
  sidebarInk: string;
  sidebarBrand: string;
  sidebarCaption: string;
  statusBarText: string;
  titleText: string;
  tabTrough: string;
  tabInactiveText: string;
  tabPlus: string;
  tabMachineSurface: string;
  tabMachineBorder: string;
  tabMachineText: string;
  tabMachineInactiveText: string;
  tabMachineSecondaryText: string;
  tabTerminalSurface: string;
  tabTerminalBorder: string;
  tabTerminalText: string;
  tabTerminalChipBg: string;
  tabTerminalChipText: string;
  tabTerminalPrompt: string;
  ipadCurrentOutline: string;
  ipadOpenRowWash: string;
  phoneHeaderLeading: string;
  phoneHeaderTrailing: string;
  phoneHeaderTitle: string;
  phoneHeaderSubtitle: string;
};

export type ThemeVariant = {
  page: ThemePageTokens;
  chrome: ThemeChromeTokens;
};

export type CatalogTheme = {
  id: string;
  name: string;
  description: string;
  swatches: {
    light: string[];
    dark: string[];
  };
  light: ThemeVariant;
  dark: ThemeVariant;
};

export type ThemeCatalog = {
  version: number;
  defaultTheme: string;
  themes: CatalogTheme[];
};

export type ThemeSetting = {
  theme: string;
  appearance: Appearance;
};

export type AppliedTheme = {
  setting: ThemeSetting;
  scheme: Scheme;
};

export const THEME_CATALOG: ThemeCatalog = catalogJson as ThemeCatalog;
export const THEMES: readonly CatalogTheme[] = THEME_CATALOG.themes;
export const DEFAULT_THEME_ID = THEME_CATALOG.defaultTheme;

export const APPEARANCES: readonly { id: Appearance; name: string }[] = [
  { id: 'system', name: 'System' },
  { id: 'light', name: 'Light' },
  { id: 'dark', name: 'Dark' },
];

export const DEFAULT_THEME_SETTING: ThemeSetting = {
  theme: DEFAULT_THEME_ID,
  appearance: 'system',
};

export const THEME_STORAGE_KEY = 'ganymede-ui:theme';

/** Deterministic mapping from `catalog.json` page tokens to CSS custom properties. */
export const PAGE_TOKEN_CSS_VARS: readonly [keyof ThemePageTokens, string][] = [
  ['accent', '--accent'],
  ['accentSoft', '--accent-soft'],
  ['accentFill', '--accent-fill'],
  ['onAccent', '--on-accent'],
  ['accentText', '--accent-text'],
  ['windowBg', '--window-bg'],
  ['sidebarBg', '--sidebar-bg'],
  ['sidebarSolid', '--sidebar-solid'],
  ['toolbarBg', '--toolbar-bg'],
  ['text', '--text'],
  ['heading', '--heading'],
  ['text2', '--text-2'],
  ['text3', '--text-3'],
  ['metaColor', '--meta-color'],
  ['separator', '--separator'],
  ['cellBg', '--cell-bg'],
  ['cellOutputBg', '--cell-output-bg'],
  ['cellBorder', '--cell-border'],
  ['hover', '--hover'],
  ['selected', '--selected'],
  ['controlBg', '--control-bg'],
  ['controlBgHover', '--control-bg-hover'],
  ['green', '--green'],
  ['orange', '--orange'],
  ['onWarning', '--on-warning'],
  ['red', '--red'],
  ['gray', '--gray'],
  ['ready', '--ready'],
  ['sheetBg', '--sheet-bg'],
  ['shadowSheet', '--shadow-sheet'],
  ['shadowNotice', '--shadow-notice'],
  ['backdropGlow1', '--backdrop-glow-1'],
  ['backdropGlow2', '--backdrop-glow-2'],
  ['editorNumber', '--editor-number'],
];

declare global {
  interface Window {
    /** Set by the Apple apps before the page loads. */
    ganymedeTheme?: unknown;
    /** Called by the Apple apps when the theme or appearance changes. */
    ganymedeSetTheme?: (setting: unknown) => void;
  }
}

export function catalogTheme(id: string): CatalogTheme | undefined {
  return THEMES.find(t => t.id === id);
}

/** A theme setting from JSON, dropping unknown theme IDs or appearances. */
export function normalizeThemeSetting(value: unknown): ThemeSetting {
  if (!value || typeof value !== 'object') return { ...DEFAULT_THEME_SETTING };
  const v = value as Record<string, unknown>;
  const theme = typeof v.theme === 'string' && catalogTheme(v.theme) ? v.theme : DEFAULT_THEME_ID;
  const appearance =
    v.appearance === 'light' || v.appearance === 'dark' || v.appearance === 'system'
      ? v.appearance
      : 'system';
  return { theme, appearance };
}

/** Resolves an appearance preference against the OS dark-mode flag. */
export function resolveColorScheme(appearance: Appearance, prefersDark: boolean): Scheme {
  if (appearance === 'light' || appearance === 'dark') return appearance;
  return prefersDark ? 'dark' : 'light';
}

export function systemPrefersDark(
  win: Pick<Window, 'matchMedia'> | undefined = typeof window !== 'undefined' ? window : undefined,
): boolean {
  return win?.matchMedia?.('(prefers-color-scheme: dark)').matches ?? false;
}

/** CSS custom properties for a theme and resolved light/dark scheme. */
export function themePageVariables(themeId: string, scheme: Scheme): Record<string, string> {
  const entry = catalogTheme(themeId) ?? catalogTheme(DEFAULT_THEME_ID) ?? THEMES[0]!;
  const tokens = entry[scheme].page;
  const vars: Record<string, string> = {};
  for (const [key, cssVar] of PAGE_TOKEN_CSS_VARS) {
    vars[cssVar] = tokens[key];
  }
  return vars;
}

type ThemeListener = (applied: AppliedTheme) => void;
const listeners = new Set<ThemeListener>();
let appliedSetting: ThemeSetting | null = null;

/** Subscribes to live theme and appearance updates. */
export function onThemeChange(listener: ThemeListener): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

function updateThemeColorMeta(
  doc: Document,
  entry: CatalogTheme,
  appearance: Appearance,
  scheme: Scheme,
): void {
  const metas = [...doc.head.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]')];
  const resolved = entry[scheme].page.windowBg;
  if (metas.length === 0) {
    const meta = doc.createElement('meta');
    meta.name = 'theme-color';
    meta.content = resolved;
    doc.head.append(meta);
    return;
  }
  for (const meta of metas) {
    const media = meta.getAttribute('media') ?? '';
    if (appearance === 'system') {
      if (media.includes('dark')) meta.content = entry.dark.page.windowBg;
      else if (media.includes('light')) meta.content = entry.light.page.windowBg;
      else meta.content = resolved;
    } else {
      // Forced light or dark: update every media-qualified tag so browsers pick the forced surface.
      meta.content = resolved;
    }
  }
}

/** Applies a theme and appearance setting to the document root and notifies subscribers. */
export function applyTheme(
  value: ThemeSetting,
  doc: Document = document,
  win: Pick<Window, 'matchMedia'> | undefined = typeof window !== 'undefined' ? window : undefined,
): AppliedTheme {
  const setting = normalizeThemeSetting(value);
  const scheme = resolveColorScheme(setting.appearance, systemPrefersDark(win));
  const entry = catalogTheme(setting.theme) ?? catalogTheme(DEFAULT_THEME_ID) ?? THEMES[0]!;
  const root = doc.documentElement;
  root.dataset.theme = entry.id;
  root.dataset.scheme = scheme;
  root.style.colorScheme = scheme;

  const vars = themePageVariables(entry.id, scheme);
  for (const [cssVar, val] of Object.entries(vars)) {
    root.style.setProperty(cssVar, val);
  }
  updateThemeColorMeta(doc, entry, setting.appearance, scheme);

  appliedSetting = setting;
  const applied: AppliedTheme = { setting, scheme };
  for (const listener of listeners) listener(applied);
  return applied;
}

/** The setting: the Apple app's when injected, otherwise this browser's `localStorage`. */
export function themeSetting(
  win: Pick<Window, 'ganymedeTheme'> = window,
  storage: Pick<Storage, 'getItem'> | undefined = safeStorage(),
): { setting: ThemeSetting; owner: 'app' | 'page' } {
  if (win.ganymedeTheme !== undefined) {
    return { setting: normalizeThemeSetting(win.ganymedeTheme), owner: 'app' };
  }
  let stored: unknown = null;
  try {
    const raw = storage?.getItem(THEME_STORAGE_KEY);
    stored = raw ? JSON.parse(raw) : null;
  } catch {
    // Storage blocked or malformed JSON: fall back to the default.
  }
  return { setting: normalizeThemeSetting(stored), owner: 'page' };
}

/** The currently active theme setting (including unsaved live previews). */
export function activeThemeSetting(win: Pick<Window, 'ganymedeTheme'> = window): ThemeSetting {
  return appliedSetting ?? themeSetting(win).setting;
}

/** The currently effective color scheme, respecting forced Light/Dark overrides. */
export function activeColorScheme(
  win: Pick<Window, 'ganymedeTheme' | 'matchMedia'> = window,
): Scheme {
  return resolveColorScheme(activeThemeSetting(win).appearance, systemPrefersDark(win));
}

/** Persists the browser's theme setting and applies it immediately. */
export function saveThemeSetting(
  value: ThemeSetting,
  storage: Pick<Storage, 'setItem'> | undefined = safeStorage(),
  doc: Document = document,
  win: Pick<Window, 'matchMedia'> | undefined = typeof window !== 'undefined' ? window : undefined,
): ThemeSetting {
  const setting = normalizeThemeSetting(value);
  try {
    storage?.setItem(THEME_STORAGE_KEY, JSON.stringify(setting));
  } catch {
    // Storage blocked: apply to this page only.
  }
  applyTheme(setting, doc, win);
  return setting;
}

/** Applies the initial theme synchronously, follows OS dark-mode changes, and listens to the Apple app bridge. */
export function startTheme(win: Window = window, doc: Document = document): () => void {
  applyTheme(themeSetting(win).setting, doc, win);

  win.ganymedeSetTheme = value => {
    win.ganymedeTheme = value;
    applyTheme(normalizeThemeSetting(value), doc, win);
  };

  const mq = win.matchMedia?.('(prefers-color-scheme: dark)');
  const onMediaChange = () => {
    const current = activeThemeSetting(win);
    if (current.appearance === 'system') {
      applyTheme(current, doc, win);
    }
  };
  mq?.addEventListener('change', onMediaChange);

  return () => {
    mq?.removeEventListener('change', onMediaChange);
  };
}

/** Resets module-level preview state and inline root styles (for unit tests). */
export function resetThemeForTests(doc: Document = document): void {
  appliedSetting = null;
  const root = doc.documentElement;
  delete root.dataset.theme;
  delete root.dataset.scheme;
  root.style.removeProperty('color-scheme');
  for (const [, cssVar] of PAGE_TOKEN_CSS_VARS) {
    root.style.removeProperty(cssVar);
  }
}

function safeStorage(): Storage | undefined {
  try {
    return window.localStorage;
  } catch {
    return undefined;
  }
}
