## 2026-12-10, API Reference frame shortcuts test and ⌃⌥0 over an open inspector (#1259)

Follow-ups from the review of the browser API Reference (#1255).

⌃⌥0 with the reference up used to close the reference and toggle the inspector, so with the inspector already open under the reference the press closed both, and the person saw only "back to the notebook". `toggleInspector` in `src/App.tsx` now reads the reference through a ref: with the reference up it closes it and leaves the inspector shown (open or not before); with no reference it toggles as before. The page's `toggle-inspector` command (the palette row, and the app's menu where it has one) goes through the same function. The palette labels that row by what it would do, so with the reference up it now reads Show Inspector: `inspectorOpen && !reference` goes into the palette context.

Tests:

- `e2e/reference-browser.spec.ts` has a case that focuses the reference frame and presses ⌃⌥0 there. The frame's keydown is forwarded to the app, the reference closes and the inspector opens; a second time with the inspector open it stays open; with no reference the key hides it. In Chromium it fails without the key code forwarding in `ReferencePane.tsx` (the `keyCode` in the init dictionary and the `defineProperty` fallback removed together), because the shortcut matcher reads the key code, and it fails without the `toggleInspector` change. Chromium honors `keyCode` in `KeyboardEventInit`, so the `defineProperty` fallback on its own can't fail there; the spec also runs in the WebKit e2e workflow.
- `ReferencePane.test.tsx` covers the fallback: with `KeyboardEvent` stubbed to drop `keyCode` from its init, as an engine that ignores it would, the forwarded ⌃⌥0 still has key code 48; it fails without the `defineProperty` lines.
- `src/App.test.tsx`: the ⌃⌥0 case now checks the inspector stays open when the reference closes over it, then that the key hides it; its comment says so. A new case checks the palette row reads Show Inspector over the reference and leaves the inspector open, and that the app's `toggle-inspector` command does the same.
