/**
 * Hardware keys the iPad app hands the page (#1347).
 *
 * WebKit on iOS gives the page a hardware key only while a text input session
 * is active, so in command mode (focus on a cell, not in an editor) the
 * notebook's own keys (A, B, M, J, K, `?`, H, Shift+Enter) never reach it.
 * The app does get the press, and calls `window.__ganymedeHardwareKey` with
 * it (`HardwareKey`, apps/apple/Sources/Ganymede/HardwareKeys.swift). This
 * dispatches it as a `keydown` where the page would have got it.
 *
 * The app passes every press that reaches its web view, and WebKit sometimes
 * passes one too (a key in a cell's editor or a field, and the first key
 * after the web view takes the keyboard), so each press runs once:
 * - an app press that WebKit's `keydown` of the same key came just before is
 *   dropped, and WebKit's `keydown` that comes just after an app press the
 *   page dispatched is stopped before the page's listeners, one for one;
 * - WebKit's late `keydown` that lands in a field the dispatched press itself
 *   moved the focus to (`?` opens the overlay and focuses its filter, Enter
 *   opens a cell's editor) is stopped too, if it comes before any typing
 *   there;
 * - an app press while a field or an editor has the focus is dropped, as
 *   WebKit's text input session has it, but for Esc.
 */

import { takesText } from './keyboard-bar';

/** A press as the app describes it: a `keydown`'s fields. */
export type HardwareKey = {
  key: string;
  code: string;
  keyCode: number;
  shiftKey: boolean;
  altKey: boolean;
  ctrlKey: boolean;
  metaKey: boolean;
};

declare global {
  interface Window {
    __ganymedeHardwareKey?: (key: HardwareKey) => void;
  }
}

/** How long a press waits for WebKit's own `keydown` of it, in ms. */
export const HARDWARE_KEY_WAIT = 60;
/**
 * How long before the app's call WebKit's `keydown` counts as the same press.
 * The app's call can take most of a second to arrive (800 ms on CI); the
 * pairing is one for one, so a longer wait drops no other press.
 */
const BEFORE = 1000;
/**
 * How long after the page dispatched a press WebKit's `keydown` of the key
 * counts as the same press. WebKit sometimes passes a press to the page too,
 * late: the first key after the web view takes the keyboard, and on CI a
 * later one as well, 220 ms to 2 s after the page dispatched the app's, up to
 * 2.2 s after the press (#1217). The pairing is one for one, so a longer
 * window never drops a press: a `keydown` paired with an earlier press of the
 * key leaves its own press from the app unpaired, and that one runs.
 */
const AFTER = 5000;
/**
 * How long after the page dispatched a press WebKit's `keydown` of the key in
 * a field counts as the same press, when that press moved the focus into the
 * field. Shorter than `AFTER`: there a `keydown` that isn't the duplicate is
 * typing, and the window loses it. The duplicate came up to 2 s after the
 * dispatch on CI.
 */
const AFTER_INTO_FIELD = 2500;

const MODIFIERS = new Set(['Shift', 'Control', 'Alt', 'Meta', 'CapsLock']);

/**
 * Where a press goes: the focused element, or with nothing focused (as right
 * after a notebook opens) the active cell of the notebook on screen in
 * command mode, which takes the focus, as a click on it would.
 */
function target(doc: Document): Element {
  const active = doc.activeElement;
  if (active && active !== doc.body && active !== doc.documentElement) return active;
  const notebooks = Array.from(
    doc.querySelectorAll<HTMLElement>('.jp-Notebook.jp-mod-commandMode'),
  );
  const shown = notebooks.find(nb => nb.getClientRects().length > 0) ?? notebooks[0];
  const cell = shown?.querySelector<HTMLElement>('.jp-Cell.jp-mod-active') ?? shown;
  if (cell) {
    cell.focus({ preventScroll: true });
    if (doc.activeElement === cell) return cell;
  }
  return doc.body;
}

