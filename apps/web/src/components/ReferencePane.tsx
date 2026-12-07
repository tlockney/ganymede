/**
 * The API Reference in the browser web app's main view (#1178): a small
 * header and one frame of `reference.html`, which picking another entry
 * navigates rather than replacing. The page under it stays mounted, hidden.
 *
 * The reference page posts to this one (`src/lib/reference.ts`): Insert, and
 * which page it shows. A message counts only from this frame and this
 * origin, and its shape is checked again here.
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { activeThemeSetting, onThemeChange, type Scheme } from '../lib/app-theme';
import {
  type ReferenceTarget,
  pageLabel,
  parseFrameMessage,
  referenceUrl,
} from '../lib/reference-frame';
import { useReferenceIndex } from '../lib/reference-index';

/** Copy, paste, cut, undo, redo and select all. */
const EDITING_KEYS = /^[acvxyz]$/i;

type Bridge = { setInsertEnabled?(enabled: boolean): void };

export function ReferencePane({
  target,
  scheme,
  insertEnabled,
  onInsert,
  onClose,
}: {
  /** What to show; a new object (even an equal one) navigates the frame again. */
  target: ReferenceTarget;
  scheme: Scheme;
  /** Whether a TypeScript notebook is open to take an example. */
  insertEnabled: boolean;
  /** Adds the example to that notebook; false when it can't. */
  onInsert(code: string, language: string): boolean;
  onClose(): void;
}) {
  const frame = useRef<HTMLIFrameElement>(null);
  // The frame is made once, on the first target; later ones navigate it.
  const [src] = useState(() => referenceUrl(target, scheme));
  const shownTarget = useRef(target);
  const schemeRef = useRef(scheme);
  const themeIdRef = useRef(activeThemeSetting().theme);
  const enabledRef = useRef(insertEnabled);
  enabledRef.current = insertEnabled;
  const insertRef = useRef(onInsert);
  insertRef.current = onInsert;
  const closeRef = useRef(onClose);
  closeRef.current = onClose;
  const index = useReferenceIndex(true);
  const [page, setPage] = useState(target.page);

  /** Tells the page whether its Insert buttons work now. */
  const syncInsert = useCallback(() => {
    try {
      const bridge = (
        frame.current?.contentWindow as
          (Window & { __ganymedeReference?: Bridge }) | null | undefined
      )?.__ganymedeReference;
      bridge?.setInsertEnabled?.(enabledRef.current);
    } catch {
      // A frame that is not ours (or is gone) has nothing to tell.
    }
  }, []);
  useEffect(syncInsert, [insertEnabled, syncInsert]);

  // Another entry: the same frame goes there, without a history entry.
  useEffect(() => {
    if (shownTarget.current === target) return;
    shownTarget.current = target;
    setPage(target.page);
    const url = referenceUrl(target, schemeRef.current);
    const el = frame.current;
    if (!el) return;
    try {
      el.contentWindow!.location.replace(new URL(url, document.baseURI).href);
    } catch {
      el.src = url;
    }
  }, [target]);

  /** Tells the page the app's scheme and theme id now, as its own `ganymede-theme` event. */
  const sendScheme = useCallback(() => {
    try {
      frame.current?.contentWindow?.dispatchEvent(
        new CustomEvent('ganymede-theme', {
          detail: { scheme: schemeRef.current, theme: themeIdRef.current },
        }),
      );
    } catch {
      // As above.
    }
  }, []);

  // A change of the app's scheme reaches the page without reloading it.
  useEffect(() => {
    if (schemeRef.current === scheme) return;
    schemeRef.current = scheme;
    sendScheme();
  }, [scheme, sendScheme]);

  // A change of the app's theme setting, a new theme id included, reaches the
  // page too. The page ignores `storage` events: the app is its only source.
  useEffect(
    () =>
      onThemeChange(applied => {
        schemeRef.current = applied.scheme;
        themeIdRef.current = applied.setting.theme;
        sendScheme();
      }),
    [sendScheme],
  );

  // Keys pressed in the frame go to the app's own handlers (⌘S, ⇧⌘P,
  // ⌃⌥S…), which listen on this window, and Escape closes the reference.
  // Attached on each load: a navigation of the frame is a new document.
  const detachKeys = useRef<(() => void) | undefined>(undefined);
  const forwardKeys = useCallback(() => {
    detachKeys.current?.();
    detachKeys.current = undefined;
    const win = frame.current?.contentWindow;
    if (!win) return;
    const onKey = (event: Event) => {
      const key = event as KeyboardEvent;
      // The page already used it: its filter cleared or its own sidebar closed.
      if (key.defaultPrevented) return;
      if (key.key === 'Escape') {
        key.preventDefault();
        closeRef.current();
        return;
      }
      if (!(key.metaKey || key.ctrlKey || key.altKey)) return;
      // Copy, paste, undo and select all stay with the frame.
      if (!key.altKey && EDITING_KEYS.test(key.key)) return;
      const copy = new KeyboardEvent('keydown', {
        key: key.key,
        code: key.code,
        location: key.location,
        ctrlKey: key.ctrlKey,
        metaKey: key.metaKey,
        altKey: key.altKey,
        shiftKey: key.shiftKey,
        repeat: key.repeat,
        bubbles: true,
        cancelable: true,
        // The shortcut matcher reads the key code, which a browser leaves 0
        // unless it is given (init dictionaries don't type it).
        ...({ keyCode: key.keyCode } as KeyboardEventInit),
      });
      if (copy.keyCode !== key.keyCode) {
        Object.defineProperty(copy, 'keyCode', { get: () => key.keyCode });
      }
      // An app that handled it stopped the browser's own (⌘S's Save Page).
      if (!window.dispatchEvent(copy)) key.preventDefault();
    };
    try {
      win.addEventListener('keydown', onKey);
      detachKeys.current = () => {
        try {
          win.removeEventListener('keydown', onKey);
        } catch {
          // A frame that is gone has nothing to detach.
        }
      };
    } catch {
      // Not a frame of ours.
    }
  }, []);
  useEffect(() => () => detachKeys.current?.(), []);

  useEffect(() => {
    const onMessage = (event: MessageEvent) => {
      if (event.origin !== window.location.origin) return;
      const win = frame.current?.contentWindow;
      if (!win || event.source !== win) return;
      const message = parseFrameMessage(event.data);
      if (!message) return;
      if (message.type === 'page') {
        // The page has drawn (its Insert buttons exist now) and says which page it shows.
        setPage(message.page);
        syncInsert();
      } else if (message.action === 'insert' && enabledRef.current) {
        if (insertRef.current(message.code, message.language)) closeRef.current();
      }
    };
    window.addEventListener('message', onMessage);
    return () => window.removeEventListener('message', onMessage);
  }, [syncInsert]);

  const label = pageLabel(index.status === 'ready' ? index.index : undefined, page);
  const first = useRef(true);
  return (
    <section
      className="reference-pane"
      aria-label="API Reference"
      onKeyDown={e => {
        // From the header; the frame's keys come through `forwardKeys`.
        if (e.key === 'Escape' && !e.defaultPrevented) onClose();
      }}
    >
      <header className="reference-header">
        <h2>API Reference</h2>
        {label && <span className="reference-page-label">{label}</span>}
        <button type="button" className="reference-close" onClick={onClose}>
          Close
        </button>
      </header>
      <iframe
        ref={frame}
        className="reference-frame"
        title="API Reference"
        src={src}
        allow="clipboard-write"
        onLoad={() => {
          syncInsert();
          forwardKeys();
          // The address says the scheme of when the frame was made.
          sendScheme();
          if (first.current) {
            first.current = false;
            frame.current?.contentWindow?.focus();
          }
        }}
      />
    </section>
  );
}
