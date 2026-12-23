import { afterEach, describe, expect, it, vi } from 'vitest';
import { CommandRegistry } from '@lumino/commands';
import type { Notebook } from '@jupyterlab/notebook';
import {
  BAR_KEYS,
  type BarKey,
  type Mod,
  barKeys,
  chordFor,
  interceptTyped,
  namedChord,
  sendChord,
  editingTarget,
  heightWithoutKeyboard,
  keepCaretAbove,
  keyboardUp,
  pressBarKey,
  resetHeights,
  takesText,
  typeText,
} from './keyboard-bar';

/** A notebook whose active cell's editor is a textarea, focused. */
function editingNotebook(mode: 'edit' | 'command' = 'edit') {
  const host = document.createElement('div');
  const input = document.createElement('textarea');
  host.append(input);
  document.body.append(host);
  input.focus();
  const replaceSelection = vi.fn();
  const notebook = {
    mode,
    activeCell: { editor: { host, replaceSelection } },
  } as unknown as Notebook;
  return { notebook, input, replaceSelection };
}

const byLabel = (label: string) => BAR_KEYS.find(k => k.label === label) as BarKey;

describe('keyboard bar', () => {
  afterEach(() => {
    document.body.replaceChildren();
    resetHeights();
    vi.restoreAllMocks();
  });

  it('shows only for an on-screen keyboard', () => {
    expect(keyboardUp({ height: 400, scale: 1 }, 800)).toBe(true);
    // A hardware keyboard, or none: the visual viewport fills the window.
    expect(keyboardUp({ height: 800, scale: 1 }, 800)).toBe(false);
    // The browser's own bars.
    expect(keyboardUp({ height: 740, scale: 1 }, 800)).toBe(false);
    // A pinch zoom.
    expect(keyboardUp({ height: 400, scale: 2 }, 800)).toBe(false);
  });

  it('remembers the window’s height from before the keyboard, at each width', () => {
    expect(heightWithoutKeyboard(390, 800, false)).toBe(800);
    // The app's web view shrinks with the keyboard: still 800 without it.
    expect(heightWithoutKeyboard(390, 450, true)).toBe(800);
    expect(keyboardUp({ height: 450, scale: 1 }, heightWithoutKeyboard(390, 450, true))).toBe(true);
    // Turned sideways: another width, its own height.
    expect(heightWithoutKeyboard(800, 390, false)).toBe(390);
    // A window made shorter while no cell is edited (Stage Manager) is
    // shorter: a hardware keyboard then gets no bar.
    expect(heightWithoutKeyboard(390, 500, false)).toBe(500);
    expect(keyboardUp({ height: 500, scale: 1 }, heightWithoutKeyboard(390, 500, true))).toBe(
      false,
    );
  });

  it('counts any text field as possibly holding the keyboard', () => {
    const search = document.createElement('input');
    const box = document.createElement('input');
    box.type = 'checkbox';
    const editor = document.createElement('div');
    editor.setAttribute('contenteditable', 'true');
    const line = document.createElement('span');
    editor.append(line);
    expect(takesText(search)).toBe(true);
    expect(takesText(document.createElement('textarea'))).toBe(true);
    expect(takesText(document.createElement('select'))).toBe(true);
    expect(takesText(line)).toBe(true);
    expect(takesText(box)).toBe(false);
    expect(takesText(document.createElement('button'))).toBe(false);
    expect(takesText(null)).toBe(false);
  });

  it('has Run, Esc, Tab, the arrows and symbols', () => {
    const labels = BAR_KEYS.map(k => k.label);
    expect(labels.slice(0, 3)).toEqual(['Run', 'esc', 'tab']);
    expect(labels.slice(5, 9)).toEqual(['←', '↑', '↓', '→']);
    expect(labels).toContain('(');
    expect(new Set(labels).size).toBe(labels.length);
  });

  it('finds the editor being edited', () => {
    const { notebook, input } = editingNotebook();
    expect(editingTarget(notebook)).toBe(input);
    input.blur();
    expect(editingTarget(notebook)).toBeUndefined();
    expect(editingTarget(editingNotebook('command').notebook)).toBeUndefined();
  });

  it('runs the commands for Run and Esc', () => {
    const { notebook } = editingNotebook();
    const commands = { execute: vi.fn(async () => {}) } as unknown as CommandRegistry;
    pressBarKey(notebook, commands, byLabel('Run'));
    pressBarKey(notebook, commands, byLabel('esc'));
    expect(commands.execute).toHaveBeenNthCalledWith(1, 'run-and-advance');
    expect(commands.execute).toHaveBeenNthCalledWith(2, 'command-mode');
  });

  it('runs nothing when no cell is being edited', () => {
    const { notebook, input } = editingNotebook();
    input.blur();
    const commands = { execute: vi.fn(async () => {}) } as unknown as CommandRegistry;
    pressBarKey(notebook, commands, byLabel('Run'));
    expect(commands.execute).not.toHaveBeenCalled();
  });

  it('presses Tab through the notebook’s key bindings, as a hardware Tab goes', () => {
    const { notebook, input } = editingNotebook();
    input.className = 'cell-editor';
    const commands = new CommandRegistry();
    const complete = vi.fn();
    commands.addCommand('completer:invoke', { execute: complete });
    commands.addKeyBinding({
      keys: ['Tab'],
      selector: '.cell-editor',
      command: 'completer:invoke',
    });
    const onKey = (e: KeyboardEvent) => commands.processKeydownEvent(e);
    document.addEventListener('keydown', onKey, true);
    pressBarKey(notebook, commands, byLabel('tab'));
    document.removeEventListener('keydown', onKey, true);
    expect(complete).toHaveBeenCalledTimes(1);
  });

  it('presses Tab and the arrows in the editor', () => {
    const { notebook, input } = editingNotebook();
    const keys: string[] = [];
    const codes: number[] = [];
    // The document hears it, as it hears a hardware key (Tab completes).
    const onKey = (e: KeyboardEvent) => {
      keys.push(e.key);
      codes.push(e.keyCode);
    };
    document.addEventListener('keydown', onKey, true);
    for (const label of ['tab', '←', '↑', '↓', '→']) {
      pressBarKey(notebook, {} as CommandRegistry, byLabel(label));
    }
    document.removeEventListener('keydown', onKey, true);
    expect(keys).toEqual(['Tab', 'ArrowLeft', 'ArrowUp', 'ArrowDown', 'ArrowRight']);
    expect(codes).toEqual([9, 37, 38, 40, 39]);
    expect(document.activeElement).toBe(input);
  });

  it('types a symbol', () => {
    const { notebook, replaceSelection } = editingNotebook();
    pressBarKey(notebook, {} as CommandRegistry, byLabel('('));
    expect(replaceSelection).toHaveBeenCalledWith('(');
  });

  it('does nothing to the editor when no cell is being edited', () => {
    const { notebook, input, replaceSelection } = editingNotebook();
    input.blur();
    const onKey = vi.fn();
    document.addEventListener('keydown', onKey, true);
    pressBarKey(notebook, {} as CommandRegistry, byLabel('tab'));
    pressBarKey(notebook, {} as CommandRegistry, byLabel('('));
    document.removeEventListener('keydown', onKey, true);
    expect(onKey).not.toHaveBeenCalled();
    expect(replaceSelection).not.toHaveBeenCalled();
  });

  it('scrolls the caret out from under the bar', () => {
    const scroller = document.createElement('div');
    scroller.style.overflowY = 'auto';
    Object.defineProperty(scroller, 'scrollHeight', { value: 2000 });
    Object.defineProperty(scroller, 'clientHeight', { value: 800 });
    const { input } = editingNotebook();
    scroller.append(input.parentElement!);
    document.body.append(scroller);
    const caretAt = (bottom: number) =>
      vi.spyOn(document, 'getSelection').mockReturnValue({
        rangeCount: 1,
        getRangeAt: () => ({
          getBoundingClientRect: () => ({ top: bottom - 18, bottom, height: 18 }),
        }),
      } as unknown as Selection);

    caretAt(380);
    keepCaretAbove(402, input);
    expect(scroller.scrollTop).toBe(0);

    // Under the bar, whose top is at 402: up by the overlap and a margin.
    caretAt(410);
    keepCaretAbove(402, input);
    expect(scroller.scrollTop).toBe(16);
  });

  describe('scrolling the caret into view (ganymede#1241)', () => {
    /** An editor in a scroller from 100 down, its caret at `top`. */
    function at(top: number, sizes = { scrollHeight: 2000, clientHeight: 800 }) {
      const scroller = document.createElement('div');
      scroller.style.overflowY = 'auto';
      Object.defineProperty(scroller, 'scrollHeight', { value: sizes.scrollHeight });
      Object.defineProperty(scroller, 'clientHeight', { value: sizes.clientHeight });
      scroller.getBoundingClientRect = () => ({ top: 100 }) as DOMRect;
      const { input } = editingNotebook();
      scroller.append(input.parentElement!);
      document.body.append(scroller);
      scroller.scrollTop = 500;
      vi.spyOn(document, 'getSelection').mockReturnValue({
        rangeCount: 1,
        getRangeAt: () => ({
          getBoundingClientRect: () => ({ top, bottom: top + 18, height: 18 }),
        }),
      } as unknown as Selection);
      return { scroller, input };
    }

    it('leaves the margin it is asked for below the caret', () => {
      const { scroller, input } = at(362);
      keepCaretAbove(402, input, { margin: 72 });
      expect(scroller.scrollTop).toBe(500 + 50);
    });

    it('does not push the caret above the scroller’s top for the margin', () => {
      // 40 above the caret, 8 of which stay; the bar needs no more than 6.
      const { scroller, input } = at(140);
      keepCaretAbove(160, input, { margin: 72 });
      expect(scroller.scrollTop).toBe(500 + 32);
    });

    it('clears the bar even where there is no room', () => {
      const { scroller, input } = at(100);
      keepCaretAbove(110, input, { margin: 72 });
      expect(scroller.scrollTop).toBe(500 + 16);
    });

    it('brings a caret above the scroller’s top down only when asked', () => {
      const { scroller, input } = at(60);
      keepCaretAbove(402, input, { margin: 72 });
      expect(scroller.scrollTop).toBe(500);
      keepCaretAbove(402, input, { margin: 72, bringDown: true });
      expect(scroller.scrollTop).toBe(500 - 48);
    });

    it('keeps a caret under a browser’s toolbar from going further behind it', () => {
      // 52 of toolbar and 8 more of padding; the bar's top at 92.
      const { scroller, input } = at(60);
      scroller.style.paddingTop = '60px';
      scroller.getBoundingClientRect = () => ({ top: 0 }) as DOMRect;
      keepCaretAbove(92, input, { margin: 72 });
      expect(scroller.scrollTop).toBe(500);
      keepCaretAbove(92, input, { margin: 72, bringDown: true });
      // Down toward the visible top, but not under the bar.
      expect(scroller.scrollTop).toBe(500 - 6);
    });

    it('stops the margin, and brings the caret down, at the scroller’s padding', () => {
      const { scroller, input } = at(200);
      scroller.style.paddingTop = '60px';
      keepCaretAbove(220, input, { margin: 72 });
      // 200 - 160 - 8.
      expect(scroller.scrollTop).toBe(500 + 32);
      scroller.scrollTop = 500;
      const hidden = at(120);
      hidden.scroller.style.paddingTop = '60px';
      keepCaretAbove(402, hidden.input, { margin: 72, bringDown: true });
      expect(hidden.scroller.scrollTop).toBe(500 - 48);
    });

    it('takes the visual viewport’s top when it is lower', () => {
      vi.stubGlobal('visualViewport', { offsetTop: 180 });
      const { scroller, input } = at(150);
      keepCaretAbove(402, input, { bringDown: true });
      expect(scroller.scrollTop).toBe(500 - 38);
      vi.unstubAllGlobals();
    });

    /** A caret with no height, in an empty line of an editor. */
    function emptyLine(line: { top: number; height: number } | undefined, editorHeight = 120) {
      const { scroller, input } = at(0);
      const editor = input.parentElement!;
      editor.className = 'cm-editor';
      editor.getBoundingClientRect = () =>
        ({ top: 300, bottom: 300 + editorHeight, height: editorHeight }) as DOMRect;
      const row = document.createElement('div');
      row.className = 'cm-line';
      if (line) {
        row.getBoundingClientRect = () => ({ ...line, bottom: line.top + line.height }) as DOMRect;
      }
      input.append(row);
      vi.spyOn(document, 'getSelection').mockReturnValue({
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: row,
          getBoundingClientRect: () => ({ top: 0, bottom: 0, height: 0 }),
        }),
      } as unknown as Selection);
      return { scroller, input };
    }

    it('reveals an empty line by its line when the caret has no height', () => {
      const { scroller, input } = emptyLine({ top: 400, height: 18 });
      keepCaretAbove(402, input);
      expect(scroller.scrollTop).toBe(500 + 24);
    });

    it('takes the editor when the line has no height either', () => {
      const { scroller, input } = emptyLine(undefined);
      keepCaretAbove(402, input);
      expect(scroller.scrollTop).toBe(500 + 26);
    });

    it('does not scroll to the end of an editor too tall to fit', () => {
      // 302 fit between the scroller's top and the bar.
      const { scroller, input } = emptyLine(undefined, 303);
      keepCaretAbove(402, input);
      expect(scroller.scrollTop).toBe(500);
    });

    it('passes over an editor’s sideways scroller that is a few pixels over', () => {
      const { scroller, input } = at(400);
      const sideways = document.createElement('div');
      sideways.style.overflowY = 'auto';
      Object.defineProperty(sideways, 'scrollHeight', { value: 33 });
      Object.defineProperty(sideways, 'clientHeight', { value: 30 });
      const editor = document.createElement('div');
      editor.className = 'cm-editor';
      editor.append(sideways);
      input.parentElement!.append(editor);
      sideways.append(input);
      keepCaretAbove(402, input);
      expect(sideways.scrollTop).toBe(0);
      expect(scroller.scrollTop).toBe(500 + 24);
    });
  });

  it('types into every selection as input, and not into a read-only cell', () => {
    const dispatch = vi.fn();
    const view = {
      state: { readOnly: false, replaceSelection: (text: string) => ({ changes: text }) },
      dispatch,
    };
    const replaceSelection = vi.fn();
    typeText({ editor: view, replaceSelection }, '(');
    expect(dispatch).toHaveBeenCalledWith({
      changes: '(',
      scrollIntoView: true,
      userEvent: 'input.type',
    });
    expect(replaceSelection).not.toHaveBeenCalled();

    view.state.readOnly = true;
    typeText({ editor: view, replaceSelection }, ')');
    expect(dispatch).toHaveBeenCalledTimes(1);
    expect(replaceSelection).not.toHaveBeenCalled();
  });

  describe('modifier keys (#1378)', () => {
    const labels = (mac: boolean) => barKeys(mac).map(k => k.label);

    it('has ⌃ ⌥ ⌘ after tab on an Apple platform, ctrl and alt elsewhere', () => {
      expect(labels(true).slice(0, 6)).toEqual(['Run', 'esc', 'tab', '⌃', '⌥', '⌘']);
      expect(labels(false).slice(0, 5)).toEqual(['Run', 'esc', 'tab', 'ctrl', 'alt']);
      // Lumino ignores metaKey off a Mac, so no meta there.
      expect(barKeys(false).some(k => k.kind === 'modifier' && k.mod === 'meta')).toBe(false);
      expect(barKeys(true).flatMap(k => (k.kind === 'modifier' ? [k.mod] : []))).toEqual([
        'ctrl',
        'alt',
        'meta',
      ]);
      for (const mac of [true, false]) expect(new Set(labels(mac)).size).toBe(labels(mac).length);
    });

    it.each([
      ['a', { key: 'a', code: 'KeyA', shiftKey: false }, 65],
      ['A', { key: 'A', code: 'KeyA', shiftKey: true }, 65],
      ['z', { key: 'z', code: 'KeyZ', shiftKey: false }, 90],
      ['0', { key: '0', code: 'Digit0', shiftKey: false }, 48],
      ['9', { key: '9', code: 'Digit9', shiftKey: false }, 57],
      [' ', { key: ' ', code: 'Space', shiftKey: false }, 32],
      ['/', { key: '/', code: 'Slash', shiftKey: false }, 191],
      ['?', { key: '?', code: 'Slash', shiftKey: true }, 191],
      ['(', { key: '(', code: 'Digit9', shiftKey: true }, 57],
      [')', { key: ')', code: 'Digit0', shiftKey: true }, 48],
      ['!', { key: '!', code: 'Digit1', shiftKey: true }, 49],
      [';', { key: ';', code: 'Semicolon', shiftKey: false }, 186],
      [':', { key: ':', code: 'Semicolon', shiftKey: true }, 186],
      ['=', { key: '=', code: 'Equal', shiftKey: false }, 187],
      ['+', { key: '+', code: 'Equal', shiftKey: true }, 187],
      ['_', { key: '_', code: 'Minus', shiftKey: true }, 189],
      ['`', { key: '`', code: 'Backquote', shiftKey: false }, 192],
      ['~', { key: '~', code: 'Backquote', shiftKey: true }, 192],
      ['{', { key: '{', code: 'BracketLeft', shiftKey: true }, 219],
      ['|', { key: '|', code: 'Backslash', shiftKey: true }, 220],
      ['}', { key: '}', code: 'BracketRight', shiftKey: true }, 221],
      ['"', { key: '"', code: 'Quote', shiftKey: true }, 222],
      ['<', { key: '<', code: 'Comma', shiftKey: true }, 188],
      ['>', { key: '>', code: 'Period', shiftKey: true }, 190],
    ])('maps %s to its US key', (char, init, keyCode) => {
      const chord = chordFor(char, new Set<Mod>(['alt', 'meta']));
      expect(chord?.init).toMatchObject({ ...init, altKey: true, metaKey: true, ctrlKey: false });
      expect(chord?.keyCode).toBe(keyCode);
    });

    it('has no chord for a character without a key of its own', () => {
      expect(chordFor('é')).toBeUndefined();
      expect(chordFor('€')).toBeUndefined();
      expect(chordFor('ab')).toBeUndefined();
      expect(chordFor('')).toBeUndefined();
    });

    it('sends a bar key with the latched modifiers and types nothing', () => {
      const { notebook, replaceSelection } = editingNotebook();
      const seen: KeyboardEvent[] = [];
      const onKey = (e: KeyboardEvent) => seen.push(e);
      document.addEventListener('keydown', onKey, true);
      const mods = new Set<Mod>(['ctrl', 'meta']);
      pressBarKey(notebook, {} as CommandRegistry, byLabel('tab'), mods);
      pressBarKey(notebook, {} as CommandRegistry, byLabel('/'), mods);
      document.removeEventListener('keydown', onKey, true);
      expect(seen.map(e => [e.key, e.keyCode, e.which, e.ctrlKey, e.altKey, e.metaKey])).toEqual([
        ['Tab', 9, 9, true, false, true],
        ['/', 191, 191, true, false, true],
      ]);
      expect(replaceSelection).not.toHaveBeenCalled();
    });

    it('sends a character or a named key, and false for neither', () => {
      const { notebook } = editingNotebook();
      const seen: KeyboardEvent[] = [];
      const onKey = (e: KeyboardEvent) => seen.push(e);
      document.addEventListener('keydown', onKey, true);
      const mods = new Set<Mod>(['meta']);
      expect(sendChord(notebook, 'Enter', mods)).toBe(true);
      expect(sendChord(notebook, 'a', mods)).toBe(true);
      expect(sendChord(notebook, 'é', mods)).toBe(false);
      expect(sendChord(notebook, 'F5', mods)).toBe(false);
      document.removeEventListener('keydown', onKey, true);
      expect(seen.map(e => [e.key, e.keyCode, e.metaKey])).toEqual([
        ['Enter', 13, true],
        ['a', 65, true],
      ]);
    });

    it('types a symbol as before without modifiers, and still sends keys plain', () => {
      const { notebook, replaceSelection } = editingNotebook();
      const seen: KeyboardEvent[] = [];
      const onKey = (e: KeyboardEvent) => seen.push(e);
      document.addEventListener('keydown', onKey, true);
      pressBarKey(notebook, {} as CommandRegistry, byLabel('('), new Set());
      pressBarKey(notebook, {} as CommandRegistry, byLabel('tab'), new Set());
      document.removeEventListener('keydown', onKey, true);
      expect(replaceSelection).toHaveBeenCalledWith('(');
      expect(seen).toHaveLength(1);
      expect(seen[0]).toMatchObject({ key: 'Tab', ctrlKey: false, altKey: false, metaKey: false });
    });

    it('runs a command as before with modifiers latched', () => {
      const { notebook } = editingNotebook();
      const commands = { execute: vi.fn(async () => {}) } as unknown as CommandRegistry;
      pressBarKey(notebook, commands, byLabel('Run'), new Set<Mod>(['meta']));
      expect(commands.execute).toHaveBeenCalledWith('run-and-advance');
    });

    it('reaches a Lumino binding, as a hardware chord does', () => {
      const { notebook, input } = editingNotebook();
      input.className = 'cell-editor';
      const commands = new CommandRegistry();
      const run = vi.fn();
      commands.addCommand('shortcuts:show', { execute: run });
      // jsdom is not a Mac, so Accel is Ctrl.
      commands.addKeyBinding({
        keys: ['Ctrl Alt /'],
        selector: '.cell-editor',
        command: 'shortcuts:show',
      });
      const onKey = (e: KeyboardEvent) => commands.processKeydownEvent(e);
      document.addEventListener('keydown', onKey, true);
      pressBarKey(notebook, commands, byLabel('/'), new Set<Mod>(['ctrl', 'alt']));
      document.removeEventListener('keydown', onKey, true);
      expect(run).toHaveBeenCalledTimes(1);
    });

    describe('named keys', () => {
      it.each([
        ['Enter', 13],
        ['Backspace', 8],
        ['Delete', 46],
        ['Tab', 9],
        ['Escape', 27],
        ['ArrowLeft', 37],
        ['ArrowUp', 38],
        ['ArrowRight', 39],
        ['ArrowDown', 40],
      ])('%s is key code %i, with the modifiers', (key, keyCode) => {
        const chord = namedChord(key, new Set<Mod>(['meta', 'alt']));
        expect(chord?.keyCode).toBe(keyCode);
        expect(chord?.init).toMatchObject({
          key,
          code: key,
          metaKey: true,
          altKey: true,
          ctrlKey: false,
        });
        // chordFor, and so sendChord, take the same names.
        expect(chordFor(key, ['meta'])?.keyCode).toBe(keyCode);
      });

      it('has no chord for a key the bar cannot send', () => {
        expect(namedChord('F5')).toBeUndefined();
        expect(namedChord('toString')).toBeUndefined();
        expect(chordFor('Home')).toBeUndefined();
      });
    });

    describe('typed on the on-screen keyboard', () => {
      const mods = new Set<Mod>(['meta']);
      const keydown = (init: object = {}) => ({
        type: 'keydown',
        isTrusted: true,
        key: 'a',
        ...init,
      });
      const beforeinput = (init: object = {}) => ({
        type: 'beforeinput',
        isTrusted: true,
        inputType: 'insertText',
        data: '/',
        ...init,
      });
      const ignore = { action: 'ignore' };
      const release = { action: 'release' };

      it('sends a typed character as a chord', () => {
        expect(interceptTyped(keydown(), mods)).toEqual({ action: 'chord', key: 'a' });
        expect(interceptTyped(keydown({ key: '?' }), mods)).toEqual({ action: 'chord', key: '?' });
      });

      it.each(['Enter', 'Backspace', 'Delete', 'Tab', 'Escape', 'ArrowLeft', 'ArrowDown'])(
        'sends the named key %s as a chord',
        key => {
          expect(interceptTyped(keydown({ key }), mods)).toEqual({ action: 'chord', key });
        },
      );

      it('ignores a modifier key alone', () => {
        for (const key of ['Shift', 'Meta', 'Control', 'Alt', 'CapsLock']) {
          expect(interceptTyped(keydown({ key }), mods)).toEqual(ignore);
        }
      });

      it('leaves a composing keyboard’s keydown to the beforeinput after it', () => {
        expect(interceptTyped(keydown({ key: 'Unidentified' }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ key: 'Process' }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ key: 'a', keyCode: 229 }), mods)).toEqual(ignore);
      });

      it('releases on any other multi-character key', () => {
        expect(interceptTyped(keydown({ key: 'F5' }), mods)).toEqual(release);
        expect(interceptTyped(keydown({ key: 'Home' }), mods)).toEqual(release);
        expect(interceptTyped(keydown({ key: 'Dead' }), mods)).toEqual(release);
      });

      it('reads the character from beforeinput when the keydown carries none', () => {
        expect(interceptTyped(beforeinput(), mods)).toEqual({ action: 'chord', key: '/' });
        expect(interceptTyped(beforeinput({ data: null }), mods)).toEqual(ignore);
      });

      it('turns the beforeinput for Return and delete into the named key', () => {
        const key = (inputType: string) => interceptTyped(beforeinput({ inputType }), mods);
        expect(key('insertParagraph')).toEqual({ action: 'chord', key: 'Enter' });
        expect(key('insertLineBreak')).toEqual({ action: 'chord', key: 'Enter' });
        expect(key('deleteContentBackward')).toEqual({ action: 'chord', key: 'Backspace' });
        expect(key('deleteContentForward')).toEqual({ action: 'chord', key: 'Delete' });
      });

      it('releases on text the keyboard replaced, composed or pasted', () => {
        for (const inputType of [
          'insertReplacementText',
          'insertCompositionText',
          'insertFromPaste',
          'deleteWordBackward',
        ]) {
          expect(interceptTyped(beforeinput({ inputType }), mods)).toEqual(release);
        }
      });

      it('lets a character with no key through and releases', () => {
        expect(interceptTyped(keydown({ key: 'é' }), mods)).toEqual(release);
        expect(interceptTyped(beforeinput({ data: 'é' }), mods)).toEqual(release);
        expect(interceptTyped(beforeinput({ data: 'ab' }), mods)).toEqual(release);
      });

      it('ignores our own chords, hardware chords, other events and no latch', () => {
        expect(interceptTyped(keydown({ isTrusted: false }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ metaKey: true }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ ctrlKey: true }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ altKey: true }), mods)).toEqual(ignore);
        expect(interceptTyped(keydown({ key: 'Enter', metaKey: true }), mods)).toEqual(ignore);
        expect(interceptTyped({ type: 'keyup', isTrusted: true, key: 'a' }, mods)).toEqual(ignore);
        expect(interceptTyped(keydown(), new Set())).toEqual(ignore);
        expect(interceptTyped(beforeinput({ isTrusted: false }), mods)).toEqual(ignore);
        expect(
          interceptTyped(beforeinput({ inputType: 'insertParagraph', isTrusted: false }), mods),
        ).toEqual(ignore);
      });

      it('takes a stand-in for the trust check', () => {
        const event = { type: 'keydown', isTrusted: false, key: 'a' };
        expect(interceptTyped(event, mods, () => true)).toEqual({ action: 'chord', key: 'a' });
      });
    });
  });
});
