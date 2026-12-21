## 2026-12-15, modifier keys on the keyboard bar (#1378)

Why: #1350 (⌥⌘/ opens Keyboard Shortcuts on the iPhone) couldn't be tested
by hand, because the iPhone's on-screen keyboard has no ⌘ or ⌥ and the bar
above it (#209) had none either.

- The iPhone wasn't a Mac for keys. `navigator.platform` is `iPhone` there
  (`MacIntel` on an iPad), so `IS_MAC` in `src/lib/shortcuts.ts` and
  Lumino's `Platform.IS_MAC` were both false: `Accel` meant Ctrl, the page
  wrote `Ctrl+Alt+/`, and Lumino ignores `metaKey` off a Mac, so ⌘ did
  nothing, from the bar or a hardware keyboard. CodeMirror already counts
  iOS as a Mac. `src/lib/apple-keys.ts` now owns the test
  (`/Mac|iPhone|iPad|iPod/i`) and sets `Platform.IS_MAC` when it holds.
  Lumino normalizes `Accel` as a binding is added and reads the flag on
  every keydown, so the module is the first import of `main.tsx` and is
  also imported by `shortcuts.ts`, which uses its `IS_APPLE` for `IS_MAC`.
  `@lumino/domutils` 2.0.5 is now a direct dependency; it was already in
  the lockfile, deduped, so nothing new is downloaded.
- `src/lib/keyboard-bar.ts`: a `modifier` bar key. `barKeys(mac)` puts ⌃
  ⌥ ⌘ after tab on an Apple platform and ctrl and alt elsewhere (no meta,
  which Lumino ignores off a Mac). `BAR_KEYS` is `barKeys()` for this page.
- A latched modifier turns the next key into a chord. `chordFor(char,
mods)` gives the keydown a US keyboard sends for a character: Lumino's
  `EN_US` layout reads `keyCode`, so a-z are 65-90, digits 48-57, space 32
  and punctuation 186-192 and 219-222; a shifted symbol is its base key
  plus `shiftKey` (`?` is `/` 191 with Shift), and `key` stays the
  character. A character with no such key (`é`) has no chord. The keydown
  is constructed and dispatched on the editor, so it bubbles through the
  notebook's Lumino listener, CodeMirror and the page's window listener as
  a hardware chord does; no shortcut is special-cased.
- Keys typed on the on-screen keyboard while a modifier is latched:
  `KeyboardBar` adds window capture listeners (they run before the
  notebook's document-capture one). `interceptTyped` decides, and
  `sendChord` sends; only when it sent does the original get
  `preventDefault` and `stopImmediatePropagation`, so a key with no cell
  to go to still types. The latch always releases after an intercepted
  event that isn't `ignore`. A trusted `keydown` with no ctrl/alt/meta
  already set is turned into a chord for a character with a key of its
  own and for a named key (`Enter` 13, `Backspace` 8, `Delete` 46, `Tab`
  9, `Escape` 27, the arrows 37-40), which `chordFor` finds through
  `namedChord` and one table. A modifier key alone (`Shift`, `Meta`,
  `Control`, `Alt`, `CapsLock`) is ignored, and so is a keydown whose
  `key` is `Unidentified` or `Process` or whose keyCode is 229: iOS sends
  those, and the `beforeinput` that follows decides. Any other
  multi-character key (an F key) releases. `beforeinput`: `insertText`
  with one character is a chord; `insertParagraph` and `insertLineBreak`
  are Enter, `deleteContentBackward` is Backspace and
  `deleteContentForward` is Delete; any other input type
  (`insertReplacementText`, `insertCompositionText`, a paste) and a
  character with no key of its own type and release. Untrusted events
  (our own chords) are ignored, so they aren't intercepted again.
- Latched modifiers release after any non-modifier key, when the bar
  hides, when the active cell changes (`notebook.activeCellChanged`) and
  when the notebook leaves edit mode. Run and esc run their commands and
  release.
- Tests: `keyboard-bar.test.ts` (bar per platform, the `chordFor` table,
  `pressBarKey` with and without modifiers, a chord reaching a Lumino
  `Ctrl Alt /` binding, `namedChord`, `interceptTyped` for each case),
  `KeyboardBar.test.tsx` (latch, chord and release, Run, hiding, release on
  a cell change and on leaving edit mode, and the real window listeners:
  keydown, beforeinput, Return, composed text, with the trust check
  standing in for a trusted event), `apple-keys.test.ts` (iPhone, iPad,
  iPod and Mac set the flag, Linux doesn't). A test in `shortcuts.test.ts`
  that imported `shortcuts` as a Mac now restores `Platform.IS_MAC`, since
  the import sets it.
- Not tested here: the by-hand iPhone check (in a cell, tap ⌥ ⌘ then `/`;
  Keyboard Shortcuts opens), which goes on #1206. jsdom can't make trusted
  events, so the component test marks its events as trusted through a
  partial mock of `interceptTyped`'s trust check.
- `docs/shortcuts.md`, "On a touch screen", describes the keys, with an
  "Unreleased" note.
