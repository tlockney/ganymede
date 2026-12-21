## 2026-12-13, Insert from the Mac's API Reference window (#1211)

The second slice of #1211. The Mac's dedicated API Reference window (Help ›
API Reference with no notebook window open, which stays open after one
does) had no Insert target, so Insert stayed disabled there.

`APIReferenceWindow` now passes `APIReferenceView` an insert target from
`WorkspaceTabs.referenceWindowInsertion()`: the notebook windows front to
back (`allControllers`, ordered by `NSApp.orderedWindows`), the first whose
`referenceInsertTarget()` finds a TypeScript notebook that can take one. A
front window with only a Python notebook therefore doesn't leave Insert
disabled while a window behind it has a TypeScript notebook. After the
insert, `showReferenceWindowInsertion()` selects that notebook's tab and
brings its window to the front.

The target is read from the registry's `revision`, so the window's view
re-evaluates when notebook windows open or close; the notebooks' own state
is `@Observable`, so a tab's kernel or journal change does too. A change of
window order alone doesn't re-render it, but the target is resolved again
when Insert runs.

### Tests

- `WorkspaceTabStoreTests.testReferenceWindowInsertGoesToTheFrontmostWindowWithATypeScriptNotebook`:
  `firstReferenceInsertTarget(in:)` skips a folder window and a Python
  notebook, takes the first TypeScript one in order, and is nil with none.
- `APIReferenceTests.testReferenceExampleWiringReachesTheCoordinator` checks
  that `APIReferenceWindow` hands the window's target and its show step to
  `APIReferenceView`.
- `MacWorkspaceUITests.testReferenceWindowInsertGoesToANotebookWindowOpenedAfterIt`
  (macOS UI): the reference window opens alone with Insert disabled; a
  notebook window opened after it, with its notebook tab covered by a text
  file, enables Insert, which brings that window to the front on the
  notebook tab with the example's cell added.
- `MacWorkspaceUITests.testReferenceWindowInsertGoesToTheFrontNotebookWindow`
  (macOS UI): with two notebook windows, Insert goes to whichever is in
  front.
