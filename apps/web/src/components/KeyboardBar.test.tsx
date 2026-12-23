import { act, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CommandRegistry } from '@lumino/commands';
import type { Notebook } from '@jupyterlab/notebook';
import { Signal } from '@lumino/signaling';
import { resetHeights } from '../lib/keyboard-bar';
import { resetAppKeyboardForTests, setAppKeyboardUp } from '../lib/on-screen-keyboard';
import { IS_APPLE } from '../lib/apple-keys';
import { TOUCH_QUERY } from '../lib/useNarrow';
import { KeyboardBar } from './KeyboardBar';

// jsdom can't make a trusted event, so the events a test marks stand in for
// them. The window listeners and `interceptTyped` are the real ones.
const trusted = vi.hoisted(() => new WeakSet<object>());
vi.mock('../lib/keyboard-bar', async importOriginal => {
  const actual = await importOriginal<typeof import('../lib/keyboard-bar')>();
  return {
    ...actual,
    interceptTyped: (event: Parameters<typeof actual.interceptTyped>[0], mods: never) =>
      actual.interceptTyped(event, mods, e => trusted.has(e)),
  };
});

class FakeViewport extends EventTarget {
  height = 800;
  offsetTop = 0;
  scale = 1;
}

let viewport: FakeViewport;
let coarse = true;

beforeEach(() => {
  viewport = new FakeViewport();
  coarse = true;
  vi.stubGlobal('visualViewport', viewport);
  vi.stubGlobal('innerHeight', 800);
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: query === TOUCH_QUERY && coarse,
  }));
  vi.stubGlobal('requestAnimationFrame', (f: FrameRequestCallback) => setTimeout(f, 0));
  vi.stubGlobal('cancelAnimationFrame', (id: number) => clearTimeout(id));
});

afterEach(() => {
  resetHeights();
  resetAppKeyboardForTests();
  vi.unstubAllGlobals();
  document.body.replaceChildren();
});

function setup(onEditingChange?: (editing: boolean) => void) {
  const host = document.createElement('div');
  const input = document.createElement('textarea');
  host.append(input);
  document.body.append(host);
  const notebook = {
    mode: 'edit',
    activeCell: { editor: { host, replaceSelection: vi.fn() } },
    stateChanged: new Signal({}),
    activeCellChanged: new Signal({}),
  } as unknown as Notebook;
  const commands = { execute: vi.fn(async () => {}) } as unknown as CommandRegistry;
  const view = render(
    <KeyboardBar notebook={notebook} commands={commands} onEditingChange={onEditingChange} />,
  );
  return { notebook, commands, input, host, view };
}

/** Emits a signal the fake notebook owns. */
const emit = (signal: unknown, args: unknown) =>
  act(() => (signal as Signal<unknown, unknown>).emit(args));

const settle = () => act(() => new Promise(r => setTimeout(r, 5)));

async function keyboardComesUp(input: HTMLElement) {
  input.focus();
  viewport.height = 450;
  viewport.dispatchEvent(new Event('resize'));
  await settle();
}

