import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  DEFAULT_PYODIDE_SETTINGS,
  PYODIDE_INSTALL_PACKAGES_LABEL,
  PYODIDE_SETTINGS_KEY,
  loadPyodideSettings,
  onPyodideSettingsChange,
  parsePyodideSettings,
  pyodideSetting,
  resetPyodideSettingsFallback,
  savePyodideSettings,
} from './pyodide-settings';

describe('pyodide-settings', () => {
  beforeEach(() => {
    localStorage.clear();
    resetPyodideSettingsFallback();
    delete window.ganymedePyodideInstallPackages;
  });

  afterEach(() => {
    delete window.ganymedePyodideInstallPackages;
    resetPyodideSettingsFallback();
    vi.restoreAllMocks();
  });

  it('defaults to allowing internet package installs, owned by the page', () => {
    expect(PYODIDE_INSTALL_PACKAGES_LABEL).toBe('Install Python packages from the internet');
    expect(DEFAULT_PYODIDE_SETTINGS).toEqual({ allowPackageInstalls: true });
    expect(pyodideSetting({}, localStorage)).toEqual({
      settings: { allowPackageInstalls: true },
      owner: 'page',
    });
    expect(loadPyodideSettings(localStorage, {})).toEqual({ allowPackageInstalls: true });
  });

  it('persists false and true cleanly in localStorage', () => {
    savePyodideSettings({ allowPackageInstalls: false }, localStorage);
    expect(JSON.parse(localStorage.getItem(PYODIDE_SETTINGS_KEY)!)).toEqual({
      allowPackageInstalls: false,
    });
    expect(loadPyodideSettings(localStorage, {})).toEqual({ allowPackageInstalls: false });

    savePyodideSettings({ allowPackageInstalls: true }, localStorage);
    expect(JSON.parse(localStorage.getItem(PYODIDE_SETTINGS_KEY)!)).toEqual({
      allowPackageInstalls: true,
    });
    expect(loadPyodideSettings(localStorage, {})).toEqual({ allowPackageInstalls: true });
  });

  it('falls back to the default on malformed or non-object storage values', () => {
    localStorage.setItem(PYODIDE_SETTINGS_KEY, '{not-json');
    expect(loadPyodideSettings(localStorage, {})).toEqual({ allowPackageInstalls: true });

    localStorage.setItem(PYODIDE_SETTINGS_KEY, JSON.stringify('off'));
    expect(loadPyodideSettings(localStorage, {})).toEqual({ allowPackageInstalls: true });

    expect(parsePyodideSettings(null)).toEqual({ allowPackageInstalls: true });
    expect(parsePyodideSettings({ allowPackageInstalls: 'false' })).toEqual({
      allowPackageInstalls: true,
    });
    expect(parsePyodideSettings({ allowPackageInstalls: false })).toEqual({
      allowPackageInstalls: false,
    });
  });

  it('prefers the native app setting when injected on window', () => {
    savePyodideSettings({ allowPackageInstalls: true }, localStorage);
    expect(pyodideSetting({ ganymedePyodideInstallPackages: false }, localStorage)).toEqual({
      settings: { allowPackageInstalls: false },
      owner: 'app',
    });

    savePyodideSettings({ allowPackageInstalls: false }, localStorage);
    expect(pyodideSetting({ ganymedePyodideInstallPackages: true }, localStorage)).toEqual({
      settings: { allowPackageInstalls: true },
      owner: 'app',
    });
  });

  it('survives unavailable or throwing localStorage and keeps the choice for the tab', () => {
    expect(loadPyodideSettings(null, {})).toEqual({ allowPackageInstalls: true });
    expect(() => savePyodideSettings({ allowPackageInstalls: false }, null)).not.toThrow();
    expect(loadPyodideSettings(null, {})).toEqual({ allowPackageInstalls: false });

    resetPyodideSettingsFallback();
    const throwingStorage = {
      getItem: () => {
        throw new DOMException('denied', 'SecurityError');
      },
      setItem: () => {
        throw new DOMException('quota', 'QuotaExceededError');
      },
    };
    expect(loadPyodideSettings(throwingStorage, {})).toEqual({ allowPackageInstalls: true });
    expect(() =>
      savePyodideSettings({ allowPackageInstalls: false }, throwingStorage),
    ).not.toThrow();
    expect(loadPyodideSettings(throwingStorage, {})).toEqual({ allowPackageInstalls: false });
  });

  it('does not fail open when setItem throws QuotaExceededError while getItem still succeeds', () => {
    let raw: string | null = null;
    let rejectWrites = true;
    const quotaStorage = {
      getItem: () => raw,
      setItem: (_key: string, value: string) => {
        if (rejectWrites) throw new DOMException('quota', 'QuotaExceededError');
        raw = value;
      },
    };

    // getItem returns null, setItem throws: must stay false instead of reverting to default true.
    savePyodideSettings({ allowPackageInstalls: false }, quotaStorage);
    expect(loadPyodideSettings(quotaStorage, {})).toEqual({ allowPackageInstalls: false });

    // getItem returns stale { allowPackageInstalls: true }, setItem throws: must still stay false.
    raw = JSON.stringify({ allowPackageInstalls: true });
    savePyodideSettings({ allowPackageInstalls: false }, quotaStorage);
    expect(loadPyodideSettings(quotaStorage, {})).toEqual({ allowPackageInstalls: false });

    // Once writes succeed again, fallback clears and reads reflect stored state.
    rejectWrites = false;
    savePyodideSettings({ allowPackageInstalls: true }, quotaStorage);
    expect(loadPyodideSettings(quotaStorage, {})).toEqual({ allowPackageInstalls: true });
    expect(JSON.parse(raw)).toEqual({ allowPackageInstalls: true });
  });

  it('notifies subscribers on save and stops after unsubscribe', () => {
    const seen: boolean[] = [];
    const unsubscribe = onPyodideSettingsChange(next => seen.push(next.allowPackageInstalls));

    savePyodideSettings({ allowPackageInstalls: false }, localStorage);
    savePyodideSettings({ allowPackageInstalls: true }, localStorage);
    unsubscribe();
    savePyodideSettings({ allowPackageInstalls: false }, localStorage);

    expect(seen).toEqual([false, true]);
  });
});
