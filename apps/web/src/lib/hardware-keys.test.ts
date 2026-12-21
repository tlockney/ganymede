import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CommandRegistry } from '@lumino/commands';
import { HARDWARE_KEY_WAIT, type HardwareKey, startHardwareKeys } from './hardware-keys';

const press = (
  key: string,
  code: string,
  keyCode: number,
  mods: Partial<HardwareKey> = {},
): HardwareKey => ({
  key,
  code,
  keyCode,
  shiftKey: false,
  altKey: false,
  ctrlKey: false,
  metaKey: false,
  ...mods,
});

/** A notebook in command mode with an active cell that can take the focus. */
function notebook() {
  const nb = document.createElement('div');
  nb.className = 'jp-Notebook jp-mod-commandMode';
  const cell = document.createElement('div');
  cell.className = 'jp-Cell jp-mod-active';
  cell.tabIndex = -1;
  nb.append(cell);
  document.body.append(nb);
  return { nb, cell };
}

describe('hardware keys from the app (#1347)', () => {
  let stop: () => void;
  let got: KeyboardEvent[];
  const onKey = (e: KeyboardEvent) => got.push(e);

  beforeEach(() => {
    vi.useFakeTimers();
    got = [];
    stop = startHardwareKeys(window);
    document.addEventListener('keydown', onKey, true);
  });

  afterEach(() => {
    stop();
    document.removeEventListener('keydown', onKey, true);
    document.body.replaceChildren();
    vi.useRealTimers();
  });

  it('dispatches the press on the focused cell, with its key code', () => {
    const { cell } = notebook();
    cell.focus();
    window.__ganymedeHardwareKey?.(press('?', 'Slash', 191, { shiftKey: true }));
    expect(got).toHaveLength(0);
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got).toHaveLength(1);
    const [e] = got;
    expect(e!.target).toBe(cell);
    expect(e!.key).toBe('?');
    expect(e!.code).toBe('Slash');
    expect(e!.keyCode).toBe(191);
    expect(e!.shiftKey).toBe(true);
    expect(e!.bubbles).toBe(true);
  });

  it("focuses the notebook's active cell when nothing has the focus", () => {
    const { cell } = notebook();
    expect(document.activeElement).toBe(document.body);
    window.__ganymedeHardwareKey?.(press('a', 'KeyA', 65));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(document.activeElement).toBe(cell);
    expect(got.map(e => e.target)).toEqual([cell]);
  });

  it('goes to the body with no notebook in command mode', () => {
    window.__ganymedeHardwareKey?.(press('a', 'KeyA', 65));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got.map(e => e.target)).toEqual([document.body]);
  });

  it('leaves a press in a field or an editor to WebKit', () => {
    const input = document.createElement('input');
    document.body.append(input);
    input.focus();
    window.__ganymedeHardwareKey?.(press('a', 'KeyA', 65));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    input.blur();

    const editor = document.createElement('div');
    editor.setAttribute('contenteditable', 'true');
    editor.tabIndex = 0;
    document.body.append(editor);
    editor.focus();
    window.__ganymedeHardwareKey?.(press('Enter', 'Enter', 13));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got).toHaveLength(0);
  });

  it('gives Esc (⌘. on an iPad keyboard) to a field too', () => {
    const input = document.createElement('input');
    document.body.append(input);
    input.focus();
    window.__ganymedeHardwareKey?.(press('Escape', 'Escape', 27));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got.map(e => [e.target, e.key])).toEqual([[input, 'Escape']]);
  });

  it("stops WebKit's own keydown of a press it already dispatched, once", () => {
    const { cell } = notebook();
    window.__ganymedeHardwareKey?.(press('b', 'KeyB', 66));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got).toHaveLength(1);
    // WebKit's, 2 s later, as on CI.
    vi.advanceTimersByTime(2000);
    const late = new KeyboardEvent('keydown', {
      key: 'b',
      code: 'KeyB',
      bubbles: true,
      cancelable: true,
    });
    cell.dispatchEvent(late);
    expect(got).toHaveLength(1);
    expect(late.defaultPrevented).toBe(true);
    // The next press from WebKit is the page's.
    cell.dispatchEvent(new KeyboardEvent('keydown', { key: 'b', code: 'KeyB', bubbles: true }));
    expect(got).toHaveLength(2);
  });

  /** The app's Enter on the cell, which (as the notebook does) opens an editor. */
  const enterOpensEditor = () => {
    const { cell } = notebook();
    window.__ganymedeHardwareKey?.(press('Enter', 'Enter', 13));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    const editor = document.createElement('div');
    editor.setAttribute('contenteditable', 'true');
    cell.append(editor);
    return { cell, editor };
  };
  const enter = () =>
    new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });

  it("stops WebKit's late keydown of a press that moved the focus into a field", () => {
    const { cell, editor } = enterOpensEditor();
    // WebKit's duplicate of the app's Enter, 2 s later, lands in the editor
    // the press opened: it would type a newline there.
    vi.advanceTimersByTime(2000);
    const late = enter();
    editor.dispatchEvent(late);
    expect(late.defaultPrevented).toBe(true);
    expect(got.map(e => e.target)).toEqual([cell]);
    // The next Enter is typing.
    editor.dispatchEvent(enter());
    expect(got.map(e => e.target)).toEqual([cell, editor]);
  });

  it("stops WebKit's late `?` in the overlay's filter the press focused, past a Shift", () => {
    const { cell } = notebook();
    window.__ganymedeHardwareKey?.(press('?', 'Slash', 191, { shiftKey: true }));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    const filter = document.createElement('input');
    filter.type = 'search';
    document.body.append(filter);
    filter.focus();
    vi.advanceTimersByTime(500);
    filter.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Shift', code: 'ShiftLeft', bubbles: true }),
    );
    const late = new KeyboardEvent('keydown', {
      key: '?',
      code: 'Slash',
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    });
    filter.dispatchEvent(late);
    expect(late.defaultPrevented).toBe(true);
    expect(got.map(e => [e.target, e.key])).toEqual([
      [cell, '?'],
      [filter, 'Shift'],
    ]);
  });

  it("lets WebKit's keydown in a field through once something was typed there", () => {
    const { cell, editor } = enterOpensEditor();
    editor.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', code: 'KeyA', bubbles: true }));
    editor.dispatchEvent(enter());
    expect(got.map(e => [e.target, e.code])).toEqual([
      [cell, 'Enter'],
      [editor, 'KeyA'],
      [editor, 'Enter'],
    ]);
  });

  it("lets WebKit's keydown in a field through after the press's shorter pairing time", () => {
    const { cell, editor } = enterOpensEditor();
    vi.advanceTimersByTime(2600);
    editor.dispatchEvent(enter());
    expect(got.map(e => e.target)).toEqual([cell, editor]);
  });

  it("lets WebKit's keydown in a field through after a press dispatched into the field", () => {
    const input = document.createElement('input');
    document.body.append(input);
    input.focus();
    window.__ganymedeHardwareKey?.(press('Escape', 'Escape', 27));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    input.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', bubbles: true }),
    );
    expect(got.map(e => e.target)).toEqual([input, input]);
  });

  it('runs every press when WebKit passes a later press but not the earlier one', () => {
    const { cell } = notebook();
    // The first press WebKit doesn't pass: the app's runs.
    window.__ganymedeHardwareKey?.(press('x', 'KeyX', 88));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    // A second press, 1 s later, WebKit passes first: it pairs with the
    // first press, and the second's app press runs instead.
    vi.advanceTimersByTime(1000);
    cell.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'x', code: 'KeyX', bubbles: true, cancelable: true }),
    );
    window.__ganymedeHardwareKey?.(press('x', 'KeyX', 88));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got.map(e => e.code)).toEqual(['KeyX', 'KeyX']);
  });

  it("lets WebKit's keydown through once its pairing time is over", () => {
    const { cell } = notebook();
    window.__ganymedeHardwareKey?.(press('b', 'KeyB', 66));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT + 5500);
    cell.dispatchEvent(new KeyboardEvent('keydown', { key: 'b', code: 'KeyB', bubbles: true }));
    expect(got).toHaveLength(2);
  });

  it('drops a press the page got from WebKit too, before or after the call', () => {
    const { cell } = notebook();
    cell.focus();
    // WebKit's own keydown first (Esc in an editor that then left it).
    cell.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', bubbles: true }),
    );
    window.__ganymedeHardwareKey?.(press('Escape', 'Escape', 27));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got).toHaveLength(1);

    // WebKit's after the call, while the press waits.
    window.__ganymedeHardwareKey?.(press('j', 'KeyJ', 74));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT / 2);
    cell.dispatchEvent(new KeyboardEvent('keydown', { key: 'j', code: 'KeyJ', bubbles: true }));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    expect(got.map(e => e.code)).toEqual(['Escape', 'KeyJ']);
  });

  it("delivers every press of a key WebKit never passes, and its own presses don't count as WebKit's", () => {
    const { cell } = notebook();
    cell.focus();
    for (let i = 0; i < 3; i++) {
      window.__ganymedeHardwareKey?.(press('j', 'KeyJ', 74));
      vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
    }
    expect(got.map(e => e.code)).toEqual(['KeyJ', 'KeyJ', 'KeyJ']);
  });

  it("runs the notebook's command-mode bindings, which match by key code", () => {
    const { cell } = notebook();
    const commands = new CommandRegistry();
    const ran: string[] = [];
    commands.addCommand('insert-above', { execute: () => void ran.push('insert-above') });
    commands.addCommand('show-shortcuts', { execute: () => void ran.push('show-shortcuts') });
    commands.addKeyBinding({
      command: 'insert-above',
      keys: ['A'],
      selector: '.jp-mod-commandMode :focus',
    });
    commands.addKeyBinding({
      command: 'show-shortcuts',
      keys: ['Shift /'],
      selector: '.jp-mod-commandMode :focus',
    });
    const processKey = (e: KeyboardEvent) => commands.processKeydownEvent(e);
    document.addEventListener('keydown', processKey, true);
    try {
      // Nothing focused, as right after a notebook opens.
      expect(document.activeElement).not.toBe(cell);
      window.__ganymedeHardwareKey?.(press('a', 'KeyA', 65));
      vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
      window.__ganymedeHardwareKey?.(press('?', 'Slash', 191, { shiftKey: true }));
      vi.advanceTimersByTime(HARDWARE_KEY_WAIT);
      expect(ran).toEqual(['insert-above', 'show-shortcuts']);
    } finally {
      document.removeEventListener('keydown', processKey, true);
    }
  });

  it('is removed by its stop function', () => {
    stop();
    expect(window.__ganymedeHardwareKey).toBeUndefined();
  });
  it('a duplicate already paired outside a field does not also stop the next same key typed in the field', () => {
    const { cell } = notebook();
    window.__ganymedeHardwareKey?.(press('Enter', 'Enter', 13));
    vi.advanceTimersByTime(HARDWARE_KEY_WAIT + 300);
    const dup = enter();
    cell.dispatchEvent(dup); // WebKit's duplicate, before the focus moved
    expect(dup.defaultPrevented).toBe(true);
    const editor = document.createElement('div');
    editor.setAttribute('contenteditable', 'true');
    cell.append(editor);
    vi.advanceTimersByTime(500);
    const typed = enter();
    editor.dispatchEvent(typed); // the person's own Enter
    expect(typed.defaultPrevented).toBe(false);
  });
});
