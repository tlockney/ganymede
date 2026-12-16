## 2026-12-15, Windows keyboard-layout job (#1390)

A spike for #1302's Windows keyboard-layout line: `.github/workflows/windows-keyboard-layouts.yml` runs weekly and by hand on `windows-latest`, never on a pull request.

- `e2e/windows-keys.windows.ts` opens a notebook on the in-browser kernel (no server) in headed real Chrome, then for each layout asks the window to switch (`scripts/win-input.ps1`: `LoadKeyboardLayout`, then `WM_INPUTLANGCHANGEREQUEST`, checked with `GetKeyboardLayout`) and sends scan-code strokes with `SendInput`.
- Russian: left Ctrl+Alt+S toggles the sidebar and Ctrl+Alt+0 the inspector, both ways. Greek: Ctrl+Alt+S toggles the sidebar, but the first run showed Ctrl+Alt+0 reaches Chrome as `°` with AltGraph and `ctrlKey` false (Windows treats left Ctrl+Alt as AltGr, and Greek has `°` on AltGr+0), so the inspector stays closed and the test asserts that; follow-up #1411. German: AltGr+0 (right Alt, extended scan code) types `}` in a cell and leaves the inspector closed.
- A capture-phase listener records each key's `key`, `code` and `getModifierState('AltGraph')`; the job uploads it as `key-events.json` with screenshots.
- `playwright.windows.config.ts` runs it (`npm run e2e:windows`). The test file isn't a `*.spec.ts`, so the Linux `npm run e2e` never matches it.
- The branch ran it through a temporary push trigger (green: Russian, Greek, German as above); the trigger came out before merge.
- #1302's Windows line now points at this job and its first green run (run 49625134812); nothing by hand is left there.
