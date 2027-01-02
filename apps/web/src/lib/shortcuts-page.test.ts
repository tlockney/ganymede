import { afterEach, describe, expect, it, vi } from 'vitest';
import { keysFor, registerAppCommands, resetKeys } from './shortcuts';
import { startShortcutsPage } from './shortcuts-page';

const item = (id: string, keystroke: string, rebindable = true) =>
  JSON.stringify([
    { id, label: id, group: 'View', keys: '', enabled: true, keystroke, rebindable },
  ]);

describe('the Settings › Shortcuts page’s hook for the app (#1169)', () => {
  afterEach(() => {
    delete window.ganymede;
    registerAppCommands([]);
    resetKeys();
    vi.unstubAllGlobals();
  });

  it('asks the app for its commands and takes the list the app sends', async () => {
    const post = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: post } } });
    const stop = startShortcutsPage();
    expect(post).toHaveBeenCalledWith({ id: 'app-commands' });

    expect(await window.ganymede!.command('app-commands', item('toggle-zen', 'Accel Ctrl Z'))).toBe(
      true,
    );
    expect(keysFor('app:toggle-zen')).toEqual([['Accel Ctrl Z']]);
    // The page's keys for the app's own controls (#1684).
    expect(post).toHaveBeenCalledWith({
      id: 'page-command-keys',
      keys: {
        'run-and-advance': 'Shift+Enter',
        'palette:trust': '',
        'palette:notebook-access': '',
        'palette:agent-reset': '',
        'palette:toggle-journal': '',
        'palette:interrupt': '',
      },
    });
    // The keys, once, with the app's own.
    expect(post).toHaveBeenLastCalledWith({ id: 'app-command-keys', keys: { 'toggle-zen': null } });

    expect(await window.ganymede!.command('app-commands', 'not an array')).toBe(false);
    expect(await window.ganymede!.command('toggle-zen')).toBe(false);
    stop();
    expect(window.ganymede).toBeUndefined();
  });

  it('asks nothing in a browser, which has no app', () => {
    const stop = startShortcutsPage();
    expect(window.ganymede).toBeDefined();
    stop();
  });
});
