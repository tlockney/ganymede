## 2026-12-01, Expanded full-window variable modal viewer (#1105)

## Problem

Narrow inspector sidebars (on Web, Mac, and iPad) work well for scanning top-level variables and quick drill-in, but large collections, deeply nested objects, tabular DataResources, rich HTML/image values, and long string/JSON payloads need full-window width, wider paging, sortable tabular inspection, and a dedicated raw/rich reader without disturbing the sidebar's focus or scroll state.

## What changed

1. **Rich inspection & modal view helpers (`src/lib/variables.ts`)**
   - Added `MODAL_DEFAULT_PAGE_SIZE = 100`, `MODAL_PAGE_SIZES = [50, 100, 250]`, `DATA_RESOURCE_MIME`, `richInspectVariable()`, `defaultModalView()`, `modalViewAvailability()`, and `extractRichContent()`.
   - `extractRichContent()` extracts `application/vnd.dataresource+json` tables, `text/html`, strict base64 `image/png`/`image/jpeg`, pretty-printed `application/json`, `text/plain`, and raw string fallback.
   - Kept `variables.ts` free of runtime `@lumino/widgets` imports (`import type { TableResource }`) so core variable helpers remain lightweight and independent of Lumino drag/drop globals.

2. **Independent modal state machine (`src/lib/useVariableModal.ts`)**
   - Manages its own drill-in `trail`, adaptive `view` (`table` / `tree` / `raw`), `100`-item default paging (`50`/`100`/`250`), debounced server-side filter/sort with client-page fallback, `cycleColumnSort()`, inline Tree branch expansion & paging, lazy `richInspectVariables` loading, and live `refresh()`.
   - On open (when `capabilities.pureEvaluate` is supported), acquires an isolated eval-group reference via `evaluateReadOnly` so subsequent sidebar `inspectVariables` refreshes (`#inspectorGroup` cleanup in `cdp-kernel`) cannot invalidate the modal's active reference, and self-heals evicted references during `loadPage` whether the kernel returns `cdp-kernel`'s empty `{ variables: [] }` reply (omitting `total`/`totalMatched`) or rejects the request.
   - Guards all async replies (page, tree branch, rich bundle, refresh) with monotonic sequence counters so stale responses from earlier targets or pages are discarded.

3. **Full-window `VariableModal` component & styling (`src/components/VariableModal.tsx`, `src/styles/app.css`)**
   - Uses the shared `.expanded-view` full-window dialog shell (`role="dialog"`, `aria-modal="true"`, `useModalFocus`, `Escape` dismissal respecting higher `.sheet-backdrop` / `.popup-menu-backdrop` layers).
   - **Table view:** lazily mounts `RenderedTable` for DataResource tables, or renders a sortable `Key`/`Index`/`Name` | `Type` | `Value` | `Actions` table with double-click / button drill-in and Copy actions.
   - **Tree view:** full-width expandable `role="treegrid"` with inline child pagers and drill-in.
   - **Raw view:** renders trusted HTML inside sandboxed `renderFrame`, sanitizes untrusted HTML through JupyterLab's `Sanitizer`, displays validated base64 images, and provides a Plain text / Rendered toggle, Wrap toggle, and Copy button.
   - All modal surfaces, value tones (resting and hover), view tabs, error stripe (`border-left: 2px solid var(--red)` on `var(--window-bg)`), and breadcrumb expand buttons are verified for WCAG AA contrast across all 4 themes × light/dark in `src/styles/contrast.test.ts`.

4. **Web & Native (Mac / iPad) entry points (`VariablesPanel.tsx`, `App.tsx`, `native.ts`, `Inspector.swift`, `IPadInspector.swift`)**
   - Added `⤢` ("Open in modal") actions on variable rows, focused-collection breadcrumbs, and expression result drawers, plus context-menu **"Open in Modal"** on Mac and iPad.
   - Wired `'expand-variable': 'arg'` in `PAGE_COMMANDS` and `App.tsx` supporting regular, nested, and synthetic (`\u0001eval` / `\u0001pin:*`) paths, failing closed on `trusted` (`shown?.trusted ?? false`) and auto-closing when switching notebooks or kernels.
   - On Mac and iPad, opening a modal automatically exits inspector fill (or dismisses the portrait sheet on iPad) so the WebView modal is immediately visible.