describe('KeyboardBar', () => {
  it('shows above the on-screen keyboard while a cell is edited', async () => {
    const { input } = setup();
    expect(screen.queryByRole('toolbar')).toBeNull();
    await keyboardComesUp(input);
    expect(screen.getByRole('toolbar', { name: 'Keys' })).toHaveStyle({ top: '450px' });

    // Editing stops: the keyboard goes, and so does the bar.
    input.blur();
    await settle();
    expect(screen.queryByRole('toolbar')).toBeNull();
  });

  it('shows when the keyboard shrinks the app’s web view too', async () => {
    const { input } = setup();
    await settle();
    // The web view, and so the window, gets as short as the visible area.
    vi.stubGlobal('innerHeight', 450);
    await keyboardComesUp(input);
    expect(screen.getByRole('toolbar', { name: 'Keys' })).toHaveStyle({ top: '450px' });
  });

  it('shows when a cell is tapped straight from another text field', async () => {
    const { input } = setup();
    await settle();
    // The sidebar's search brings the keyboard up, which shrinks the web view.
    const search = document.createElement('input');
    document.body.append(search);
    vi.stubGlobal('innerHeight', 450);
    await keyboardComesUp(search);
    expect(screen.queryByRole('toolbar')).toBeNull();
    // The keyboard stays up as the focus moves into the cell.
    input.focus();
    await settle();
    expect(screen.getByRole('toolbar', { name: 'Keys' })).toHaveStyle({ top: '450px' });
    search.remove();
  });

  it('keeps the focus in the editor and runs the cell', async () => {
    const { input, commands } = setup();
    await keyboardComesUp(input);
    await userEvent.click(screen.getByRole('button', { name: 'Run the cell' }));
    expect(commands.execute).toHaveBeenCalledWith('run-and-advance');
    expect(document.activeElement).toBe(input);
  });

  it('stays away with a mouse or trackpad', async () => {
    coarse = false;
    const { input } = setup();
    await keyboardComesUp(input);
    expect(screen.queryByRole('toolbar')).toBeNull();
  });

  describe('when the notebook’s scroller is resized (ganymede#1241)', () => {
    let observers: FakeResizeObserver[];
    class FakeResizeObserver {
      observed: Element[] = [];
      disconnected = false;
      constructor(readonly callback: () => void) {
        observers.push(this);
      }
      observe(element: Element) {
        this.observed.push(element);
      }
      disconnect() {
        this.disconnected = true;
      }
    }
    const resize = () => observers.filter(o => !o.disconnected).forEach(o => o.callback());

    beforeEach(() => {
      observers = [];
      vi.stubGlobal('ResizeObserver', FakeResizeObserver);
    });
    afterEach(() => vi.restoreAllMocks());

    /** The bar showing, over a scroller that by default still has its old height. */
    async function clamped(caretTop = 600, height = 660) {
      const made = setup();
      const size = { height, scrollTop: 300 };
      const outer = document.createElement('div');
      outer.style.overflowY = 'auto';
      Object.defineProperties(outer, {
        scrollHeight: { get: () => 960 },
        clientHeight: { get: () => size.height },
        clientWidth: { get: () => 400 },
        // Clamped as a browser does.
        scrollTop: {
          get: () => size.scrollTop,
          set: (top: number) => {
            size.scrollTop = Math.max(0, Math.min(top, 960 - size.height));
          },
        },
      });
      outer.getBoundingClientRect = () => ({ top: 100 }) as DOMRect;
      outer.append(made.host);
      document.body.append(outer);
      Object.assign(made.notebook, { outerNode: outer });
      // The caret moves with the scrolling.
      vi.spyOn(document, 'getSelection').mockReturnValue({
        rangeCount: 1,
        getRangeAt: () => ({
          getBoundingClientRect: () => {
            const top = caretTop - (size.scrollTop - 300);
            return { top, bottom: top + 18, height: 18 };
          },
        }),
      } as unknown as Selection);
      await keyboardComesUp(made.input);
      return { ...made, outer, size };
    }

    it('reveals the caret again once the scroller can scroll to it', async () => {
      const { outer, size } = await clamped();
      expect(observers.at(-1)!.observed).toEqual([outer]);
      expect(size.scrollTop).toBe(300);
      size.height = 308;
      resize();
      // 72 below the caret, above the bar's top at 402.
      expect(size.scrollTop).toBe(300 + (618 + 72 - 402));
    });

    it('reveals the caret with the margin as the row appears, with nothing resized', async () => {
      const { size } = await clamped(600, 308);
      expect(size.scrollTop).toBe(300 + (618 + 72 - 402));
    });

    it('leaves the margin once the scroller is resized', async () => {
      const { size } = await clamped(380);
      // Clamped at 660 high: 300 is as far as it goes.
      expect(size.scrollTop).toBe(300);
      size.height = 308;
      resize();
      expect(size.scrollTop).toBe(300 + (398 + 72 - 402));
    });

    it('reveals again when the scroller is back at its first size', async () => {
      const { size } = await clamped();
      size.height = 308;
      resize();
      size.scrollTop = 300;
      size.height = 660;
      size.scrollTop = 200;
      resize();
      // The caret is at 700: 718 + 72 - 402 from 200, clamped to 300.
      expect(size.scrollTop).toBe(300);
    });

    it('brings down a caret that the resize left above the top', async () => {
      const { size } = await clamped(40);
      expect(size.scrollTop).toBe(300);
      size.height = 308;
      resize();
      expect(size.scrollTop).toBe(300 - 68);
    });

    it('leaves the person’s scrolling alone when nothing resized', async () => {
      const { size } = await clamped(40);
      resize();
      expect(size.scrollTop).toBe(300);
    });

    it('keeps the small margin while the caret moves', async () => {
      const { size } = await clamped(380);
      size.height = 308;
      document.dispatchEvent(new Event('selectionchange'));
      // Only clear of the bar: 398 + 8 - 402.
      expect(size.scrollTop).toBe(304);
    });

    it('stops watching when the row goes', async () => {
      const { input } = await clamped();
      input.blur();
      await settle();
      expect(observers.length).toBeGreaterThan(0);
      expect(observers.every(o => o.disconnected)).toBe(true);
    });
  });

  describe('modifier keys (#1378)', () => {
    // jsdom is not an Apple platform, so the bar has ctrl and alt.
    const ctrl = () => screen.getByRole('button', { name: 'Control' });
    const alt = () => screen.getByRole('button', { name: 'Alt' });

    /** The keydowns the editor gets, as [key, keyCode, ctrl, alt, meta]. */
    function listen(input: HTMLElement) {
      const seen: (string | number | boolean)[][] = [];
      const onKey = (e: KeyboardEvent) =>
        seen.push([e.key, e.keyCode, e.ctrlKey, e.altKey, e.metaKey]);
      input.addEventListener('keydown', onKey);
      return seen;
    }

    it('is not an Apple platform here', () => {
      expect(IS_APPLE).toBe(false);
    });

    it('latches on a tap and releases on another', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      expect(screen.getByRole('button', { name: 'Run the cell' })).not.toHaveAttribute(
        'aria-pressed',
      );
      await userEvent.click(ctrl());
      expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
      await userEvent.click(alt());
      expect(alt()).toHaveAttribute('aria-pressed', 'true');
      expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
      await userEvent.click(ctrl());
      expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      expect(alt()).toHaveAttribute('aria-pressed', 'true');
    });

    it('sends the next bar key as one chord and releases', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      const seen = listen(input);
      await userEvent.click(ctrl());
      await userEvent.click(alt());
      await userEvent.click(screen.getByRole('button', { name: '/' }));
      expect(seen).toEqual([['/', 191, true, true, false]]);
      expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      expect(alt()).toHaveAttribute('aria-pressed', 'false');
      // The next key is plain.
      await userEvent.click(screen.getByRole('button', { name: 'Tab' }));
      expect(seen[1]).toEqual(['Tab', 9, false, false, false]);
    });

    it('releases when Run is tapped, which runs as usual', async () => {
      const { input, commands } = setup();
      await keyboardComesUp(input);
      await userEvent.click(ctrl());
      await userEvent.click(screen.getByRole('button', { name: 'Run the cell' }));
      expect(commands.execute).toHaveBeenCalledWith('run-and-advance');
      expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
    });

    it('releases when the bar hides', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      await userEvent.click(ctrl());
      input.blur();
      await settle();
      expect(screen.queryByRole('toolbar')).toBeNull();
      await keyboardComesUp(input);
      expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
    });

    it('leaves its own untrusted keydowns alone while latched', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      const seen = listen(input);
      await userEvent.click(ctrl());
      // Not marked trusted, so ignored as one of our own: the event reaches
      // the editor as it is, the latch stays, and nothing else is sent.
      const own = new KeyboardEvent('keydown', { key: 'a', bubbles: true, cancelable: true });
      input.dispatchEvent(own);
      expect(seen).toEqual([['a', 0, false, false, false]]);
      expect(own.defaultPrevented).toBe(false);
      expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
    });

    describe('typed on the on-screen keyboard', () => {
      async function latchedCtrl() {
        // ctrl, as the bar has no ⌘ here; the wiring is the same for each.
        const ready = setup();
        await keyboardComesUp(ready.input);
        await userEvent.click(ctrl());
        return ready;
      }

      const typedKey = (target: HTMLElement, key: string) => {
        const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
        trusted.add(event);
        act(() => {
          target.dispatchEvent(event);
        });
        return event;
      };
      const typedInput = (target: HTMLElement, inputType: string, data: string | null) => {
        const event = new InputEvent('beforeinput', {
          inputType,
          data,
          bubbles: true,
          cancelable: true,
        });
        trusted.add(event);
        act(() => {
          target.dispatchEvent(event);
        });
        return event;
      };

      it('sends a typed key as a chord, replaces the original and releases', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        const original = typedKey(input, 'a');
        expect(seen).toEqual([['a', 65, true, false, false]]);
        expect(original.defaultPrevented).toBe(true);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
        // Released: the next one is left alone.
        const next = typedKey(input, 'b');
        expect(next.defaultPrevented).toBe(false);
        expect(seen).toHaveLength(2);
        expect(seen[1]).toEqual(['b', 0, false, false, false]);
      });

      it('sends a typed beforeinput as a chord and releases', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        const original = typedInput(input, 'insertText', '/');
        expect(seen).toEqual([['/', 191, true, false, false]]);
        expect(original.defaultPrevented).toBe(true);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });

      it('sends Return as a chord with key code 13 and releases', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        const original = typedKey(input, 'Enter');
        expect(seen).toEqual([['Enter', 13, true, false, false]]);
        expect(original.defaultPrevented).toBe(true);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });

      it('sends the beforeinput for Return and delete as their keys', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        typedInput(input, 'insertParagraph', null);
        expect(seen).toEqual([['Enter', 13, true, false, false]]);
        await userEvent.click(ctrl());
        typedInput(input, 'deleteContentBackward', null);
        expect(seen[1]).toEqual(['Backspace', 8, true, false, false]);
      });

      it('lets text the keyboard composed type, and releases', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        const original = typedInput(input, 'insertReplacementText', 'the');
        expect(original.defaultPrevented).toBe(false);
        expect(seen).toEqual([]);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });

      it('ignores a modifier key alone and keeps the latch', async () => {
        const { input } = await latchedCtrl();
        const seen = listen(input);
        const shift = typedKey(input, 'Shift');
        expect(shift.defaultPrevented).toBe(false);
        expect(seen).toEqual([['Shift', 0, false, false, false]]);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
      });

      it('types a character the editor is not edited for, and releases', async () => {
        const { input, notebook } = await latchedCtrl();
        // No cell is edited by the time the key arrives: sendChord says no,
        // so the key is not swallowed.
        (notebook as unknown as { mode: string }).mode = 'command';
        const original = typedKey(input, 'a');
        expect(original.defaultPrevented).toBe(false);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });
    });

    describe('release', () => {
      it('when the active cell changes', async () => {
        const { input, notebook } = setup();
        await keyboardComesUp(input);
        await userEvent.click(ctrl());
        expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
        emit(notebook.activeCellChanged, null);
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });

      it('when the notebook leaves edit mode, but not on other changes', async () => {
        const { input, notebook } = setup();
        await keyboardComesUp(input);
        await userEvent.click(ctrl());
        emit(notebook.stateChanged, { name: 'dirty' });
        expect(ctrl()).toHaveAttribute('aria-pressed', 'true');
        (notebook as unknown as { mode: string }).mode = 'command';
        emit(notebook.stateChanged, { name: 'mode' });
        expect(ctrl()).toHaveAttribute('aria-pressed', 'false');
      });
    });
  });

  describe('when the iPhone app says whether the keyboard is up (ganymede#1241)', () => {
    const bar = () => screen.queryByRole('toolbar', { name: 'Keys' });
    const say = async (up: boolean) => {
      act(() => setAppKeyboardUp(up));
      await settle();
    };

    it('shows though the visible area is less than 120 points shorter', async () => {
      const { input } = setup();
      await settle();
      input.focus();
      viewport.height = 710;
      await say(true);
      expect(bar()).toHaveStyle({ top: '710px' });
    });

    it('stays as the app’s hidden bars give the page height back', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      await say(true);
      viewport.height = 720;
      viewport.dispatchEvent(new Event('resize'));
      await settle();
      expect(bar()).toHaveStyle({ top: '720px' });
    });

    it('hides when the app says down, though the visible area is short', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      expect(bar()).not.toBeNull();
      await say(false);
      expect(bar()).toBeNull();
    });

    it('stops listening to the app when it unmounts', async () => {
      const { view } = setup();
      await settle();
      const frames = vi.fn(() => 0);
      vi.stubGlobal('requestAnimationFrame', frames);
      view.unmount();
      act(() => setAppKeyboardUp(true));
      expect(frames).not.toHaveBeenCalled();
    });

    it('still needs a cell being edited, a touch screen and no pinch zoom', async () => {
      const { input } = setup();
      await say(true);
      expect(bar()).toBeNull();
      input.focus();
      await settle();
      expect(bar()).not.toBeNull();
      viewport.scale = 2;
      viewport.dispatchEvent(new Event('resize'));
      await settle();
      expect(bar()).toBeNull();
      viewport.scale = 1;
      coarse = false;
      viewport.dispatchEvent(new Event('resize'));
      await settle();
      expect(bar()).toBeNull();
    });
  });

  describe('reports whether a cell is edited (ganymede#1241)', () => {
    it('on focus and blur, once per change', async () => {
      const onEditing = vi.fn();
      const { input, notebook } = setup(onEditing);
      await settle();
      expect(onEditing).not.toHaveBeenCalled();
      input.focus();
      await settle();
      emit(notebook.stateChanged, { name: 'dirty' });
      await settle();
      expect(onEditing.mock.calls).toEqual([[true]]);
      input.blur();
      await settle();
      expect(onEditing.mock.calls).toEqual([[true], [false]]);
    });

    it('on leaving edit mode', async () => {
      const onEditing = vi.fn();
      const { input, notebook } = setup(onEditing);
      input.focus();
      await settle();
      (notebook as unknown as { mode: string }).mode = 'command';
      emit(notebook.stateChanged, { name: 'mode' });
      await settle();
      expect(onEditing).toHaveBeenLastCalledWith(false);
    });

    it('false while the page is pinch zoomed, as the row hides', async () => {
      const onEditing = vi.fn();
      const { input } = setup(onEditing);
      input.focus();
      await settle();
      viewport.scale = 1.5;
      viewport.dispatchEvent(new Event('resize'));
      await settle();
      expect(onEditing.mock.calls).toEqual([[true], [false]]);
      viewport.scale = 1;
      viewport.dispatchEvent(new Event('resize'));
      await settle();
      expect(onEditing.mock.calls).toEqual([[true], [false], [true]]);
    });

    it('false when it unmounts, as for the journal or a read-only notebook', async () => {
      const onEditing = vi.fn();
      const { input, view } = setup(onEditing);
      input.focus();
      await settle();
      view.unmount();
      expect(onEditing.mock.calls).toEqual([[true], [false]]);
    });

    it('false when another notebook takes its place', async () => {
      const onEditing = vi.fn();
      const { input, view, notebook, commands } = setup(onEditing);
      input.focus();
      await settle();
      const other = {
        mode: 'command',
        activeCell: null,
        stateChanged: new Signal({}),
        activeCellChanged: new Signal({}),
      } as unknown as Notebook;
      expect(other).not.toBe(notebook);
      view.rerender(
        <KeyboardBar notebook={other} commands={commands} onEditingChange={onEditing} />,
      );
      expect(onEditing.mock.calls).toEqual([[true], [false]]);
    });
  });

  describe('Hide keyboard (ganymede#1241)', () => {
    const hide = () => screen.getByRole('button', { name: 'Hide keyboard' });

    it('is pinned outside the keys that scroll, in the one toolbar', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      expect(screen.getAllByRole('toolbar')).toHaveLength(1);
      expect(screen.getByRole('toolbar', { name: 'Keys' })).toContainElement(hide());
      expect(hide().closest('.keyboard-bar-keys')).toBeNull();
      expect(
        screen.getByRole('button', { name: 'Run the cell' }).closest('.keyboard-bar-keys'),
      ).not.toBeNull();
    });

    it('leaves edit mode and releases the modifiers', async () => {
      const { input, commands } = setup();
      await keyboardComesUp(input);
      const ctrl = screen.getByRole('button', { name: 'Control' });
      await userEvent.click(ctrl);
      expect(ctrl).toHaveAttribute('aria-pressed', 'true');
      await userEvent.click(hide());
      expect(commands.execute).toHaveBeenCalledWith('command-mode');
      expect(ctrl).toHaveAttribute('aria-pressed', 'false');
    });

    it('keeps the focus on pointerdown, as the other keys do', async () => {
      const { input } = setup();
      await keyboardComesUp(input);
      expect(fireEvent.pointerDown(hide())).toBe(false);
      expect(fireEvent.mouseDown(hide())).toBe(false);
    });
  });
});
