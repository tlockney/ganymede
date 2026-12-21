## 2026-11-29, Apple Help > API Reference and Settings offline viewer (#423)

Wired the bundled offline cell API reference (`reference.html`, added in
[#1010](https://github.com/tlockney/ganymede-ui/pull/1010)) into the Mac, iPad
and iPhone apps:

- **`apple/Sources/Ganymede/APIReference.swift`**: Added `APIReferenceResources`,
  `APIReferenceSchemeHandler` (`ganymede-reference://app/reference.html`,
  enforcing `GET`/`HEAD` and returning HTTP `405` otherwise),
  `APIReferenceWebCoordinator` (with safe bundled-URL recovery and deferred iOS
  background-termination reload on foreground), `IOSSheetCoordinator`,
  `APIReferenceView`, macOS `APIReferenceWindow` / `APIReferenceCommand`, and
  iOS `APIReferenceScreen` / `APIReferenceSheet` / `apiReferencePresenter()`.
  Serving `web/` directly from `Bundle.main` via `WKURLSchemeHandler` (matching
  Quick Look's `PreviewResources` containment) means the reference opens
  completely offline without needing a running local or remote server, never
  shares origin or cookies with `127.0.0.1`, keeps in-page `/reference.html`
  navigations inside the web view, opens clicked `http`/`https`/`mailto` links
  in the system browser (handling both `decidePolicyFor` and `target="_blank"`
  via `createWebViewWith`), and cancels unsafe schemes (`javascript:`, `file:`,
  `data:`, `ganymede:`), subframes, and other bundled HTML pages (`index.html`,
  `kernel.html`).
- **Theme and appearance sync (`src/lib/reference.ts`, `src/styles/reference.css`)**:
  Connected `installReferenceTheme` to the curated themes and Light/Dark
  appearance bridge (`window.ganymedeTheme` / `window.ganymedeSetTheme` from
  #856/#1003, plus browser `localStorage['ganymede-ui:theme']`) alongside the
  existing `?theme=` and `ganymede-theme` event paths so live theme and
  appearance changes apply immediately to open API Reference windows and sheets.
- **Mac, iPad and iPhone menus & Settings**:
  - macOS [`GanymedeApp.swift`](../../apple/Sources/Ganymede/GanymedeApp.swift):
    Added **Help › API Reference** opening a single-instance `"API Reference"`
    `Window` scene (placed before the final `WindowGroup` so `.saveItem` stays
    authoritative) that works even when no notebook window is open.
  - iPad [`IPadChrome.swift`](../../apple/Sources/Ganymede/IPadChrome.swift),
    [`ContentView.swift`](../../apple/Sources/Ganymede/ContentView.swift),
    [`FocusedModels.swift`](../../apple/Sources/Ganymede/FocusedModels.swift):
    Added **Help › API Reference** to the iPadOS menu bar opening a page-sized
    sheet (`APIReferenceSheet`) from notebook, terminal, and editor scenes.
  - iPad & iPhone
    [`SettingsScreen.swift`](../../apple/Sources/Ganymede/SettingsScreen.swift):
    Added **Settings › Help › API Reference** pushing `APIReferenceScreen`
    in-app with an inline title and **Done** button.
- **Bundle check, tests & docs**: Updated
  [`apple/scripts/check-app-bundle.sh`](../../apple/scripts/check-app-bundle.sh)
  to assert `reference.html` (and `index.html`) in both macOS and iOS app
  bundles and wired it into the `ios-app` job in
  [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) and
  [`apple/scripts/release-ios.sh`](../../apple/scripts/release-ios.sh), added
  [`apple/Tests/GanymedeTests/APIReferenceTests.swift`](../../apple/Tests/GanymedeTests/APIReferenceTests.swift)
  (including path-containment fixtures, scheme-handler `GET`/`HEAD`/`405`
  checks, coordinator navigation/termination tests, `IOSSheetCoordinator` state
  transitions, and a live offline macOS `WKWebView` test verifying rendering and
  live `ThemeStore` updates), extended
  [`src/lib/reference.test.ts`](../../src/lib/reference.test.ts), and added
  `**Unreleased.**` notes in [`docs/apps.md`](../apps.md).
