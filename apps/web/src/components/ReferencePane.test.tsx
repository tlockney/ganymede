import { act, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { saveThemeSetting } from '../lib/app-theme';
import { resetReferenceIndexForTests } from '../lib/reference-index';
import { MAX_EXAMPLE_BYTES } from '../lib/reference-frame';
import { ReferencePane } from './ReferencePane';

const INDEX = {
  pages: [
    {
      id: 'jupyter',
      label: 'jupyter',
      title: 'jupyter reference',
      packageName: 'p',
      packageVersion: '1.0.0',
      entries: [],
    },
    {
      id: 'host',
      label: 'Host API',
      title: 'Host API reference',
      packageName: 'p',
      packageVersion: '1.0.0',
      entries: [],
    },
  ],
};

/** What the frame's window is, as far as the pane can tell. */
function fakeFrameWindow() {
  const events = new EventTarget();
  return {
    location: { replace: vi.fn() },
    // The theme event is recorded; keys are real events the pane listens for.
    dispatchEvent: vi.fn(),
    addEventListener: events.addEventListener.bind(events),
    removeEventListener: events.removeEventListener.bind(events),
    /** A key pressed in the frame. */
    press: (init: KeyboardEventInit) => {
      const event = new KeyboardEvent('keydown', { cancelable: true, bubbles: true, ...init });
      events.dispatchEvent(event);
      return event;
    },
    /** A key event made elsewhere, pressed in the frame. */
    pressEvent: (event: KeyboardEvent) => events.dispatchEvent(event),
    focus: vi.fn(),
    __ganymedeReference: { setInsertEnabled: vi.fn() },
  };
}

let frameWindow: ReturnType<typeof fakeFrameWindow>;

beforeEach(() => {
  resetReferenceIndexForTests();
  vi.stubGlobal('fetch', async () => new Response(JSON.stringify(INDEX)));
  frameWindow = fakeFrameWindow();
  vi.spyOn(HTMLIFrameElement.prototype, 'contentWindow', 'get').mockImplementation(
    () => frameWindow as unknown as WindowProxy,
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function renderPane(props: Partial<Parameters<typeof ReferencePane>[0]> = {}) {
  const handlers = { onInsert: vi.fn(() => true), onClose: vi.fn() };
  const initial = {
    target: { page: 'jupyter', anchor: 'jupyter-display' },
    scheme: 'light' as const,
    insertEnabled: true,
    ...handlers,
    ...props,
  };
  const utils = render(<ReferencePane {...initial} />);
  const frame = () => screen.getByTitle('API Reference') as HTMLIFrameElement;
  const rerender = (next: Partial<Parameters<typeof ReferencePane>[0]>) =>
    utils.rerender(<ReferencePane {...initial} {...next} />);
  return { ...handlers, frame, rerender, unmount: utils.unmount };
}

function post(data: unknown, init: { origin?: string; source?: unknown } = {}) {
  act(() => {
    window.dispatchEvent(
      new MessageEvent('message', {
        data,
        origin: init.origin ?? window.location.origin,
        source: ('source' in init ? init.source : frameWindow) as MessageEventSource,
      }),
    );
  });
}

const example = (over: Record<string, unknown> = {}) => ({
  type: 'ganymede-reference-example',
  action: 'insert',
  code: 'go()',
  language: 'typescript',
  ...over,
});

describe('ReferencePane (#1178)', () => {
  it('shows a header with the page and Close, over one frame of reference.html', async () => {
    const { frame, onClose } = renderPane();
    expect(screen.getByRole('region', { name: 'API Reference' })).toBeInTheDocument();
    expect(screen.getByRole('heading', { name: 'API Reference' })).toBeInTheDocument();
    expect(
      await screen.findByText('jupyter', { selector: '.reference-page-label' }),
    ).toBeInTheDocument();
    expect(frame().getAttribute('src')).toBe(
      'reference.html?page=jupyter&theme=light#jupyter-display',
    );
    expect(frame()).toHaveAttribute('allow', 'clipboard-write');
    await userEvent.click(screen.getByRole('button', { name: 'Close' }));
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('with no page names the first one, and follows the page the frame says it shows', async () => {
    renderPane({ target: {} });
    expect(
      await screen.findByText('jupyter', { selector: '.reference-page-label' }),
    ).toBeInTheDocument();
    post({ type: 'ganymede-reference-page', page: 'host' });
    expect(screen.getByText('Host API', { selector: '.reference-page-label' })).toBeInTheDocument();
  });

  it('reuses the one frame: another entry navigates it, even the same one again', () => {
    const { frame, rerender } = renderPane();
    const first = frame();
    rerender({ target: { page: 'host', anchor: 'host-files-read' } });
    expect(screen.getAllByTitle('API Reference')).toHaveLength(1);
    expect(frame()).toBe(first);
    expect(frameWindow.location.replace).toHaveBeenLastCalledWith(
      new URL('reference.html?page=host&theme=light#host-files-read', document.baseURI).href,
    );
    // The first address is the frame's own `src`; it isn't set again.
    expect(first.getAttribute('src')).toBe(
      'reference.html?page=jupyter&theme=light#jupyter-display',
    );

    // The same pick again is a new object: it goes there again.
    rerender({ target: { page: 'host', anchor: 'host-files-read' } });
    expect(frameWindow.location.replace).toHaveBeenCalledTimes(2);
  });

  it('follows the app’s scheme without reloading the frame', () => {
    const { rerender } = renderPane();
    expect(frameWindow.dispatchEvent).not.toHaveBeenCalled();
    rerender({ scheme: 'dark' });
    expect(frameWindow.dispatchEvent).toHaveBeenCalledTimes(1);
    const event = frameWindow.dispatchEvent.mock.calls[0]![0] as CustomEvent;
    expect(event.type).toBe('ganymede-theme');
    expect(event.detail).toMatchObject({ scheme: 'dark' });
    expect(frameWindow.location.replace).not.toHaveBeenCalled();
    // A later navigation uses the scheme then.
    rerender({ scheme: 'dark', target: { page: 'host' } });
    expect(frameWindow.location.replace).toHaveBeenLastCalledWith(
      new URL('reference.html?page=host&theme=dark', document.baseURI).href,
    );
  });

  it('tells the page the scheme again when the app’s theme setting changes, and when the frame loads', () => {
    const { frame, rerender } = renderPane();
    // The app went dark after the frame was made with ?theme=light.
    rerender({ scheme: 'dark' });
    frameWindow.dispatchEvent.mockClear();

    // Another theme id in Settings: the scheme is the same, the page is told anyway,
    // as the app's own storage write sends it no event.
    act(() => {
      saveThemeSetting({ theme: 'nord', appearance: 'dark' });
    });
    expect(frameWindow.dispatchEvent).toHaveBeenCalledTimes(1);
    const event = frameWindow.dispatchEvent.mock.calls[0]![0] as CustomEvent;
    expect(event.type).toBe('ganymede-theme');
    // The theme id goes with the scheme: the page takes nothing from storage.
    expect(event.detail).toEqual({ scheme: 'dark', theme: 'nord' });

    // A scheme change after that carries the id still.
    frameWindow.dispatchEvent.mockClear();
    rerender({ scheme: 'light' });
    expect((frameWindow.dispatchEvent.mock.calls[0]![0] as CustomEvent).detail).toEqual({
      scheme: 'light',
      theme: 'nord',
    });

    // A navigation of the frame loads its address's scheme again.
    frameWindow.dispatchEvent.mockClear();
    act(() => {
      frame().dispatchEvent(new Event('load'));
    });
    expect((frameWindow.dispatchEvent.mock.calls.at(-1)![0] as CustomEvent).detail).toEqual({
      scheme: 'light',
      theme: 'nord',
    });
  });

  it('stops following the theme once it is gone', () => {
    const { unmount } = renderPane();
    unmount();
    frameWindow.dispatchEvent.mockClear();
    act(() => {
      saveThemeSetting({ theme: 'nord', appearance: 'dark' });
    });
    expect(frameWindow.dispatchEvent).not.toHaveBeenCalled();
  });

  describe('keys pressed in the frame', () => {
    const load = (frame: () => HTMLIFrameElement) =>
      act(() => {
        frame().dispatchEvent(new Event('load'));
      });

    it('go to the app’s own handlers, and stop the browser’s when they handled it', () => {
      const { frame } = renderPane();
      load(frame);
      const seen: KeyboardEvent[] = [];
      const app = (e: KeyboardEvent) => {
        seen.push(e);
        if (e.key === 's') e.preventDefault();
      };
      window.addEventListener('keydown', app);
      try {
        // ⌘S: saved, so the browser's Save Page is not.
        const save = frameWindow.press({ key: 's', code: 'KeyS', keyCode: 83, metaKey: true });
        expect(seen).toHaveLength(1);
        expect(seen[0]).toMatchObject({
          key: 's',
          code: 'KeyS',
          // The app's shortcut matcher reads the key code.
          keyCode: 83,
          metaKey: true,
          shiftKey: false,
        });
        expect(save.defaultPrevented).toBe(true);

        // ⇧⌘P, ⌃⌥S: the same, and left alone when the app leaves it.
        const palette = frameWindow.press({
          key: 'P',
          code: 'KeyP',
          metaKey: true,
          shiftKey: true,
        });
        expect(seen[1]).toMatchObject({ key: 'P', metaKey: true, shiftKey: true });
        expect(palette.defaultPrevented).toBe(false);
        frameWindow.press({ key: 's', code: 'KeyS', ctrlKey: true, altKey: true });
        expect(seen).toHaveLength(3);

        // Plain typing, and copy, paste and select all, stay in the frame.
        frameWindow.press({ key: 'x' });
        frameWindow.press({ key: 'c', metaKey: true });
        frameWindow.press({ key: 'a', ctrlKey: true });
        frameWindow.press({ key: 'v', metaKey: true });
        expect(seen).toHaveLength(3);

        // One the page already used (its own filter) is not sent on.
        frameWindow.press({ key: 's', metaKey: true });
        const used = new KeyboardEvent('keydown', { key: 'p', metaKey: true, cancelable: true });
        used.preventDefault();
        (frameWindow as unknown as EventTarget).dispatchEvent(used);
        expect(seen).toHaveLength(4);
      } finally {
        window.removeEventListener('keydown', app);
      }
    });

    it('carry the key code in an engine that drops it from the event’s init dictionary', () => {
      const Native = KeyboardEvent;
      // An engine that ignores `keyCode` in `KeyboardEventInit` leaves it 0.
      vi.stubGlobal(
        'KeyboardEvent',
        class extends Native {
          constructor(type: string, init?: KeyboardEventInit) {
            const { keyCode: _dropped, ...rest } = (init ?? {}) as KeyboardEventInit & {
              keyCode?: number;
            };
            super(type, rest);
          }
        },
      );
      const { frame } = renderPane();
      load(frame);
      const seen: KeyboardEvent[] = [];
      const app = (e: KeyboardEvent) => void seen.push(e);
      window.addEventListener('keydown', app);
      try {
        // The press itself is made with the real constructor, as a browser does.
        const press = new Native('keydown', {
          key: '0',
          code: 'Digit0',
          keyCode: 48,
          ctrlKey: true,
          altKey: true,
          cancelable: true,
        } as KeyboardEventInit);
        frameWindow.pressEvent(press);
        expect(seen).toHaveLength(1);
        expect(seen[0]!.keyCode).toBe(48);
      } finally {
        window.removeEventListener('keydown', app);
        vi.unstubAllGlobals();
      }
    });

    it('close the reference on Escape, unless the page used it', () => {
      const { frame, onClose } = renderPane();
      load(frame);
      const used = new KeyboardEvent('keydown', { key: 'Escape', cancelable: true });
      used.preventDefault();
      (frameWindow as unknown as EventTarget).dispatchEvent(used);
      expect(onClose).not.toHaveBeenCalled();

      const esc = frameWindow.press({ key: 'Escape' });
      expect(onClose).toHaveBeenCalledTimes(1);
      expect(esc.defaultPrevented).toBe(true);
    });

    it('are followed again after each load, and not once the pane is gone', () => {
      const { frame, unmount, onClose } = renderPane();
      load(frame);
      load(frame);
      frameWindow.press({ key: 'Escape' });
      expect(onClose).toHaveBeenCalledTimes(1);
      unmount();
      frameWindow.press({ key: 'Escape' });
      expect(onClose).toHaveBeenCalledTimes(1);
    });

    it('Escape in the header closes it too', async () => {
      const { onClose } = renderPane();
      screen.getByRole('button', { name: 'Close' }).focus();
      await userEvent.keyboard('{Escape}');
      expect(onClose).toHaveBeenCalledTimes(1);
    });
  });

  it('tells the page whether Insert works: when it loads, when it renders, and when that changes', () => {
    const { frame, rerender } = renderPane({ insertEnabled: false });
    const set = frameWindow.__ganymedeReference.setInsertEnabled;
    expect(set).toHaveBeenLastCalledWith(false);
    set.mockClear();

    act(() => {
      frame().dispatchEvent(new Event('load'));
    });
    expect(set).toHaveBeenLastCalledWith(false);
    expect(frameWindow.focus).toHaveBeenCalledTimes(1);

    rerender({ insertEnabled: true });
    expect(set).toHaveBeenLastCalledWith(true);

    // Its buttons exist once it has drawn a page.
    set.mockClear();
    post({ type: 'ganymede-reference-page', page: 'jupyter' });
    expect(set).toHaveBeenCalledWith(true);

    // The focus moves in once, not on every load.
    act(() => {
      frame().dispatchEvent(new Event('load'));
    });
    expect(frameWindow.focus).toHaveBeenCalledTimes(1);
  });

  describe('messages from the frame', () => {
    it('inserts the example and closes the view', () => {
      const { onInsert, onClose } = renderPane();
      post(example());
      expect(onInsert).toHaveBeenCalledWith('go()', 'typescript');
      expect(onClose).toHaveBeenCalledTimes(1);
    });

    it('stays when the notebook could not take it', () => {
      const onInsert = vi.fn(() => false);
      const { onClose } = renderPane({ onInsert });
      post(example());
      expect(onInsert).toHaveBeenCalledTimes(1);
      expect(onClose).not.toHaveBeenCalled();
    });

    it('refuses a message from another origin', () => {
      const { onInsert, onClose } = renderPane();
      post(example(), { origin: 'https://evil.test' });
      expect(onInsert).not.toHaveBeenCalled();
      expect(onClose).not.toHaveBeenCalled();
    });

    it('refuses a message from a window that is not the frame', () => {
      const { onInsert } = renderPane();
      post(example(), { source: window });
      post(example(), { source: fakeFrameWindow() });
      post(example(), { source: null });
      expect(onInsert).not.toHaveBeenCalled();
    });

    it('refuses a message of the wrong shape or past 100 KB', () => {
      const { onInsert } = renderPane();
      post(null);
      post('insert');
      post(example({ action: 'run' }));
      post(example({ code: 7 }));
      post(example({ code: '' }));
      post(example({ language: undefined }));
      post(example({ code: 'x'.repeat(MAX_EXAMPLE_BYTES + 1) }));
      post(example({ code: '€'.repeat(Math.ceil(MAX_EXAMPLE_BYTES / 3) + 1) }));
      expect(onInsert).not.toHaveBeenCalled();
    });

    it('does not insert for Copy, which the page does itself, or while no notebook can take it', () => {
      const { onInsert, rerender } = renderPane();
      post(example({ action: 'copy' }));
      expect(onInsert).not.toHaveBeenCalled();
      rerender({ insertEnabled: false });
      post(example());
      expect(onInsert).not.toHaveBeenCalled();
    });

    it('stops listening when closed', () => {
      const { onInsert, unmount } = renderPane();
      unmount();
      post(example());
      expect(onInsert).not.toHaveBeenCalled();
    });
  });
});
