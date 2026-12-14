## 2026-12-13, Insert from the iPhone's API Reference (#1211)

The third slice of #1211. The iPhone's reference screens (#1185) had no
Insert target, so Insert stayed disabled there with "Insert isn't available
here yet".

The `.reference` screen now gives `APIReferenceView` the iPhone's notebook
page as its target: `pageModel`, the page the list's notebook screen shows
(kept running in `phonePage` while the list or a reference covers it), when
its state `takesReferenceExample` (cells editable, TypeScript kernel). So
the target is the notebook the list last opened, if any. After the insert,
`phonePathAfterReferenceInsert(_:)` shows it: a path with the notebook
screen drops the screens above it, and a reference opened from the list
(no notebook screen in the path) pushes the notebook.

### Tests

- `APIReferenceTests.testPhoneInsertShowsTheNotebook`: the path helper for a
  reference over the notebook, over the index, from the list, and empty.
- `APIReferenceTests.testPhoneReferenceWiresInsertToItsNotebook`: the
  `.reference` screen passes the target and the path step.

- `IOSReferenceTabUITests.testPhoneInsertFromTheListsReferenceLandsInTheParkedNotebook`
  (iPhone): a notebook opened from the list and left parked behind it takes
  the Insert from the list's reference, and the notebook screen comes back
  with one more cell holding the example's code.
- `IOSReferenceTabUITests.testPhoneInsertFromAReferenceOverTheNotebookReturnsToIt`
  (iPhone): the same from a reference pushed over the open notebook through
  Settings › Help.

The iOS tests run in CI; the helper and the wiring check also run in the
macOS test target, which compiles `PhoneChromeState.swift`.
