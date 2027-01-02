import { CommandRegistry } from '@lumino/commands';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  GROUPS,
  PALETTE_SHORTCUTS,
  SHORTCUTS,
  PAGE_COMMAND_KEYS,
  appOwnsKey,
  appShortcuts,
  bindShortcuts,
  customizations,
  firesInTextField,
  formatKeys,
  isAltGrText,
  isCustomized,
  isMenuKey,
  keysFor,
  matches,
  problemWith,
  registerAppCommands,
  resetKeys,
  setKeys,
  subscribe,
  withKeys,
} from './shortcuts';

const key = (init: KeyboardEventInit) => new KeyboardEvent('keydown', init);

describe('shortcuts', () => {
  it('has one row per command, each in a group and with keys', () => {
    const ids = SHORTCUTS.map(s => s.id);
    expect(new Set(ids).size).toBe(ids.length);
    for (const s of SHORTCUTS) {
      expect(GROUPS).toContain(s.group);
      expect(s.keys.length).toBeGreaterThan(0);
    }
  });

  it('takes a change another page made, such as the app’s Settings (#332)', () => {
    const listener = vi.fn();
    const stop = subscribe(listener);
    try {
      localStorage.setItem('ganymede-ui:shortcuts', JSON.stringify({ delete: [['X']] }));
      window.dispatchEvent(new StorageEvent('storage', { key: 'ganymede-ui:shortcuts' }));
      expect(keysFor('delete')).toEqual([['X']]);
      expect(listener).toHaveBeenCalled();
      window.dispatchEvent(new StorageEvent('storage', { key: 'other' }));
      expect(listener).toHaveBeenCalledTimes(1);
    } finally {
      stop();
      resetKeys();
    }
  });

  it('reads an app command key from page storage in the shape the Apple harness seeds (#1169)', async () => {
    // The same literal as `UITestHarnessTests.testMenuKeysScriptSource`: the
    // app's UI-test seed writes this into storage before the page loads.
    localStorage.setItem('ganymede-ui:shortcuts', '{"app:toggle-zen":[["Accel Alt Y"]]}');
    try {
      vi.resetModules();
      const fresh = await import('./shortcuts');
      expect(fresh.customizations()).toEqual({ 'app:toggle-zen': [['Accel Alt Y']] });
    } finally {
      localStorage.removeItem('ganymede-ui:shortcuts');
      vi.resetModules();
    }
  });

  it('looks up keys by command', () => {
    expect(keysFor('delete')).toEqual([['D', 'D']]);
    expect(keysFor('no-such-command')).toEqual([]);
  });

  it('formats a sequence', () => {
    // Not a Mac in jsdom: modifiers are spelled out.
    expect(formatKeys(['Shift Enter'])).toBe('Shift+Enter');
    expect(formatKeys(['D', 'D'])).toBe('D D');
  });

  it('matches a keydown against a single-keystroke binding', () => {
    expect(matches(key({ key: 's', code: 'KeyS', keyCode: 83, ctrlKey: true }), 'save')).toBe(true);
    expect(matches(key({ key: 's', code: 'KeyS', keyCode: 83 }), 'save')).toBe(false);
    // Sequences don't match a single keydown.
    expect(matches(key({ key: 'd', code: 'KeyD', keyCode: 68 }), 'delete')).toBe(false);
  });
});

describe('customized shortcuts', () => {
  afterEach(() => resetKeys());

  it('replaces the defaults, persists, and resets', () => {
    const listener = vi.fn();
    const unsubscribe = subscribe(listener);
    setKeys('insert-below', [['N']]);
    expect(keysFor('insert-below')).toEqual([['N']]);
    expect(isCustomized('insert-below')).toBe(true);
    expect(JSON.parse(localStorage.getItem('ganymede-ui:shortcuts')!)).toEqual({
      'insert-below': [['N']],
    });
    expect(listener).toHaveBeenCalledOnce();

    resetKeys('insert-below');
    expect(keysFor('insert-below')).toEqual([['B']]);
    expect(localStorage.getItem('ganymede-ui:shortcuts')).toBeNull();
    unsubscribe();
  });

  it('drops an override that equals the defaults', () => {
    setKeys('save', [['Accel S']]);
    expect(isCustomized('save')).toBe(false);
  });

  it('applies to matches', () => {
    setKeys('save', [['Alt S']]);
    const altS = new KeyboardEvent('keydown', {
      key: 's',
      code: 'KeyS',
      keyCode: 83,
      altKey: true,
    });
    expect(matches(altS, 'save')).toBe(true);
  });

  it('refuses plain characters where text is typed, and bindings already taken', () => {
    expect(problemWith('run-cell', ['Q'])).toMatch(/types a character/);
    expect(problemWith('run-cell', ['Shift Q'])).toMatch(/types a character/);
    expect(problemWith('run-cell', ['Ctrl Q'])).toBeUndefined();
    expect(problemWith('insert-below', ['Q'])).toBeUndefined();
    expect(problemWith('insert-below', ['A'])).toBe('A is already Insert cell above.');
    // Edit and command mode never fire together.
    expect(problemWith('command-mode', ['Accel A'])).toBeUndefined();
    // Notebook shortcuts fire in both.
    expect(problemWith('insert-below', ['Shift Enter'])).toMatch(/Run cell, select below/);
  });

  it('rebinds a registry when the keys change', () => {
    const commands = new CommandRegistry();
    commands.addCommand('insert-below', { execute: () => {} });
    const bindings = bindShortcuts(commands, [['insert-below', ['.a', '.b']]]);
    const keys = () => commands.keyBindings.map(b => `${b.keys.join(' ')}@${b.selector}`);
    expect(keys()).toEqual(['B@.a', 'B@.b']);
    setKeys('insert-below', [['N'], ['Ctrl N']]);
    expect(keys()).toEqual(['N@.a', 'N@.b', 'Ctrl N@.a', 'Ctrl N@.b']);
    bindings.dispose();
    expect(keys()).toEqual([]);
  });
});

