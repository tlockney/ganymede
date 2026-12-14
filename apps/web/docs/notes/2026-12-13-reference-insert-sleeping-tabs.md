## 2026-12-13, Reference Insert into a sleeping iPad tab (#1211)

A slice of #1211. The iPad keeps a few notebook tabs' web views live
(`maxLiveWebViews`) and puts the others to sleep: `hibernate()` releases the
web view and calls `page.forgetPage()`, which resets the tab's page state.
Insert's target was the most recently focused tab whose live state
`takesReferenceExample`, so a sleeping tab was never a target: after a
memory warning, or with the reference tab selected at launch, Insert was
disabled or went to an older live notebook instead of the one used last.

### What changed

- `IPadPageTabState.takesReferenceExample` is the target test now: a live
  tab asks its page state, as before; a sleeping tab counts when its target
  is a notebook and its remembered kernel language (`cachedLanguage`, kept
  across hibernation and restore) is TypeScript
  (`PageState.isReferenceExampleLanguage`). `referenceInsertTarget()` picks
  the most recently focused of these.
- The order of a sleeping tab's insert. Insert queues `insert-snippet` on
  the target's page and then selects its tab, which wakes it.
  `PageModel.run` waits only for the page to be `ready`, which means
  connected to a backend: a waking tab is connected before its notebook has
  loaded, and the page's `insert-snippet` refuses with no notebook. The
  reference now uses `PageModel.runWhenNotebookOpens`, which runs at once
  when the page shows a notebook and otherwise holds the command until a
  state with a notebook arrives. `forgetPage()` drops what it holds.
- A woken page posts its first ready state with `path` already set while
  the notebook is still opening, so `hasNotebook` alone flushed the insert
  too early and the page refused it (the UI Tests failure). The page state
  carries `notebookOpen` now, and `runWhenNotebookOpens` waits for
  `PageState.notebookHasOpened`. It waits for that one open only: a woken
  notebook that opens as the journal or read-only (#839) drops the held
  command, so it can't land unseen after a later Open as Notebook.
- The page's `insert-snippet` waits for the notebook's room to be live
  (`NotebookController.untilEditable`, up to `EDITABLE_WAIT_MS`, 10 s)
  rather than refuse at once: a woken page's room can still be syncing, or
  reconnecting, when its notebook has opened. After the limit it answers
  false, as it does at once in the journal or read-only.
- A sleeping tab whose notebook was left in the journal or read-only is not
  an Insert target: `IPadPageTabState.cachedEditsCells` keeps what the
  notebook last showed across hibernation, as a notebook reopens in the
  view it was left in.
- `--uitest-max-live-webviews N` lets a UI test put a tab to sleep by
  opening one more.

### Tests

- `PageModelTests`: a notebook command waits past `ready` until a notebook
  opens, runs at once when one is open, and is dropped by `forgetPage()`.
- `IPadTabStoreTests.testReferenceInsertTargetCountsSleepingTypeScriptNotebooks`:
  a sleeping TypeScript notebook focused last is the target over an older
  live one; a sleeping Python notebook or a sleeping tab without a notebook
  is not.
- `APIReferenceTests.testConfiguredInsertRunsInsertSnippetOnTheTargetsPage`
  now gives its page an open notebook.
- `UITestHarnessTests` covers the new argument.
- `IOSReferenceTabUITests.testIPadInsertWakesASleepingNotebookAndLandsOnceItOpens`
  (iPad, run by the UI Tests workflow): with one live web view, a CSV tab
  puts the notebook to sleep, the reference's Insert wakes it, and the
  example's code shows in the notebook after its own text.
- `IOSReferenceTabUITests.testIPadWokenNotebookReconnectsAndTakesEdits`
  (iPad): a notebook woken from sleep shows no "Reconnecting" banner after
  40 seconds and takes a new code cell.
- `PageStateTests.testANotebookHasOpenedOnceThePageSaysSo`;
  `PageModelTests` holds a command while the notebook opens, and drops it
  when the notebook opens as the journal or read-only, so switching to the
  notebook afterwards adds no cell.
- `IPadTabStoreTests.testReferenceInsertTargetSkipsASleepingNotebookLeftInTheJournalOrReadOnly`.
- `NotebookPane.test.tsx`: `untilEditable` is true at once with a live
  room, waits for a reconnecting one, answers false after its limit and at
  once in the journal; `App.test.tsx`: `insert-snippet` answers false with
  no cell when the room doesn't come back.
