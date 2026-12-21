## 2026-12-12, Reference Insert: one undo step, a visible disabled reason (#1211)

The first slice of #1211, the web side. The native items (Insert from the
Mac reference window, the iPhone and a second iPad scene, hibernated iPad
tabs, and feedback when an insert is refused) are still open on #1211.

### One undo step

`insert('code', source)` used `NotebookActions.insertBelow`, which inserts
an empty cell, and then set the source. The notebooks are built with
`disableDocumentWideUndoRedo: true`, so the insert went to the notebook's
undo history and the source to the new cell's own: ⌘Z while editing the
inserted cell left it empty. The source now goes in with the cell
(`sharedModel.insertCell` with `source`), as `insertBelow` would place it:
below the active cell, active, selection cleared, command mode. One undo in
the notebook removes the cell, and the cell's own history starts empty.
Inserting an empty cell (Insert Code or Markdown Cell) still goes through
`insertBelow` and edit mode.

A first test, one notebook undo after the insert, passed before the change:
Yjs groups the two edits within its capture window, so the notebook history
was already one step. The test that fails without the change checks the
cell's own history (`canUndo()`).

### The disabled reason on touch

A disabled Insert button said why only in its `title`, which touch can't
show. Each Insert button now has a `.ref-example-hint` line, "Open a
TypeScript notebook to insert", beside it while it is disabled. It is
hidden on pointer devices (`@media (hover: hover)`), which keep the
tooltip, and the button names it with `aria-describedby` while disabled, so
screen readers hear the reason too.

### Review round 1

- **Scroll.** `insertBelow` ended in `handleState(..., true)`, which scrolls
  the new cell into view; the new path didn't. It now calls
  `notebook.scrollToItem(index, 'auto', 0)` after making the cell active.
- **Per-host reason.** The line always said "Open a TypeScript notebook to
  insert", which is wrong where there is no notebook to open: the iPhone,
  the Mac reference window and a second iPad scene's sheet (they pass no
  `insertTarget`). `setInsertEnabled(enabled, reason?)` now takes the reason
  (a non-empty string, else the default), applies it to the title and the
  line of existing and later buttons, and forgets it on the next call
  without one. `APIReferenceWebCoordinator` sets `insertUnavailable` when
  `configure` gets no target, and pushes
  `setInsertEnabled(false, "Insert isn't available here yet")`; the
  `WKUserScript` stub records the reason and hands it to each new bridge
  with the value. The Mac hides the line for
  pointers, so there it is the title tooltip.
- **e2e.** `e2e/reference-examples.spec.ts` fakes the app's
  `referenceExample` handler so Insert exists, then checks the line is in the
  DOM but hidden for a pointer and visible on touch. With the
  `@media (hover: hover)` rule deleted the pointer test fails (the line is
  visible); it passes with the rule.

### Review round 2

- **Reason hops tested.** A macOS live-page test in `APIReferenceTests.swift`
  (`testInsertUnavailableReasonReachesTheBridgeThroughThePushAndTheStub`)
  configures a coordinator with no `insertTarget` and records each bridge
  call as `[value, reason]`: the first bridge, a live push and a replaced
  bridge must all get the reason, and a later enable drops it. A
  boolean-only push or a stub that drops `pending.reason` records
  `[false, null]` and fails it (not run here: no Swift toolchain in the
  cloud; CI compiles it).
- **WebKit proof of the hint.** The touch/pointer check of the hint line
  runs in WebKit as well. WebKit e2e run: see the PR body.

### Tests

- `NotebookPane.test.tsx`: `undoes an inserted snippet in one step (#1211)`
  fails without the change (`canUndo()` was true).
- `reference.test.ts`: `shows why Insert is disabled as text a touch user
can see (#1211)` covers the line, its `hidden` state and
  `aria-describedby` across enable and disable.
- `NotebookPane.test.tsx`: the same test asserts the new cell is active and
  `scrollToItem(1, 'auto', 0)` was called.
- `reference.test.ts`: `shows the host-given reason...` covers the default,
  a custom reason on existing and later buttons, and the default returning
  after re-enabling.
- `APIReferenceTests.swift`: the unavailable reason is set from a missing
  `insertTarget` and `insertEnabledCall` builds the script (not run here:
  no Swift toolchain in the cloud; CI compiles it).
- `reference-examples.spec.ts`: the pointer and touch checks above.
