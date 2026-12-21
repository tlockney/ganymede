## 2026-11-29, UI theming (#856)

Added curated UI theming and an orthogonal Light/Dark/System appearance
override across the web UI and the native macOS, iPadOS, and iOS apps.

### What changed

- **`public/themes/catalog.json`**: Added a declarative shared theme catalog
  (`version: 1`, `defaultTheme: "ganymede"`) mirroring
  `public/fonts/catalog.json`, with four curated themes — **Ganymede** (exact
  `#845` palette values for pixel-identical defaults), **Tahoe** (Apple-native
  neutral paper/slate with indigo accents), **Solarized** (warm cream / deep
  teal), and **Nord** (arctic frost / polar night) — each defining verified
  `light` and `dark` variants for both `page` CSS tokens and native Apple
  `chrome` tokens. Vite copies `public/themes/catalog.json` into `dist/themes/`
  so `apple/scripts/bootstrap.sh` bundles it at `web/themes/catalog.json`.
- **Web CSS hygiene & forced Light/Dark (`src/styles/app.css`,
  `src/styles/jupyter.css`)**: Tokenized remaining hardcoded colors
  (`--on-warning`, `--shadow-notice`, `--backdrop-glow-1`, `--backdrop-glow-2`,
  `--editor-number`, and `--prompt-color: var(--meta-color)`). Added explicit
  `:root[data-scheme='light']` and `:root[data-scheme='dark']` rules while
  preserving `@media (prefers-color-scheme: dark) { :root:not([data-scheme]) }`
  for zero-JS / Quick Look fallback.
- **Web theme engine & Settings UI (`src/lib/app-theme.ts`,
  `src/lib/useColorScheme.ts`, `src/lib/output-frames.ts`,
  `src/components/ThemeSection.tsx`, `src/components/SettingsSheet.tsx`,
  `src/main.tsx`)**: Added `startTheme()` beside `startCodeFont()` to apply
  tokens synchronously from `window.ganymedeTheme` (native app bridge) or
  `localStorage` (`ganymede-ui:theme`), update `<meta name="theme-color">`,
  drive `useColorScheme()` / JupyterLab CSS variables on forced Light/Dark,
  and trigger both SVG output recoloring and live theme updates inside existing
  sandboxed HTML/JS output iframes when either `data-theme` or `data-scheme`
  changes. Added `ThemeSection` in `SettingsSheet` with live preview and
  Cancel/Escape rollback when the browser owns the setting.
- **Apple native chrome theming (`apple/Sources/Ganymede/AppTheme.swift` and
  migrated macOS/iPad/iPhone views)**: Added `@Observable @MainActor
ThemeStore`, `ThemeColor` (`ShapeStyle`), `NotebookSurfaceTracker`,
  `ThemeSettings` (in Mac `Settings › Appearance` and iOS `Settings ›
Appearance`), `WKWebView` JS bridge scripts (`window.ganymedeTheme` /
  `window.ganymedeSetTheme`), and `NSApp.appearance` / `UIWindow` appearance
  overrides yielding to `UITestHarness.preferredColorScheme`. Migrated all
  static colorset lookups across macOS, iPad, and iPhone chrome (`SidebarStyle`,
  `WorkspaceTabStrip`, `TabOverviewOverlay`, `WorkspaceTabHost`,
  `TabDragCoordinator`, `ContentView`, `StatusBar`, `NativeChrome`,
  `NavigatorSidebar`, `RunMenu`, `MachineWindow`, `AppUpdater`, `IPadChrome`,
  `IPadLayout`, `IPadToolbar`, `IPadSidebarChrome`, `IPadTabStrip`,
  `PhoneChromeState`, `PhoneHeader`, `PhoneBottomBar`, `PhoneOutlineSheet`)
  while keeping `Assets.xcassets/*.colorset` intact as compile-time fallbacks
  matching `catalog.json["ganymede"]`.
- **Tests & Docs**: Parameterized `src/styles/contrast.test.ts` (including
  `Assets.xcassets` parity) and all four native Swift contrast suites
  (`SidebarStyleTests`, `StatusBarTests`, `IPadChromeTests`,
  `PhoneChromeTests`) across every catalog theme × Light and Dark; added
  `src/lib/app-theme.test.ts`, `e2e/theme.spec.ts`, and
  `apple/Tests/GanymedeTests/AppThemeTests.swift`; documented the feature in
  [README.md](../../README.md) and [docs/apps.md](../apps.md).

### Follow-ups (deferred, tracked on #856)

The following items remain open on `#856` (PR #1003 uses `Refs #856` rather
than closing it):

- **iCloud KVS / cross-device sync**: Theme and appearance are persisted
  locally (`localStorage` on web, `UserDefaults` on Apple devices) for now;
  syncing across Apple devices via `NSUbiquitousKeyValueStore` can layer cleanly
  onto `ThemeStore`.
- **Custom JSON theme import**: The declarative `public/themes/catalog.json`
  schema is structured for future user-supplied JSON themes with automatic
  WCAG contrast validation on import.
