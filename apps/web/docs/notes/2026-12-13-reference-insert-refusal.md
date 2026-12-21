## 2026-12-13, Reference Insert says when the notebook refuses it (#1211)

The last code slice of #1211, built on the sleeping-tab slice (#1370).
Insert queued `insert-snippet` without an answer and switched to the
notebook whatever happened, so a refused insert (the journal view, or a
waking tab whose notebook never opened) switched tabs and showed nothing.

### What changed

- `PageModel.commandWhenNotebookOpens(_:arg:timeout:)` replaces
  `runWhenNotebookOpens`. It runs the command through `callAsyncJavaScript`
  (`window.ganymede.command`, which answers true or false) at once when the
  page's notebook has opened (`PageState.notebookHasOpened`, from #1370), or
  when it next does, and returns the page's answer; the page's
  `insert-snippet` itself waits up to 10 s for the notebook's room to be
  live (#1370). It answers false when the notebook opens as the journal or
  read-only, when the page is forgotten first, or when no notebook opens
  within the timeout (30 s). `commandCall` lets tests stand in for the
  page.
- The reference's coordinator awaits that answer: on true it shows the
  notebook (`onInserted`), on false it stays on the reference and calls the
  page's `window.__ganymedeReference.insertRefused(request)`, which reads
  "Couldn't insert" on that click's Insert button for as long as Copy shows
  "Copied". Each Insert click posts a `request` number that the refusal
  names back, so with two Inserts in flight the right button says so. The
  document-start bridge stub forwards it.
- Because the notebook shows only after it took the example, a sleeping iPad
  tab is woken first without being selected (`prepareInsert` →
  `IPadTabStore.wakeReferenceInsertTarget()`): its web view loads behind the
  reference tab, and the insert waits for its notebook. The pool makes room
  by putting another tab to sleep (`evictIfNeeded(sparing:)`), never the one
  just woken, even when every other live tab is dirty or busy.
- A restored iPad tab keeps whether its notebook took edits: the saved tab
  set carries `cachedEditsCells` (`editsCells`, absent from older builds'
  JSON), so a sleeping notebook left in the journal isn't Insert's target
  again after a relaunch.

### Tests

- `PageModelTests`: the command waits past `ready` and past a notebook
  still opening, and returns the page's answer; a refusal comes back as
  false; a notebook that opens as the journal or read-only, forgetting the
  page, and the timeout answer false.
- `APIReferenceTests.testConfiguredInsertRunsInsertSnippetOnTheTargetsPage`:
  the target is readied first, the notebook shows only on true, and false
  reports the refusal instead.
- `reference.test.ts`: `insertRefused()` marks the last clicked Insert and
  resets after `COPY_RESET_MS`; with two Inserts in flight, a refusal marks
  the one its request names, once.
- `APIReferenceTests`: an Insert message's `request` parses, and a refusal
  names the request it answers.
- `App.test.tsx`: `insert-snippet` inserts through the notebook shown once
  the room is editable: a re-rendered notebook's new controller takes the
  cell, and another notebook shown by then answers false with no cell.
- `IPadTabStoreTests.testRestoredTabKeepsWhetherItsNotebookTookEdits`: a
  restored journal notebook isn't a target; an older saved set decodes.
- `IPadTabStoreTests.testWakingTheReferenceInsertTargetKeepsItLiveBehindTheReference`:
  the woken target is hydrated and not selected, and stays hydrated with
  four other live tabs that are all dirty, or all busy.
- `MacReferenceTabUITests.testReferenceTabInsertLandsInTheNotebookAndShowsIt`
  (new): a Mac reference tab's Insert goes through the real
  `callAsyncJavaScript` path, and on the page's true the notebook's tab
  shows with the example's cell.
- The iPad UI tests from #1370 (sleeping tab, insert lands once the notebook
  opens; a woken notebook reconnects and takes edits) cover the
  woken-off-screen path; CI runs them.
