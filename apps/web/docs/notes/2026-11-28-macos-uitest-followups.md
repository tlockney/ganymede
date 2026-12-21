## 2026-11-28, macOS XCUITest hidden KernelLogView and toolbar overflow within 1024px CI displays (#919)

Fixed the final macOS `GanymedeUITests` issues observed in matrix run #46241097438:

- **Hidden `BottomPanel` AX suppression (`apple/Sources/Ganymede/BottomPanel.swift`):** Mounted `KernelLogView` only when `shown && kernelLog` and omitted the `"bottom-panel"` accessibility identifier when `!shown`, eliminating the 16pt `"No log lines yet."` placeholder node emitted when the panel starts collapsed.
- **Toolbar overflow avoidance inside 1000x700 windows (`UITestCase.swift`, `MacWorkspaceUITests.swift`, `MacPanelAndInspectorUITests.swift`, `MacRemoteAndIntegrationUITests.swift`):** Added `setSidebarVisible(_:)` so macOS tests running inside the `1024x768` CI VM display collapse the sidebar while clicking trailing toolbar controls (`share-menu`, `inspector-toggle`, `run-button`), keeping every toolbar item out of `more toolbar items` while preserving full sidebar navigation coverage, and matched both `label` and `value` on machine-link refusal sheet static text predicates.
