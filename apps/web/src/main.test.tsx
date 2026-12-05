import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// main.tsx boots the page as a side effect, so load it fresh under each URL
// with the heavy parts stubbed (#1169); `virtual:pwa-register` is aliased in
// vitest.config.ts.
vi.mock('react-dom/client', () => ({
  default: { createRoot: () => ({ render: vi.fn() }) },
}));
vi.mock('./App', () => ({ App: () => null }));
vi.mock('./components/ShortcutsSheet', () => ({ ShortcutsSheet: () => null }));

describe('main.tsx boot', () => {
  let post: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    document.body.innerHTML = '<div id="root"></div>';
    post = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: post } } });
    vi.resetModules();
  });

  afterEach(() => {
    window.history.pushState({}, '', '/');
    document.documentElement.classList.remove('shortcuts-only');
    delete window.ganymede;
    vi.unstubAllGlobals();
  });

  it('starts the shortcuts page, which asks the app for its commands, for view=shortcuts', async () => {
    window.history.pushState({}, '', '/?view=shortcuts');
    await import('./main');
    expect(document.documentElement.classList.contains('shortcuts-only')).toBe(true);
    expect(post).toHaveBeenCalledWith({ id: 'app-commands' });
    expect(window.ganymede).toBeDefined();
  });

  it('does not for the notebook page', async () => {
    window.history.pushState({}, '', '/');
    await import('./main');
    expect(document.documentElement.classList.contains('shortcuts-only')).toBe(false);
    expect(post).not.toHaveBeenCalledWith({ id: 'app-commands' });
  });
});