describe('AltGr (#1166)', () => {
  it('leaves an AltGraph keystroke to the cell', () => {
    const s = new KeyboardEvent('keydown', {
      key: 's',
      code: 'KeyS',
      keyCode: 83,
      ctrlKey: true,
      altKey: true,
      modifierAltGraph: true,
    });
    expect(isAltGrText(s, 'toggle-sidebar')).toBe(true);
    const zero = new KeyboardEvent('keydown', {
      key: '0',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
      modifierAltGraph: true,
    });
    expect(isAltGrText(zero, 'toggle-inspector')).toBe(true);
  });

  it('off a Mac, takes another character for the layout’s AltGr', () => {
    const brace = new KeyboardEvent('keydown', {
      key: '}',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    expect(isAltGrText(brace, 'toggle-inspector')).toBe(true);
    const acute = new KeyboardEvent('keydown', {
      key: 'ś',
      code: 'KeyS',
      keyCode: 83,
      ctrlKey: true,
      altKey: true,
    });
    expect(isAltGrText(acute, 'toggle-sidebar')).toBe(true);
  });

  describe('non-Latin layouts (#1183)', () => {
    const ctrlAlt = { ctrlKey: true, altKey: true };
    const k = (init: KeyboardEventInit) => new KeyboardEvent('keydown', { ...ctrlAlt, ...init });

    it('takes a Cyrillic or Greek letter on the binding’s own physical key', () => {
      const ru = k({ key: 'ы', code: 'KeyS', keyCode: 83 });
      expect(isAltGrText(ru, 'toggle-sidebar')).toBe(false);
      expect(isAltGrText(k({ key: 'σ', code: 'KeyS', keyCode: 83 }), 'toggle-sidebar')).toBe(false);
      // Lumino maps by keyCode, so the page's binding matches.
      expect(matches(ru, 'toggle-sidebar')).toBe(true);
    });

    it('takes a non-Latin letter on the binding’s own digit key', () => {
      // Thai Kedmanee: the 0 key types จ, so Ctrl+Alt+0 is the inspector's key.
      const th = k({ key: 'จ', code: 'Digit0', keyCode: 48 });
      expect(isAltGrText(th, 'toggle-inspector')).toBe(false);
      expect(matches(th, 'toggle-inspector')).toBe(true);
    });

    it('still takes AltGr text on a Latin layout', () => {
      expect(isAltGrText(k({ key: '}', code: 'Digit0', keyCode: 48 }), 'toggle-inspector')).toBe(
        true,
      );
      expect(isAltGrText(k({ key: 'ś', code: 'KeyS', keyCode: 83 }), 'toggle-sidebar')).toBe(true);
    });

    it('takes a non-Latin letter on another physical key for text', () => {
      expect(isAltGrText(k({ key: 'ы', code: 'KeyD', keyCode: 68 }), 'toggle-sidebar')).toBe(true);
      // A non-Latin letter on the digit key's own code is not a letter key's.
      expect(isAltGrText(k({ key: 'ы', code: 'Digit0', keyCode: 48 }), 'toggle-sidebar')).toBe(
        true,
      );
    });

    it('takes a non-letter character on the binding’s own physical key for text', () => {
      // A symbol is not a non-Latin letter, so only AltGraph or the character rule applies.
      expect(isAltGrText(k({ key: '}', code: 'KeyS', keyCode: 83 }), 'toggle-sidebar')).toBe(true);
    });

    it('lets a reported AltGraph win over the physical key', () => {
      const ru = k({ key: 'ы', code: 'KeyS', keyCode: 83, modifierAltGraph: true });
      expect(isAltGrText(ru, 'toggle-sidebar')).toBe(true);
    });

    it('follows a rebound key', () => {
      setKeys('toggle-inspector', [['Ctrl Alt K']]);
      try {
        const e = k({ key: 'л', code: 'KeyK', keyCode: 75 });
        expect(matches(e, 'toggle-inspector')).toBe(true);
        expect(isAltGrText(e, 'toggle-inspector')).toBe(false);
        // The old key's physical code no longer counts.
        expect(isAltGrText(k({ key: 'ю', code: 'Digit0', keyCode: 48 }), 'toggle-inspector')).toBe(
          true,
        );
      } finally {
        resetKeys('toggle-inspector');
      }
    });

    it('on a Mac, is false as before', async () => {
      const { Platform } = await import('@lumino/domutils');
      const wasMac = Platform.IS_MAC;
      vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
      Reflect.set(Platform, 'IS_MAC', true);
      vi.resetModules();
      try {
        const mac = await import('./shortcuts');
        expect(mac.isAltGrText(k({ key: 'ы', code: 'KeyD', keyCode: 68 }), 'toggle-sidebar')).toBe(
          false,
        );
      } finally {
        Reflect.set(Platform, 'IS_MAC', wasMac);
        vi.restoreAllMocks();
        vi.resetModules();
      }
    });
  });

  it('on a Mac, ⌘ with a reported AltGraph is not text (#1170)', async () => {
    const { Platform } = await import('@lumino/domutils');
    // Importing shortcuts on a Mac sets Lumino's flag; put it back.
    const wasMac = Platform.IS_MAC;
    const platform = vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    try {
      vi.resetModules();
      const fresh = await import('./shortcuts');
      const init = { key: '/', code: 'Slash', metaKey: true, altKey: true, modifierAltGraph: true };
      expect(fresh.isAltGrText(key(init), 'palette:show-shortcuts')).toBe(false);
      // Without ⌘ the report stands.
      expect(fresh.isAltGrText(key({ ...init, metaKey: false }), 'palette:show-shortcuts')).toBe(
        true,
      );
    } finally {
      Reflect.set(Platform, 'IS_MAC', wasMac);
      platform.mockRestore();
      vi.resetModules();
    }
  });

  it('takes the bound key’s own character, in either case', () => {
    const ctrlAlt = { ctrlKey: true, altKey: true };
    expect(
      isAltGrText(key({ key: 's', code: 'KeyS', keyCode: 83, ...ctrlAlt }), 'toggle-sidebar'),
    ).toBe(false);
    expect(
      isAltGrText(key({ key: 'S', code: 'KeyS', keyCode: 83, ...ctrlAlt }), 'toggle-sidebar'),
    ).toBe(false);
    expect(
      isAltGrText(key({ key: '0', code: 'Digit0', keyCode: 48, ...ctrlAlt }), 'toggle-inspector'),
    ).toBe(false);
  });

  it('takes a rebound key’s own character (#1166)', () => {
    setKeys('toggle-sidebar', [['Ctrl Alt B']]);
    try {
      const ctrlAlt = { ctrlKey: true, altKey: true };
      const b = key({ key: 'b', code: 'KeyB', keyCode: 66, ...ctrlAlt });
      expect(matches(b, 'toggle-sidebar')).toBe(true);
      expect(isAltGrText(b, 'toggle-sidebar')).toBe(false);
      // The old key's character is now the layout's.
      expect(
        isAltGrText(key({ key: 'ś', code: 'KeyS', keyCode: 83, ...ctrlAlt }), 'toggle-sidebar'),
      ).toBe(true);
    } finally {
      resetKeys('toggle-sidebar');
    }
  });

  it('leaves a rebinding without Ctrl+Alt alone', () => {
    setKeys('toggle-sidebar', [['Ctrl Shift E']]);
    try {
      const e = key({ key: 'E', code: 'KeyE', keyCode: 69, ctrlKey: true, shiftKey: true });
      expect(matches(e, 'toggle-sidebar')).toBe(true);
      expect(isAltGrText(e, 'toggle-sidebar')).toBe(false);
    } finally {
      resetKeys('toggle-sidebar');
    }
  });

  it('on a Mac, keeps the binding whatever the key says: ⌃⌥ types nothing', async () => {
    const { Platform } = await import('@lumino/domutils');
    const wasMac = Platform.IS_MAC;
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    Reflect.set(Platform, 'IS_MAC', true);
    vi.resetModules();
    try {
      const macShortcuts = await import('./shortcuts');
      expect(macShortcuts.IS_MAC).toBe(true);
      const brace = new KeyboardEvent('keydown', {
        key: '}',
        code: 'Digit0',
        keyCode: 48,
        ctrlKey: true,
        altKey: true,
      });
      expect(macShortcuts.isAltGrText(brace, 'toggle-inspector')).toBe(false);
    } finally {
      Reflect.set(Platform, 'IS_MAC', wasMac);
      vi.restoreAllMocks();
      vi.resetModules();
    }
  });
});

describe('Mac keybinding precedence (#885)', () => {
  it('leaves Shift+Cmd+Enter unbound on Mac so Fill Window keeps precedence', async () => {
    const { Platform } = await import('@lumino/domutils');
    const wasMac = Platform.IS_MAC;
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    Reflect.set(Platform, 'IS_MAC', true);
    vi.resetModules();
    try {
      const macShortcuts = await import('./shortcuts');
      const { CommandRegistry: MacCommandRegistry } = await import('@lumino/commands');
      const cmdShiftEnter = key({
        key: 'Enter',
        code: 'Enter',
        keyCode: 13,
        shiftKey: true,
        metaKey: true,
      });
      expect(macShortcuts.IS_MAC).toBe(true);
      expect(MacCommandRegistry.keystrokeForKeydownEvent(cmdShiftEnter)).toBe('Shift Cmd Enter');
      for (const s of macShortcuts.SHORTCUTS) {
        expect(macShortcuts.matches(cmdShiftEnter, s.id), s.id).toBe(false);
      }
    } finally {
      Reflect.set(Platform, 'IS_MAC', wasMac);
      vi.restoreAllMocks();
      vi.resetModules();
    }
  });
});

describe('keys for the palette’s commands (#1169)', () => {
  afterEach(() => {
    resetKeys();
    localStorage.clear();
  });

  it('has a row per fixed command, none in SHORTCUTS, with no key by default but Keyboard Shortcuts', () => {
    const ids = PALETTE_SHORTCUTS.map(s => s.id);
    expect(new Set(ids).size).toBe(ids.length);
    expect(ids).toEqual(expect.arrayContaining(['palette:run-all', 'palette:export:script']));
    const shortcutIds = new Set(SHORTCUTS.map(s => s.id));
    for (const s of PALETTE_SHORTCUTS) {
      // Keyboard Shortcuts (#1170) has the notebook's H and ? beside its own key.
      if (s.command !== 'show-shortcuts') {
        expect(shortcutIds.has(s.command), s.id).toBe(false);
        expect(keysFor(s.id)).toEqual([]);
      }
    }
    expect(keysFor('palette:show-shortcuts')).toEqual([['Accel Alt /']]);
  });

  it('drops Keyboard Shortcuts’ default key when the person gave it to another command (#1170)', () => {
    // A key from before the default existed: the person's own binding wins.
    setKeys('palette:run-all', [['Accel Alt /']]);
    expect(keysFor('palette:run-all')).toEqual([['Accel Alt /']]);
    expect(keysFor('palette:show-shortcuts')).toEqual([]);
    expect(isCustomized('palette:show-shortcuts')).toBe(false);
    // Another key leaves the default alone, and giving the key back returns it.
    setKeys('palette:run-all', [['Accel Shift R']]);
    expect(keysFor('palette:show-shortcuts')).toEqual([['Accel Alt /']]);
    setKeys('palette:run-all', [['Accel Alt /']]);
    resetKeys('palette:run-all');
    expect(keysFor('palette:show-shortcuts')).toEqual([['Accel Alt /']]);
    // Its own override is the person's, whatever the others hold.
    setKeys('palette:show-shortcuts', [['Alt F6']]);
    expect(keysFor('palette:show-shortcuts')).toEqual([['Alt F6']]);
  });

  it('drops Format File’s default when the person gave its key to another command', () => {
    expect(keysFor('format-file')).toEqual([['Alt Shift F']]);
    setKeys('palette:run-all', [['Alt Shift F']]);
    try {
      expect(keysFor('format-file')).toEqual([]);
    } finally {
      resetKeys();
    }
    expect(keysFor('format-file')).toEqual([['Alt Shift F']]);
  });

  it('has Find References on Shift-F12, its default given up like Format File’s (#1541)', () => {
    expect(keysFor('find-references')).toEqual([['Shift F12']]);
    setKeys('palette:run-all', [['Shift F12']]);
    try {
      expect(keysFor('find-references')).toEqual([]);
    } finally {
      resetKeys();
    }
  });

  it('drops the notebook’s `?` default when the person gave it to another command row (#1170)', () => {
    expect(keysFor('show-shortcuts')).toEqual([['H'], ['Shift /']]);
    setKeys('edit-mode', [['Enter'], ['Shift /']]);
    try {
      expect(keysFor('edit-mode')).toEqual([['Enter'], ['Shift /']]);
      expect(keysFor('show-shortcuts')).toEqual([['H']]);
      expect(isCustomized('show-shortcuts')).toBe(false);
    } finally {
      resetKeys();
    }
    expect(keysFor('show-shortcuts')).toEqual([['H'], ['Shift /']]);
    // Its own override is the person's, whatever the others hold.
    setKeys('edit-mode', [['Shift /']]);
    setKeys('show-shortcuts', [['G'], ['Shift /']]);
    try {
      expect(keysFor('show-shortcuts')).toEqual([['G'], ['Shift /']]);
    } finally {
      resetKeys();
    }
  });

  it('keeps a key set for one, and resets it alone or with the rest', () => {
    setKeys('palette:run-all', [['Accel Shift R']]);
    setKeys('palette:export:script', [['Alt F5']]);
    expect(keysFor('palette:run-all')).toEqual([['Accel Shift R']]);
    expect(isCustomized('palette:run-all')).toBe(true);
    expect(JSON.parse(localStorage.getItem('ganymede-ui:shortcuts')!)).toEqual({
      'palette:run-all': [['Accel Shift R']],
      'palette:export:script': [['Alt F5']],
    });

    resetKeys('palette:run-all');
    expect(keysFor('palette:run-all')).toEqual([]);
    expect(keysFor('palette:export:script')).toEqual([['Alt F5']]);

    // No keys is the default, so it is no override.
    setKeys('palette:export:script', []);
    expect(isCustomized('palette:export:script')).toBe(false);
    setKeys('palette:restart', [['Alt F6']]);
    resetKeys();
    expect(keysFor('palette:restart')).toEqual([]);
    expect(localStorage.getItem('ganymede-ui:shortcuts')).toBeNull();
  });

  it('drops palette ids it doesn’t know when loading, and keeps the others', () => {
    localStorage.setItem(
      'ganymede-ui:shortcuts',
      JSON.stringify({
        'palette:no-such': [['Alt F5']],
        'palette:export:pdf': [['Alt F6']],
        'palette:restart': [['Alt F7']],
        delete: [['X']],
      }),
    );
    window.dispatchEvent(new StorageEvent('storage', { key: 'ganymede-ui:shortcuts' }));
    expect(keysFor('palette:restart')).toEqual([['Alt F7']]);
    expect(keysFor('delete')).toEqual([['X']]);
    expect(Object.keys(customizations()).sort()).toEqual(['delete', 'palette:restart']);
  });

  it('refuses a bare letter, as for any shortcut that fires while typing', () => {
    expect(problemWith('palette:run-all', ['Q'])).toMatch(/types a character/);
    expect(problemWith('palette:run-all', ['Shift Q'])).toMatch(/types a character/);
    expect(problemWith('palette:run-all', ['Accel Shift R'])).toBeUndefined();
    expect(problemWith('palette:run-all', ['F5'])).toBeUndefined();
  });

  it('refuses bare editing and navigation keys, with or without Shift, but not F-keys', () => {
    for (const name of [
      'Enter',
      'Escape',
      'Tab',
      'Backspace',
      'Delete',
      'Space',
      'ArrowUp',
      'ArrowDown',
      'ArrowLeft',
      'ArrowRight',
      'Home',
      'End',
      'PageUp',
      'PageDown',
    ]) {
      expect(problemWith('palette:run-all', [name]), name).toMatch(/edits or moves/);
      expect(problemWith('palette:run-all', [`Shift ${name}`]), `Shift ${name}`).toMatch(
        /edits or moves/,
      );
      expect(problemWith('palette:run-all', [`Alt ${name}`]) ?? '', `Alt ${name}`).not.toMatch(
        /edits or moves/,
      );
    }
    expect(problemWith('palette:run-all', ['Shift F5'])).toBeUndefined();
    // Other shortcuts keep their own defaults, such as Enter.
    expect(problemWith('run-cell', ['Enter'])).toMatch(/already Edit cell/);
  });

  it('finds a clash with an existing shortcut, in any group', () => {
    // A default of Command mode and one of Edit mode, and the app's.
    expect(problemWith('palette:run-all', ['Accel A'])).toBe('Ctrl+A is already Select all cells.');
    expect(problemWith('palette:run-all', ['F12'])).toBe('F12 is already Go to Definition.');
    expect(problemWith('palette:run-all', ['Accel S'])).toBe('Ctrl+S is already Save.');
  });

  it('finds a clash with another palette command, and lets a command keep its own key', () => {
    setKeys('palette:run-all', [['Accel Shift R']]);
    expect(problemWith('palette:restart', ['Accel Shift R'])).toBe(
      'Ctrl+Shift+R is already Run All Cells.',
    );
    expect(problemWith('palette:run-all', ['Accel Shift R'])).toBeUndefined();
  });

  it('finds a clash when an existing shortcut is bound to a palette command’s key', () => {
    setKeys('palette:run-all', [['Accel Shift R']]);
    // Command mode's shortcuts see it too.
    expect(problemWith('delete', ['Accel Shift R'])).toBe('Ctrl+Shift+R is already Run All Cells.');
    expect(problemWith('find', ['Accel Shift R'])).toBe('Ctrl+Shift+R is already Run All Cells.');
    expect(problemWith('delete', ['Accel Shift T'])).toBeUndefined();
  });

  it('matches a keydown against the key set', () => {
    setKeys('palette:run-all', [['Accel Shift R']]);
    expect(
      matches(
        key({ key: 'R', code: 'KeyR', keyCode: 82, ctrlKey: true, shiftKey: true }),
        'palette:run-all',
      ),
    ).toBe(true);
  });

  it('wants ⌘ or ⌃ in a text field on a Mac, where ⌥ types, and Ctrl, Alt or ⌘ elsewhere', () => {
    const none = { ctrlKey: false, altKey: false, metaKey: false };
    expect(firesInTextField(none, true)).toBe(false);
    expect(firesInTextField({ ...none, altKey: true }, true)).toBe(false);
    expect(firesInTextField({ ...none, metaKey: true }, true)).toBe(true);
    expect(firesInTextField({ ...none, ctrlKey: true }, true)).toBe(true);
    expect(firesInTextField(none, false)).toBe(false);
    expect(firesInTextField({ ...none, altKey: true }, false)).toBe(true);
    expect(firesInTextField({ ...none, ctrlKey: true }, false)).toBe(true);
    expect(firesInTextField({ ...none, metaKey: true }, false)).toBe(true);
  });
});

describe('the app’s own commands (#1169)', () => {
  const app = (id: string, label: string, keystroke: string, rebindable = true) => ({
    id,
    label,
    group: 'View',
    keys: '',
    enabled: true,
    keystroke,
    rebindable,
  });
  let post: ReturnType<typeof vi.fn>;
  const inApp = () => {
    post = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: post } } });
  };
  const postsOf = (id: string) =>
    post.mock.calls.map(c => c[0] as { id: string }).filter(m => m.id === id);

  afterEach(() => {
    registerAppCommands([]);
    resetKeys();
    localStorage.clear();
    vi.unstubAllGlobals();
    vi.resetModules();
  });

  it('refuses a key the app’s fixed menu keys have, rebindable or not', () => {
    registerAppCommands([
      app('menu:open', 'Open…', 'Accel O'),
      app('key:new-notebook', 'New Notebook', 'Accel N', false),
      app('key:copy', 'Copy', 'Accel C', false),
    ]);
    // A fixed key the app lists only for this check.
    expect(problemWith('app:menu:open', ['Accel N'])).toMatch(/is already New Notebook\.$/);
    expect(problemWith('palette:run-all', ['Accel C'])).toMatch(/is already Copy\.$/);
    expect(problemWith('palette:run-all', ['Accel N'])).toMatch(/is already New Notebook\.$/);
    // Its own key is no clash with itself.
    expect(problemWith('app:menu:open', ['Accel O'])).toBeUndefined();
  });

  it('refuses the Mac system’s menu keys the app lists for the check (⌘Q, ⌘M, …)', async () => {
    // On a Mac, where ⌘ is Accel: elsewhere Ctrl+M is the notebook's own key.
    const { Platform } = await import('@lumino/domutils');
    const wasMac = Platform.IS_MAC;
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    Reflect.set(Platform, 'IS_MAC', true);
    vi.resetModules();
    const fresh = await import('./shortcuts');
    const { problemWith, registerAppCommands } = fresh;
    try {
      registerAppCommands([
        app('toggle-zen', 'Enter or Exit Zen Mode', 'Accel Ctrl Z'),
        app('toggle-toolbar', 'Show or Hide Toolbar', 'Accel Alt T'),
        app('key:quit', 'Quit', 'Accel Q', false),
        app('key:minimize', 'Minimize', 'Accel M', false),
        app('key:enter-full-screen', 'Enter Full Screen', 'Accel Ctrl F', false),
        app('key:command-palette', 'Command Palette…', 'Accel Shift P', false),
      ]);
      expect(problemWith('app:toggle-zen', ['Accel M'])).toMatch(/is already Minimize\.$/);
      expect(problemWith('app:toggle-toolbar', ['Accel Q'])).toMatch(/is already Quit\.$/);
      expect(problemWith('app:toggle-zen', ['Accel Ctrl F'])).toMatch(
        /is already Enter Full Screen\.$/,
      );
      // The page's palette rebound, the menu's fixed ⇧⌘P is still taken.
      fresh.setKeys('command-palette', [['Accel Alt P']]);
      expect(problemWith('app:toggle-zen', ['Accel Shift P'])).toMatch(
        /is already Command Palette…\.$/,
      );
      // Without the rows the keys are free, which is what the app's list fixes.
      registerAppCommands([app('toggle-zen', 'Enter or Exit Zen Mode', 'Accel Ctrl Z')]);
      expect(problemWith('app:toggle-zen', ['Accel M'])).toBeUndefined();
      expect(problemWith('app:toggle-zen', ['Accel Q'])).toBeUndefined();
    } finally {
      // This module's own listeners must not outlive the test.
      registerAppCommands([]);
      fresh.resetKeys();
      Reflect.set(Platform, 'IS_MAC', wasMac);
    }
  });

  it('refuses a second keystroke, a function key, and Shift with a symbol or digit', () => {
    registerAppCommands([app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z')]);
    expect(problemWith('app:toggle-zen', ['Ctrl K', 'Ctrl L'])).toBe(
      'A menu key is a single keystroke.',
    );
    expect(problemWith('app:toggle-zen', ['Ctrl F5'])).toMatch(/can't be a menu key/);
    // AppKit matches the character, so ⇧= would be "+": not what was recorded.
    expect(problemWith('app:toggle-zen', ['Accel Shift ='])).toMatch(
      /the menu matches the character Shift types/,
    );
    expect(problemWith('app:toggle-zen', ['Accel Shift 9'])).toMatch(/Shift types/);
    // A letter and a named key keep Shift.
    expect(problemWith('app:toggle-zen', ['Accel Shift K'])).toBeUndefined();
    expect(problemWith('app:toggle-zen', ['Accel Shift Tab'])).toBeUndefined();
    // The page's own rows keep theirs.
    expect(problemWith('palette:run-all', ['Accel Shift ='])).toBeUndefined();
  });

  it('takes the code font’s ⌘+ as ⌘=, which AppKit fires it for', () => {
    registerAppCommands([app('menu:code-font-bigger', 'Bigger Code Font', 'Accel =')]);
    expect(problemWith('palette:run-all', ['Accel ='])).toMatch(/is already Bigger Code Font\./);
  });

  it('sends the keys another page of the origin changed (a storage event)', () => {
    inApp();
    registerAppCommands([app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z')]);
    expect(post).toHaveBeenLastCalledWith({ id: 'app-command-keys', keys: { 'toggle-zen': null } });
    localStorage.setItem(
      'ganymede-ui:shortcuts',
      JSON.stringify({ 'app:toggle-zen': [['Ctrl K']] }),
    );
    window.dispatchEvent(new StorageEvent('storage', { key: 'ganymede-ui:shortcuts' }));
    expect(post).toHaveBeenLastCalledWith({
      id: 'app-command-keys',
      keys: { 'toggle-zen': 'Ctrl K' },
    });
  });

  describe('Keyboard Shortcuts’ key on the iPad (#1345)', () => {
    const owner = () => app('menu:keyboard-shortcuts', 'Keyboard Shortcuts', 'Accel Alt /');

    it('is the page’s until the app lists the menu item', () => {
      inApp();
      expect(appOwnsKey('palette:show-shortcuts')).toBe(false);
      registerAppCommands([app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z')]);
      expect(appOwnsKey('palette:show-shortcuts')).toBe(false);
      expect(isMenuKey('palette:show-shortcuts')).toBe(false);
      // The page's row takes a function key and two keystrokes, as before.
      expect(problemWith('palette:show-shortcuts', ['Alt F6'])).toBeUndefined();
      expect(problemWith('palette:show-shortcuts', ['Ctrl K', 'Ctrl L'])).toBeUndefined();
    });

    it('moves to the app when it lists the item, with no row of its own', () => {
      inApp();
      registerAppCommands([owner()]);
      expect(appOwnsKey('palette:show-shortcuts')).toBe(true);
      expect(isMenuKey('palette:show-shortcuts')).toBe(true);
      expect(appShortcuts().map(a => a.id)).toEqual([]);
      // The default key is the menu's own: null.
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': null },
      });
      registerAppCommands([]);
      expect(appOwnsKey('palette:show-shortcuts')).toBe(false);
    });

    it('sends the person’s key, and "" for none, as the menu key', () => {
      inApp();
      registerAppCommands([owner()]);
      setKeys('palette:show-shortcuts', [['Accel Alt K']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': 'Accel Alt K' },
      });
      setKeys('palette:show-shortcuts', []);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': '' },
      });
      resetKeys('palette:show-shortcuts');
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': null },
      });
    });

    it('sends "" when another command holds the default, so the menu doesn’t take it', () => {
      inApp();
      registerAppCommands([owner()]);
      setKeys('palette:run-all', [['Accel Alt /']]);
      expect(keysFor('palette:show-shortcuts')).toEqual([]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': '' },
      });
      resetKeys('palette:run-all');
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': null },
      });
    });

    it('sends "" for a stored key that isn’t a single menu key', () => {
      inApp();
      registerAppCommands([owner()]);
      // Stored before the row was held to a menu key.
      setKeys('palette:show-shortcuts', [['Alt F6']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': '' },
      });
      setKeys('palette:show-shortcuts', [['Ctrl K', 'Ctrl L']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': '' },
      });
      // A valid first binding is what the menu gets.
      setKeys('palette:show-shortcuts', [['Accel Alt K'], ['Alt F6']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'menu:keyboard-shortcuts': 'Accel Alt K' },
      });
    });

    it('lists and notifies with only the owned item, and sends its keys once', () => {
      inApp();
      const listener = vi.fn();
      const stop = subscribe(listener);
      try {
        registerAppCommands([owner()]);
        expect(listener).toHaveBeenCalledTimes(1);
        expect(postsOf('app-command-keys')).toHaveLength(1);
        // The same list again changes nothing and resends nothing.
        registerAppCommands([owner()]);
        expect(listener).toHaveBeenCalledTimes(1);
        expect(post).toHaveBeenCalledTimes(2);
      } finally {
        stop();
      }
    });

    it('holds the row to what a menu key can be', () => {
      inApp();
      registerAppCommands([owner()]);
      expect(problemWith('palette:show-shortcuts', ['Ctrl K', 'Ctrl L'])).toBe(
        'A menu key is a single keystroke.',
      );
      expect(problemWith('palette:show-shortcuts', ['Alt F6'])).toMatch(/can't be a menu key/);
      expect(problemWith('palette:show-shortcuts', ['Accel Shift ='])).toMatch(/Shift types/);
      expect(problemWith('palette:show-shortcuts', ['Accel Alt K'])).toBeUndefined();
    });
  });

  describe('the keys of the page’s commands that the app’s controls run (#1684)', () => {
    const zen = () => app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z');
    const defaults = {
      'run-and-advance': 'Shift+Enter',
      'palette:trust': '',
      'palette:notebook-access': '',
      'palette:agent-reset': '',
      'palette:toggle-journal': '',
      'palette:interrupt': '',
    };
    const pageKeys = (keys: Partial<typeof defaults> = {}) => ({
      id: 'page-command-keys',
      keys: { ...defaults, ...keys },
    });
    const sent = () => postsOf('page-command-keys');

    it('are all six, sent when the app’s list arrives', () => {
      inApp();
      expect(PAGE_COMMAND_KEYS).toEqual(Object.keys(defaults));
      registerAppCommands([zen()]);
      expect(sent()).toEqual([pageKeys()]);
    });

    it('are sent to an app that lists only the item that owns a palette row', () => {
      inApp();
      registerAppCommands([app('menu:keyboard-shortcuts', 'Keyboard Shortcuts', 'Accel Alt /')]);
      expect(sent()).toEqual([pageKeys()]);
    });

    it.each(PAGE_COMMAND_KEYS)('are sent again when the key of %s changes', id => {
      inApp();
      registerAppCommands([zen()]);
      const set = () => {
        setKeys(id, [['Accel Alt K']]);
        expect(sent().at(-1)).toEqual(pageKeys({ [id]: 'Ctrl+Alt+K' }));
      };
      set();
      setKeys(id, []);
      expect(sent().at(-1)).toEqual(pageKeys({ [id]: '' }));
      set();
      resetKeys(id);
      expect(sent().at(-1)).toEqual(pageKeys());
    });

    it('are sent after a change another page made (a storage event)', () => {
      inApp();
      registerAppCommands([zen()]);
      localStorage.setItem(
        'ganymede-ui:shortcuts',
        JSON.stringify({ 'palette:trust': [['Ctrl J']] }),
      );
      window.dispatchEvent(new StorageEvent('storage', { key: 'ganymede-ui:shortcuts' }));
      expect(sent()).toEqual([pageKeys(), pageKeys({ 'palette:trust': 'Ctrl+J' })]);
    });

    it('are not sent twice for the same values', () => {
      inApp();
      registerAppCommands([zen()]);
      // The app's list again, with another item; an unrelated shortcut; and
      // one of the app's own keys, which is sent while the page's are not.
      registerAppCommands([zen(), app('menu:open', 'Open…', 'Accel O')]);
      setKeys('delete', [['X', 'X']]);
      setKeys('app:toggle-zen', [['Ctrl K']]);
      expect(sent()).toEqual([pageKeys()]);
      expect(postsOf('app-command-keys')).toHaveLength(3);
    });

    it('are sent when the app’s own keys did not change, and with no rebindable item', () => {
      inApp();
      registerAppCommands([app('key:quit', 'Quit', 'Accel Q', false)]);
      setKeys('palette:trust', [['Ctrl J']]);
      expect(postsOf('app-command-keys')).toEqual([]);
      expect(sent()).toEqual([pageKeys(), pageKeys({ 'palette:trust': 'Ctrl+J' })]);
    });

    it('are written as a tooltip writes them, a sequence and a function key too', () => {
      inApp();
      setKeys('palette:trust', [['Ctrl K', 'Ctrl L']]);
      setKeys('palette:agent-reset', [['F6'], ['Alt N']]);
      registerAppCommands([zen()]);
      expect(sent()).toEqual([
        pageKeys({ 'palette:trust': 'Ctrl+K Ctrl+L', 'palette:agent-reset': 'F6' }),
      ]);
      expect(withKeys('x', 'palette:trust')).toBe('x (Ctrl+K Ctrl+L)');
      expect(withKeys('x', 'palette:agent-reset')).toBe('x (F6)');
    });

    it('are not sent before the app’s list, nor to an app that lists nothing', () => {
      inApp();
      setKeys('palette:trust', [['Ctrl J']]);
      registerAppCommands([]);
      expect(post).not.toHaveBeenCalled();
    });

    it('are forgotten with the app’s list, so the next list gets them', () => {
      inApp();
      registerAppCommands([zen()]);
      registerAppCommands([]);
      registerAppCommands([zen()]);
      expect(sent()).toEqual([pageKeys(), pageKeys()]);
    });

    it('are not recorded as sent where there is no app to take them', () => {
      registerAppCommands([zen()]);
      inApp();
      registerAppCommands([zen()]);
      expect(sent()).toEqual([pageKeys()]);
    });
  });

  // Last: a re-imported module keeps its `storage` listener on the window.
  it('keeps an app row’s override across a reload, and sends it once the app lists it', async () => {
    inApp();
    localStorage.setItem(
      'ganymede-ui:shortcuts',
      JSON.stringify({
        'app:toggle-zen': [['Ctrl K']],
        'app:toggle-toolbar': [],
        'app:gone:no-longer': [['Ctrl J']],
      }),
    );
    vi.resetModules();
    const fresh = await import('./shortcuts');
    // Before the app has listed anything, the page has its keys.
    expect(fresh.keysFor('app:toggle-zen')).toEqual([['Ctrl K']]);
    expect(fresh.customizations()).toHaveProperty('app:toggle-toolbar');
    expect(post).not.toHaveBeenCalled();

    fresh.registerAppCommands([
      app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z'),
      app('toggle-toolbar', 'Hide Toolbar', 'Accel Alt T'),
      app('toggle-inspector', 'Show Inspector', 'Accel Alt 0'),
      app('toggle-sidebar', 'Hide Sidebar', 'Accel Ctrl S', false),
    ]);
    // A keystroke, '' for a key taken away, null for the app's own; the
    // system's item is not sent.
    expect(postsOf('app-command-keys')).toHaveLength(1);
    expect(post).toHaveBeenCalledWith({
      id: 'app-command-keys',
      keys: { 'toggle-zen': 'Ctrl K', 'toggle-toolbar': '', 'toggle-inspector': null },
    });
    // The same list again sends nothing more.
    fresh.registerAppCommands([
      app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z'),
      app('toggle-toolbar', 'Hide Toolbar', 'Accel Alt T'),
      app('toggle-inspector', 'Show Inspector', 'Accel Alt 0'),
      app('toggle-sidebar', 'Hide Sidebar', 'Accel Ctrl S', false),
    ]);
    // Its keys and the page's, once each.
    expect(post).toHaveBeenCalledTimes(2);
  });
});

