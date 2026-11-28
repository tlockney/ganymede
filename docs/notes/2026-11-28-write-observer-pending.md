## 2026-11-28, Write observer pending writes (#942)

`ganymede_server_set_write_observer` (#916) only runs after a write is
renamed into place and `Stamping` has restamped the server's own grants in
SQLite. Between the rename and the callback, an embedding app checking a
kept answer sees the new stamp on disk before its write log knows it, and
drops the answer.

- **Pre-rename stamp.** `ganymede_nbformat::atomic_write_with` closes the
  synced temp file and runs a callback with `(&temp_path, &resolved_target)`
  right before `persist`. Because `file_stamp` hashes size, mtime in ns,
  and (on Unix) inode without ctime, the temp file's stamp survives the
  rename. `ganymede_contents::with_write_hook` scopes a `tokio::task_local!`
  through `FsContents::run`'s `spawn_blocking` onto the four server-observed
  writes (`save_locked`, `save_chunk`, non-directory `copy`, and
  `restore_checkpoint`), keeping `write_checkpoint`, `new_untitled`, and
  directory copies silent. `save_chunk` appends beyond chunk 1 modify the
  file in place, so their hook passes `None` for the planned `after` stamp;
  `Observed::wrote` falls back to `file_stamp` then and keeps the
  pre-rename stamp for atomic writes so an outside overwrite between rename
  and `wrote` is never blessed.
- **Observer lifecycle.** `WriteObserver` now tracks a generation per
  registration and takes `WriteCallbacks` (`pending`, `wrote`, `cancelled`)
  via `set_callbacks`, keeping `set` as an adapter. `Observed` tracks the
  pending notification and cancels on error or drop (when not already
  finished), only if the same observer generation is still installed so a
  replacement observer never gets a spurious `cancelled` for a `pending` it
  did not see. All callbacks still run outside the observer's lock so they
  may call `set` or `set_callbacks` themselves.
- **C ABI.** Added `GanymedeWriteCallbacks` and
  `ganymede_server_set_write_callbacks` to `ganymede.h` and `ganymede-ffi`,
  sharing `CWriteCallbacks` with `ganymede_server_set_write_observer` (which
  stays unchanged for existing callers). Documented in `docs/embedding.md`
  with an `**Unreleased.**` note.
