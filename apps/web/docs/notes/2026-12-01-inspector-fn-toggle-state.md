## 2026-12-01, Variables inspector `ƒ` toggle active state (#1102)

Inverted the visual highlight and accessibility pressed/selected state of the Variables inspector toolbar's `ƒ` toggle button across Web React and native Mac/iPad SwiftUI so it is highlighted when top-level functions are shown and unhighlighted when functions are hidden (default).

### What changed

- **Web React (`src/components/VariablesPanel.tsx`):** Switched `.inspector-fn-toggle.is-active` and `aria-pressed` to track `showFunctions` (`!query.hideFunctions`), keeping `title` action-oriented (`Show functions` / `Show functions (N hidden)` when off, `Hide functions` when on) and `aria-label` unambiguous with `aria-pressed`.
- **Native Apple SwiftUI (`apple/Sources/Ganymede/InspectorController.swift`, `apple/Sources/Ganymede/Inspector.swift`):** Extracted `FunctionsTogglePresentation` and `InspectorController.functionsTogglePresentation(hideFunctions:hiddenCount:)` and drove the `ƒ` button's highlight (`accentFill`/`onAccent` + `.semibold`), `.help`, `.accessibilityLabel`, `.accessibilityValue` (`"Shown"`/`"Hidden"`), and `.isSelected` trait from `!hideFunctions`.
- **Docs (`docs/apps.md`):** Clarified the toolbar control description as a sticky `ƒ` functions toggle (off by default).

### What was verified

- Updated `src/components/VariablesPanel.test.tsx` to assert inactive/unpressed state when functions are hidden, active/pressed state when shown, and round-trip toggling back to hidden.
- Added `InspectorControllerTests.testFunctionsTogglePresentationHighlightsWhenShown()` in `apple/Tests/GanymedeTests/InspectorControllerTests.swift`.
- Ran `npm run format`, `npm run check`, Vitest (`VariablesPanel.test.tsx`, `contrast.test.ts`), and `npm run build`.
