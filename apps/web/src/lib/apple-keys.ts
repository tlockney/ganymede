/**
 * Makes Lumino treat an iPhone as a Mac for keys (#1378).
 *
 * Lumino decides `Platform.IS_MAC` from `navigator.platform` matching
 * `/Mac/`. An iPad reports `MacIntel`, so it passes, but an iPhone reports
 * `iPhone` and an iPod `iPod`, so they didn't: `Accel` meant Ctrl there,
 * and Lumino ignored `metaKey`, which counts only on a Mac. A ⌘ on a
 * hardware keyboard attached to an iPhone, or on the keyboard bar, did
 * nothing. CodeMirror already counts iOS as a Mac (its `Mod` is ⌘), so
 * this makes the notebook's keys agree with the editor's.
 *
 * Lumino normalizes `Accel` when a binding is added, and reads
 * `Platform.IS_MAC` for every keydown and when it formats a keystroke, so
 * this must run before any binding is made. `main.tsx` imports it first,
 * and `shortcuts.ts`, where the bindings are made, imports it too, so a
 * test or another entry point gets it.
 */
import { Platform } from '@lumino/domutils';

/** The platforms whose keyboards have ⌘ and ⌥: a Mac, iPad, iPhone, iPod. */
export const APPLE_PLATFORM = /Mac|iPhone|iPad|iPod/i;

/**
 * Whether this is an Apple platform, by `navigator.platform`. False where
 * there is no `navigator` (a worker, a test environment without one).
 */
export const IS_APPLE = typeof navigator !== 'undefined' && APPLE_PLATFORM.test(navigator.platform);

// `IS_MAC` is a `const` in Lumino's typings, but a plain property at run
// time, and the tests of key handling set it the same way.
if (IS_APPLE) Reflect.set(Platform, 'IS_MAC', true);
