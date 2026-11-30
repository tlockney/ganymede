## 2026-11-29, Inspector polish, Command Palette routing, and UI tests (#249)

Builds on the iPad right inspector shipped in #1006
(`docs/notes/2026-11-29-ipad-inspector.md`) with cross-platform native
Command Palette routing, fill-aware variable polling, Mac inspector polish,
and end-to-end Mac and iPad UI tests.

### What changed

- **Native Command Palette `toggle-variables` routing (`src/lib/native.ts`,
  `src/App.tsx`, `apple/Sources/Ganymede/WebView.swift`,
  `apple/Sources/Ganymede/Tabs/WorkspaceTabHost.swift`,
  `apple/Sources/Ganymede/ContentView.swift`,
  `apple/Sources/Ganymede/InspectorController.swift`):** Added
  `showNativeInspector` posting to `webkit.messageHandlers.inspector` on Mac
  and iPad (leaving browser and iPhone unchanged), toggling the native
  inspector on `.variables` (and restoring any conflicting fill layout)
  instead of opening a duplicate web `VariablesPanel`.
- **Pause variable polling while the inspector is hidden by fill-screen
  (`apple/Sources/Ganymede/InspectorController.swift`,
  `apple/Sources/Ganymede/ContentView.swift`):** Added
  `InspectorController.wantsVariables(showsNotebook:in:)` for Mac and
  `InspectorController.wantsVariables(in:)` for iPad so variable updates
  stop whenever the notebook or bottom panel fills the window/screen over
  the inspector and resume automatically on restore.
- **`⇧⌘↩` fills with Mac Inspector when focused
  (`apple/Sources/Ganymede/WindowLayout.swift`,
  `apple/Sources/Ganymede/Inspector.swift`,
  `apple/Sources/Ganymede/ContentView.swift`):** Added `InspectorFocus` /
  `inspectorHasKeyboard(in:)` (using a non-interactive `RegionMarker` with
  `bounds` fallback for off-screen windows) so `⇧⌘↩` fills the window with
  `.inspector` when keyboard focus sits inside the inspector and keeps
  inspector focus when filling.
- **Current-section highlight in Mac `OutlineNavigator`
  (`apple/Sources/Ganymede/NavigatorSidebar.swift`):** Highlighted
  `PageState.currentHeadingIndex` with accessible `IPadPalette` contrast and
  `.isSelected` / `"Current section"` accessibility metadata, matching iPad
  and iPhone.
- **Tests & docs (`src/lib/native.test.ts`, `src/App.test.tsx`,
  `apple/Tests/GanymedeTests/InspectorControllerTests.swift`,
  `apple/Tests/GanymedeTests/WindowLayoutTests.swift`,
  `apple/Tests/GanymedeTests/WorkspaceTabStoreTests.swift`,
  `apple/Tests/GanymedeTests/SidebarStyleTests.swift`,
  `apple/Tests/GanymedeUITests/IOSWorkspaceUITests.swift`,
  `apple/Tests/GanymedeUITests/MacPanelAndInspectorUITests.swift`,
  `docs/apps.md`):** Added Vitest, Swift unit, iPad Inspector XCUITest
  (Outline, Variables, fill-screen/restore, close), and Mac Inspector
  relaunch-persistence XCUITest coverage, and updated `docs/apps.md`.
