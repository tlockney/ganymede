/**
 * Whether the on-screen keyboard is up, as the iPhone app says it
 * (`on-screen-keyboard` command, from its keyboard notifications).
 *
 * The app hides its own bars while a cell is edited with the keyboard up,
 * which gives the page back height, so the page's own measure
 * (`keyboardUp`: how much shorter the visible area is) could then answer no,
 * hide the key row, and bring the bars back. Until the app has said, as in a
 * browser, on the iPad or in an older app, the page measures. The iPhone
 * app says as soon as the page is ready, `off` when it has seen none.
 */
import { Signal } from '@lumino/signaling';

const changed = new Signal<object, void>({});
let told: boolean | undefined;

/** The app's word on the keyboard; undefined before it has said. */
export function appKeyboardUp(): boolean | undefined {
  return told;
}

/**
 * Whether this is the iPhone app, which follows the keyboard: true once it
 * has said, as it does when the page becomes ready.
 */
export function appFollowsKeyboard(): boolean {
  return told !== undefined;
}

/** The app says whether the on-screen keyboard is up. */
export function setAppKeyboardUp(up: boolean): void {
  if (told === up) return;
  told = up;
  changed.emit();
}

/** Calls `listener` when what the app says changes. */
export function subscribeAppKeyboard(listener: () => void): () => void {
  const on = () => listener();
  changed.connect(on);
  return () => {
    changed.disconnect(on);
  };
}

/** For tests: forget what the app said. */
export function resetAppKeyboardForTests(): void {
  told = undefined;
}
