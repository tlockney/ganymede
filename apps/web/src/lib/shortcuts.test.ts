import { CommandRegistry } from '@lumino/commands';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  GROUPS,
  SHORTCUTS,
  bindShortcuts,
  formatKeys,
  isAltGrText,
  isCustomized,
  keysFor,
  matches,
  problemWith,
  resetKeys,
  setKeys,
  subscribe,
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
