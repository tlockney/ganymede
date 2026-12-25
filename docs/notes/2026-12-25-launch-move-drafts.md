## 2026-12-25, drafts and reading positions at a moved notebook's old path (#1232)

- A move found at launch now gives its time to recovery drafts and journal
  reading positions too. One saved at the old path after the tab was restored
  is of a notebook made there since, so it stays; one saved at or before it
  moves along.
- A reading position now stores when it was saved. One stored by an earlier
  version has no time and moves.
- `file-moved` carries a time too, but moves every draft and position: a page
  with the moved notebook open may save one under the old path after the move,
  before it hears. The time still counts for agent conversations, as before.
- Recents and "Notify when finished" keep plain paths with no time, so they
  still go to the moved notebook. So do the app's kept device permissions,
  folder grants and published widgets: the page reports the move without one.
- Until the move is applied, the moved notebook's own draft is still under the
  old path. A new notebook there offers it, and saving that notebook deletes
  it. Both stay open in #1232.
- Chosen views are kept in memory, empty at launch, and recent consoles by
  folder, which a move at launch (always a notebook's) doesn't touch.
