## 2026-11-30, Variables inspector filter/sort toolbar, function toggle, and read-only expression bar (#1087)

Completed Phase 3 of the Variables inspector redesign across the Web React panel and the native Mac/iPad SwiftUI inspector, adding filter/sort controls, a sticky hide-functions (`ƒ`) toggle, and a capability-gated read-only expression bar with pinned watch expressions.

### What changed

- **Filtering, sorting & sticky function hiding (`src/lib/variables.ts`, `src/lib/useVariables.ts`):**
  - Added a persistent `ganymede-ui:variables-hide-functions` preference (defaulting to hidden) with cross-tab `storage` event synchronization and safe private-mode fallback.
  - Added root-level filtering (name/type/value) and sorting (`Name A–Z`, `Name Z–A`, `Type`, `Size`), plus focused-collection filtering & sorting: debounced (150 ms) kernel-side `query`/`sortBy`/`sortDir` when the kernel advertises `filter`/`sort`, preserving query/sort across page transitions and restoring unfiltered entries when leaving Focus; honest client-side fallback with a status indicator when the kernel lacks server-side filter/sort.
- **Read-only expression bar & pinned watches (`src/lib/variables.ts`, `src/lib/useVariables.ts`):**
  - Added `evaluateReadOnly()` over DAP `evaluate` (`context: 'watch'`, `readOnly: true`) gated strictly on `capabilities.pureEvaluate`, plus `describeEvalError()` surfacing V8 `throwOnSideEffect` rewrite hints (`Array.from` → `[...iterable]`, `.sort()` → `.toSorted()`, `Object.fromEntries` → `[...entries]`, `.toLowerCase()`/`.split()` note).
  - Unified ephemeral results (`\u0001eval`) and pinned watch trees (`\u0001pin:<id>`) on `VariableNode` so `toggle` and `setPage` expand and page them identically to notebook variables, while preventing synthetic paths from entering Focus breadcrumbs.
  - Auto-re-evaluates pinned watches on kernel idle refresh, preserving expanded pinned containers and reconciling live unpins/additions made while a refresh is in flight.
- **Web React & Native Apple SwiftUI parity (`src/components/VariablesPanel.tsx`, `src/styles/app.css`, `src/lib/native.ts`, `src/App.tsx`, `apple/Sources/Ganymede/AppTheme.swift`, `apple/Sources/Ganymede/PageState.swift`, `apple/Sources/Ganymede/Inspector.swift`, `apple/Sources/Ganymede/InspectorController.swift`):**
  - Extended `PageState.Variables` backward-compatibly with optional `query`, `evalResult`, `pinned`, and `Pager.unfilteredTotal` fields, and added `query-variables`, `eval-variable`, `dismiss-eval-variable`, `pin-variable`, and `unpin-variable` commands.
  - Added matching filter/sort/hide-functions toolbars, Pinned sections, and capability-gated read-only expression bars with `↑`/`↓` history and `Esc` dismiss in both Web React and Mac/iPad SwiftUI using WCAG AA theme tokens.

### What was verified

- Added unit, hook, component, native-bridge, WCAG AA contrast (`src/styles/contrast.test.ts` across all 4 built-in themes in light and dark modes), and Swift `PageState` / `InspectorController` tests covering cross-tab storage sync, server-side vs client-fallback filter/sort, read-only evaluation gating, V8 rewrite hints, stale-eval dropping, and pinned watch concurrency.