describe('withKeys', () => {
  afterEach(() => resetKeys());

  it('ends a label with the first binding the command has now', () => {
    expect(withKeys('Run Cell', 'run-and-advance')).toBe('Run Cell (Shift+Enter)');
    setKeys('run-and-advance', [['Alt R'], ['Alt T']]);
    expect(withKeys('Run Cell', 'run-and-advance')).toBe('Run Cell (Alt+R)');
    setKeys('run-and-advance', []);
    expect(withKeys('Run Cell', 'run-and-advance')).toBe('Run Cell');
    expect(withKeys('Delete', 'delete')).toBe('Delete (D D)');
  });

  it('takes the next id when the first has no key', () => {
    expect(withKeys('Interrupt', 'palette:interrupt', 'run-cell')).toBe('Interrupt (Ctrl+Enter)');
    expect(withKeys('Interrupt', 'palette:interrupt', 'nothing')).toBe('Interrupt');
  });

  it('writes a Mac’s glyphs together, and a sequence’s strokes apart', async () => {
    const { Platform } = await import('@lumino/domutils');
    const wasMac = Platform.IS_MAC;
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    Reflect.set(Platform, 'IS_MAC', true);
    vi.resetModules();
    try {
      const mac = await import('./shortcuts');
      expect(mac.withKeys('Move cell up', 'move-up')).toBe('Move cell up (⌃⇧↑)');
      expect(mac.withKeys('Delete', 'delete')).toBe('Delete (D D)');
      expect(mac.withKeys('Run Cell', 'run-and-advance')).toBe('Run Cell (⇧↩)');
    } finally {
      Reflect.set(Platform, 'IS_MAC', wasMac);
      vi.restoreAllMocks();
      vi.resetModules();
    }
  });

  it('names no browser-only key in the apps', () => {
    expect(withKeys('Hide Sidebar', 'toggle-sidebar')).toBe('Hide Sidebar (Ctrl+Alt+S)');
    history.replaceState(null, '', '/?chrome=native');
    try {
      expect(withKeys('Hide Sidebar', 'toggle-sidebar')).toBe('Hide Sidebar');
    } finally {
      history.replaceState(null, '', '/');
    }
  });

  it('names no key the app’s menu owns', () => {
    expect(withKeys('Close', 'toggle-inspector')).toBe('Close (Ctrl+Alt+0)');
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: () => {} } } });
    try {
      expect(withKeys('Close', 'toggle-inspector')).toBe('Close');
    } finally {
      vi.unstubAllGlobals();
    }
  });
});
