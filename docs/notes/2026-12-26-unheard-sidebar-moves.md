## 2026-12-26, sidebar moves made while no page is open (#1232)

- The Mac app records every sidebar rename, move and trash of this device's
  or this Mac's own server's files under a UUID (`UnheardFileMoves`, at most
  500), whether or not a page is open. An open page gets the id with
  `file-moved`. Each load gets all the moves of its server still recorded, as
  `window.ganymedeUnheardMoves`. A move goes when any page posts its id back
  in `heardMoves`; a page that isn't ready, crashed or never connects leaves
  it for the next. This Mac's server's moves are dropped if its root folder
  has changed, since their paths were under the old one.
- The pages of an origin share the ids applied (`lib/applied-moves.ts`, one
  local storage item). A loading page marks an id before it changes anything.
  One that finds it marked moves only what it shows itself (the console's
  folder) and confirms it. A connected page always follows `file-moved`, as
  it may have saved a draft at the old path after another page applied it.
- The app's command queue outlives a reload, so a page can get a move in its
  list and as a command. It skips a command for an id it has applied itself.
- A page takes moves only while it shows the server its window's sidebar
  lists; a page switched to the app's own server leaves them unconfirmed.
- This Mac's two servers share conversations, so a move can come after the
  other server's page has used one. A late rename doesn't replace a
  conversation started at the new path since, and a late trash doesn't
  delete one opened since.
- The mark is not a lock. Two pages that apply one move at the same instant,
  before either sees the other's mark, can both apply it.
- A quit can still strand a draft: a page marks a move, and confirms it,
  before its recovery drafts, which are written asynchronously, have moved.
  Quit in that moment and the draft stays at the old path.
- The first connection applies the list around the launch's own move
  (`ganymedeMoved`) by time, along with any `file-moved` that came before the
  connection. It doesn't report them to the app's device ledger: the app did
  that when it moved the file, and a late report has no time, so it could
  take a newer notebook's permissions away.
- A trash applied late keeps a recovery draft saved at that path since the
  trash, as a late move and a reading position do.
- Recents have no time, so a trash applied late still drops a newer
  notebook's entry at that path.
