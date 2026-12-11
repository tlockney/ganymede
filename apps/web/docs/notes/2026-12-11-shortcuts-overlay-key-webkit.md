## 2026-12-11, shortcuts overlay key in the macOS WebKit e2e run (#1256)

Two tests in `e2e/shortcuts.spec.ts` pressed `Control+Alt+/` for the
shortcuts overlay. Its binding is `Accel Alt /`, and Accel is ⌘ on a Mac,
so on the nightly WebKit run (a macOS runner) the press was ⌃⌥/, which no
command has, and the overlay never opened. PR CI's Chromium run is on
Linux, where Accel is Ctrl, so it passed there. The app was right; the
tests now press `ControlOrMeta+Alt+/`, as the other Accel tests do.

Checked in the container with Playwright WebKit and `navigator.platform`
set to `MacIntel` (Lumino reads it for Accel): `Control+Alt+/` doesn't
open the overlay, `Meta+Alt+/` does. The only other `Control+Alt` press in
`e2e/` is `reference-browser.spec.ts`'s ⌃⌥0, for the `Ctrl Alt 0`
inspector binding, which stays Ctrl on a Mac.
