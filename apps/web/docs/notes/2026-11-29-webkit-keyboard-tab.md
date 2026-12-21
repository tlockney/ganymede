## 2026-11-29, macOS WebKit keyboard Tab traversal in E2E helpers (#920)

Fixed the two `webkit-desktop` failures in the nightly `WebKit e2e` workflow
(`e2e-webkit.yml`, run `46246875016` on `macos-latest`):

- `[webkit-desktop] › e2e/connect-sheet-keyboard.spec.ts:11:1`
- `[webkit-desktop] › e2e/first-open.spec.ts:32:3`

Both timed out inside `tabTo()` ([`e2e/helpers.ts`](../../e2e/helpers.ts))
waiting for `<button type="button">Try a Notebook</button>` to take focus.

- **Root cause:** On macOS, WebKit follows the system Full Keyboard Access
  setting (`AppleKeyboardUIMode`). With the default setting off (as on GitHub
  Actions `macos-latest`), plain `Tab` skips `<button>` elements and focuses
  only text inputs and explicit non-form `[tabindex="0"]` elements (which is
  why [`e2e/journal.spec.ts`](../../e2e/journal.spec.ts)'s `tabTo(page, first)`
  on `.jp-Cell` passed), while Option+Tab (`Alt+Tab`) focuses all controls.
  Conversely, on a Mac with System Settings → Keyboard → Keyboard Navigation
  enabled (the environment where `#918` and `#927` ran locally), `Alt+Tab`
  inverts the setting and skips `<button>` elements while plain `Tab` focuses
  them.
- **Fix ([`e2e/helpers.ts`](../../e2e/helpers.ts),
  [`e2e/connect-sheet-keyboard.spec.ts`](../../e2e/connect-sheet-keyboard.spec.ts)):**
  Added `tabKeysFor(browserName, platform)` and updated `tabTo()` to try
  `['Tab', 'Alt+Tab']` on macOS WebKit (and `['Tab']` everywhere else, leaving
  Chromium and Linux WebKit unchanged) and return the key that reached the
  target. Trying plain `Tab` first keeps `.jp-Cell` in `journal.spec.ts` fast
  (1 press on CI rather than walking all sidebar/toolbar buttons) and keeps
  local Macs with Keyboard Navigation enabled on plain `Tab`, while falling
  back to `Alt+Tab` when macOS WebKit skips `<button>` elements.
  `connect-sheet-keyboard.spec.ts` reuses the key returned by `tabTo()` to step
  across the start screen's `<button>` actions (`Try a Notebook` →
  `Open a Notebook…` → `Connect to a Server…`), while keeping plain `Tab` and
  `Shift+Tab` inside `ConnectSheet`, where
  [`useModalFocus`](../../src/lib/modal-focus.ts)'s `containTab` traps and
  moves focus itself. Before starting the fallback `'Alt+Tab'` pass, `tabTo()`
  blurs `document.activeElement` (when not `document.body`) so a later input
  focused during the plain `Tab` pass does not strand the fallback pass
  mid-document.
- **Unit tests ([`e2e/helpers.test.ts`](../../e2e/helpers.test.ts),
  [`vitest.config.ts`](../../vitest.config.ts),
  [`playwright.config.ts`](../../playwright.config.ts)):** Added Vitest unit
  tests for `tabKeysFor()` and `tabTo()` (platform/browser selection, pass-1
  plain `Tab`, macOS WebKit `Alt+Tab` fallback, `[tabindex="0"]` pass-1 fast
  path, pre-fallback focus reset from a later `<input>`, and clean failure on
  unreachable targets), included `e2e/**/*.test.ts` in Vitest, and scoped
  Playwright `testMatch` to `**/*.spec.ts`.
