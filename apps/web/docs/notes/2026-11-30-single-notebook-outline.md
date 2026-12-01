## 2026-11-30, Consolidate notebook outline into left sidebar Find tab (#1073)

- Removed duplicate notebook outline views across Mac and iPad so the single
  left-sidebar **Find** tab (outline when the query is empty, notebook +
  folder search when typed) is the sole outline surface alongside a notebook:
  - **Right Inspector (`InspectorController.swift`, `Inspector.swift`,
    `Touch/IPadInspector.swift`, `ContentView.swift`, `src/lib/native.ts`):**
    removed `.outline` from `InspectorTab` (defaulting to `.variables`,
    migrating any stored `"outline"` tab selection cleanly to `.variables` via
    `InspectorTab.restored(from:)`, and replacing the segmented picker with a
    `"Variables"` header until the built-in agent panel joins in `#123`).
    Opening the inspector now immediately displays and polls Variables.
  - **iPad Left Sidebar (`NavigatorTab.swift`, `IPadChrome.swift`,
    `Touch/IPadSidebarChrome.swift`, `Touch/IPadLayout.swift`):** removed the
    pinned bottom `IPadSidebarOutlineCard` (`showsInlineOutline` /
    `inlineOutlineHeader`) and unified iPad's separate Search and Outline tabs
    into the same **Find** tab as Mac
    (`[.files, .find, .running, .recents?, .journals]`), with `find-in-notebook`
    cell search + mounted/machine folder search
    (`FindLayout.resultsPresentation`), stored `.search`/`.outline` migration
    via `NavigatorTab.shown`, and scene-level `⌘4` / `⌘⇧F` shortcuts (hoisted to
    `iPadRoot` via `IPadSidebarAction` + `IPadFindFocusState` so they fire even
    when the sidebar column is collapsed, and lifecycle sync extracted into
    `IPadFindSync`). iPhone keeps its bottom-bar `PhoneOutlineSheet` as its only
    outline.
  - Updated Vitest, XCTest, XCUITest suites, `docs/apps.md`, and `README.md`.