/** Installs `window.__ganymedeHardwareKey`; the returned function removes it. */
export function startHardwareKeys(win: Window = window): () => void {
  const ours = new WeakSet<Event>();
  // Per key (`code`), when the page got a press from WebKit that no press
  // from the app has been paired with yet, and when it dispatched one of the
  // app's that no press from WebKit has been paired with.
  const fromWebKit = new Map<string, number[]>();
  const dispatched = new Map<string, number[]>();
  const now = () => win.performance.now();
  /** Takes the oldest time in `map` for `code` no older than `since`. */
  const pair = (map: Map<string, number[]>, code: string, since: number): boolean => {
    const times = (map.get(code) ?? []).filter(t => t >= since);
    const paired = times.shift() !== undefined;
    if (times.length) map.set(code, times);
    else map.delete(code);
    return paired;
  };

  // The last press the page dispatched, while WebKit's late `keydown` of it
  // may still land in a field it moved the focus to: cleared when a later
  // press is dispatched and when anything is typed in a field. A duplicate
  // that came outside the field already took the press from `dispatched`, so
  // the field branch's `pair` no longer matches it.
  let intoField: { code: string; at: number } | undefined;

  // Before the page's own listeners (theirs are on the document).
  const record = (e: KeyboardEvent) => {
    if (ours.has(e)) return;
    const at = now();
    const inField = takesText(e.target as Element | null);
    // WebKit's own of a press already dispatched: the page has it. Not in
    // a field or an editor, where WebKit passes every key and a press is
    // typing (an app press that went there, Esc, came first and isn't),
    // unless the press itself took the focus there and nothing was typed
    // since: then it is the press's duplicate, which would type the key.
    const last = intoField;
    // A modifier alone (WebKit passes ⇧, ⌘ and ⌥ as they go down) types
    // nothing.
    if (inField && !MODIFIERS.has(e.key)) intoField = undefined;
    const duplicate = inField
      ? last !== undefined &&
        last.code === e.code &&
        last.at >= at - AFTER_INTO_FIELD &&
        pair(dispatched, e.code, last.at)
      : pair(dispatched, e.code, at - AFTER);
    if (duplicate) {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    const times = (fromWebKit.get(e.code) ?? []).filter(t => t >= at - BEFORE);
    fromWebKit.set(e.code, [...times, at]);
  };
  win.addEventListener('keydown', record, true);

  const deliver = (key: HardwareKey, at: number) => {
    if (pair(fromWebKit, key.code, at - BEFORE)) return;
    const doc = win.document;
    // A field's typing is WebKit's. Esc isn't typing, and an iPad keyboard
    // has none, so ⌘. (which the app gives as Esc) gets to a field this way.
    if (key.code !== 'Escape' && takesText(doc.activeElement)) return;
    const el = target(doc);
    const event = new KeyboardEvent('keydown', {
      key: key.key,
      code: key.code,
      shiftKey: key.shiftKey,
      altKey: key.altKey,
      ctrlKey: key.ctrlKey,
      metaKey: key.metaKey,
      bubbles: true,
      cancelable: true,
      composed: true,
    });
    // Lumino matches keys by `keyCode`, which the init dictionary can't set.
    Object.defineProperty(event, 'keyCode', { get: () => key.keyCode });
    Object.defineProperty(event, 'which', { get: () => key.keyCode });
    ours.add(event);
    const sent = now();
    dispatched.set(key.code, [
      ...(dispatched.get(key.code) ?? []).filter(t => t >= sent - AFTER),
      sent,
    ]);
    // Only a press dispatched outside a field can move the focus into one
    // and leave its duplicate to be typed there; one into a field (Esc) is
    // its own.
    intoField = takesText(el) ? undefined : { code: key.code, at: sent };
    el.dispatchEvent(event);
  };

  const receive = (key: HardwareKey) => {
    const at = now();
    win.setTimeout(() => deliver(key, at), HARDWARE_KEY_WAIT);
  };
  win.__ganymedeHardwareKey = receive;
  return () => {
    win.removeEventListener('keydown', record, true);
    if (win.__ganymedeHardwareKey === receive) delete win.__ganymedeHardwareKey;
  };
}
