## 2026-11-30, Compact Variables inspector with paging and Focus (#1085)

Redesigned the Variables inspector across the web panel and the native Mac/iPad SwiftUI inspector to use compact single-line rows, inline 50-item collection paging, and Focus drill-in breadcrumbs.

### What changed

- **DAP capabilities & paging (`src/lib/variables.ts`, `src/lib/useVariables.ts`):** Added protocol 5.5 `supported_features: ['debugger']` detection, cached `debugInfo` capability probing (`paging`, `filter`, `sort`, `pureEvaluate`), `childVariablesPage()` (`start`/`count`), client-side slice fallback when older kernels ignore `count`, shrink-clamping on refresh, out-of-order page reply guards, and Focus drill-in mode with graceful return to Globals when a focused variable disappears.
- **Compact Web UI (`src/components/VariablesPanel.tsx`, `src/styles/app.css`):** Replaced the 3-column `<table>` (Name, Type, Value) with a compact single-line `role="treegrid"` row layout using WCAG AA-verified syntax tokens (`--accent-text`, `--editor-number`, `--meta-color`, `--text`), container count badges (`[5]`, `Map(5,000)`, `DF`), Map `→` separators, Copy Value, Copy Expression, and Focus row actions, inline pager rows, and Focus breadcrumb navigation with a pinned `25`/`50`/`100` footer pager.
- **Native Apple bridge & SwiftUI (`src/lib/native.ts`, `src/App.tsx`, `apple/Sources/Ganymede/PageState.swift`, `apple/Sources/Ganymede/Inspector.swift`, `apple/Sources/Ganymede/InspectorController.swift`):** Extended `PageState.Variables` backward-compatibly with optional pager/focus/tone/badge metadata, added `page-variable` and `focus-variable` commands, and updated the shared Mac/iPad `VariablesInspector` view in lockstep with the web panel.

### What was verified

- Contrast check caught `--ready` falling just below WCAG AA on `--window-bg` in Ganymede light (4.49) and Tahoe light (4.41), and `background: none` on `.inspector-crumb`; switched boolean/function tones to `--editor-number` and italic `--meta-color` and verified all 128 theme/scheme assertions pass in `src/styles/contrast.test.ts`.
- Added unit, hook, component, native-bridge, and Swift `PageState` / `InspectorController` tests covering paging, fallback slicing, stale-reply dropping, Focus drill-in, and legacy JSON decoding.
