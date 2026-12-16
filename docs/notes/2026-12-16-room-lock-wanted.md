## 2026-12-16, Release a room's lock when another server waits (#1150)

Closing a notebook in server 1 left server 2's room on it read-only for a
minute: the owner's empty room keeps its lock for `CLEANUP_DELAY` in case a
client reconnects. A read-only room now touches `<hash>.want` beside the
`<hash>.lock` on every retry (and once on opening), and the owner's empty
room that holds the lock retires after `WANTED_CLEANUP_DELAY` (1 s) when the
mark is no older than `WANT_FRESH` (5 s). The waiter's next retry then takes
the lock; taking it removes the mark. Without a mark the minute stays, so a
server that predates this is no worse off than before.

Notes:

- The mark is a hint. A forged or stale `.want` can at most shorten an empty
  room's grace to a second; the rest of the cleanup block (unsaved edits,
  failing saves, running cells) is unchanged and still keeps the room.
- The owner reads the mark only once the room has been empty for the short
  delay, so a room doesn't stat a file on every tick.
- Freshness uses the file's modified time (`File::set_modified`); a time in
  the future counts as fresh.
- Tests: `room_lock.rs` unit tests for the mark, and `collab.rs` tests with
  two `Collab`s on one lock dir under paused time (the mark's mtime is wall
  clock, which barely moves). Not covered: a room running cells, whose
  `exec.is_idle()` check is untouched and needs a kernel to exercise.
- Docs: `docs/rooms.md` (Unreleased note). ganymede-ui#1419 adds the
  close-not-stop e2e once a release has this.
