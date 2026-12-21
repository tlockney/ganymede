## 2026-11-29, iPad inspector (#276)

- Added the iPad right inspector with **Outline** and **Variables** tabs,
  matching how the Mac inspector shipped (#249 / #311) while leaving the
  built-in Agent tab for #123.
- **Shared cross-platform core (`InspectorController.swift`, `Inspector.swift`):**
  moved `VariablesInspector` and `VariableRow` outside `#if os(macOS)` so Mac
  and iPad share the same variables formatting, status copy
  (`InspectorController.variablesMessage(for:)`), width clamping
  (`InspectorController.clamp(_:available:)`), and `toggle-variable` expansion
  behavior, with touch-friendly chevron hit targets and plain list styling on
  iOS. Added `VariablesInspectionSync` to keep single-page iPad scenes in step
  with `inspect-variables on`/`off` across tab switches, notebook closes,
  place switches, and page reloads without duplicate sends.
- **Adaptive column vs sheet presentation (`Touch/IPadLayout.swift`, `Touch/IPadInspector.swift`):**
  `IPadInspectorLayout.mode(size:availableWidth:horizontalWidthClass:)` picks a
  resizable trailing column (`IPadInspectorColumn`) in regular-width landscape
  when the detail area has at least `580pt` (`notebookRoom + minWidth`), and a
  detented sheet (`IPadInspectorSheet`, `.presentationDetents([.medium, .large])`)
  in portrait, compact Split View / Slide Over, or narrower windows. Rotating
  between landscape and portrait preserves visibility and selected tab without
  ever presenting column and sheet simultaneously (`shouldHideOnSheetDismiss`
  ignores programmatic sheet dismissal on rotation or notebook close).
- **Fill-screen coordination (`IPadWorkspaceLayout` in `Touch/IPadLayout.swift`, `ContentView.swift`):**
  replaced the separate `mainFills` / `panelFills` booleans with one
  `IPadWorkspaceLayout` state machine covering `.notebook`, `.panel`, and
  `.inspector` fill modes. Filling the inspector column hides the sidebar,
  notebook (kept alive behind a `ZStack` so `WKWebView` does not reflow to
  zero width), and bottom panel; restoring, switching to sheet mode, closing
  the inspector, or closing the notebook clears fill state cleanly.
- **Toolbar & keyboard commands (`Touch/IPadToolbar.swift`, `IPadChrome.swift`):**
  added the `sidebar.trailing` inspector toggle (`inspector-toggle`) to the
  iPad notebook toolbar (hidden when no notebook is open), `View › Show/Hide
Inspector` (`⌥⌘0`), and `View › Fill Screen` / `Restore Layout` (leaving
  `⇧⌘↩` on `Cell › Run All Cells` on iPadOS). iPhone stays untouched.
- Added unit tests in `IPadChromeTests` and `InspectorControllerTests` covering
  mode boundaries, sheet dismiss guards, mutual exclusion, fill-screen
  transitions, width clamping, variable status copy, and `inspect-variables`
  lifecycle/reload synchronization, verified on both macOS and iOS Simulator.
