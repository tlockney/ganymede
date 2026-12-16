/**
 * Whether the page's window is the one the person is working in (#1391).
 *
 * In the Apple apps `document.hasFocus()` follows the web view's first
 * responder, not its window, so the app says (`window-active` command, from
 * its window and scene notifications). Until it has, as in a plain
 * browser, the page's own focus answers.
 */
import { Signal } from '@lumino/signaling';

const changed = new Signal<object, void>({});
let told: boolean | undefined;

/** The app's word on its window; the page's own focus before it has said. */
export function windowActive(): boolean {
  return told ?? (typeof document !== 'undefined' && document.hasFocus());
}

/** The app says whether its window is active. */
export function setWindowActive(active: boolean): void {
  if (told === active) return;
  told = active;
  changed.emit();
}

/** Calls `listener` when the app says its window's activity changed. */
export function subscribeWindowActive(listener: () => void): () => void {
  const on = () => listener();
  changed.connect(on);
  return () => {
    changed.disconnect(on);
  };
}

/** For tests: forget what the app said. */
export function resetWindowActiveForTests(): void {
  told = undefined;
}
