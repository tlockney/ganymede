## 2026-12-26, restarting the server in place (#1307)

`POST /api/server/restart` and `ganymede restart` run `ganymede serve`'s
program again in the same process, keeping its kernels, on the library
from #1306. Decisions worth knowing:

- **The new program is asked first.** `restart-check --format N -- <args>`
  runs the start-up checks that have no side effects (`serve::preflight`,
  shared with `run_with`), so a bad update or config is a 422 while
  everything still works. It does not open the log file or bind the
  address, so a new image can still fail on those, and then its kernels
  end with it.
- **The listener is passed through the `exec`.** axum drops its listener on
  graceful shutdown; a duplicate keeps the port and queues connections
  until the new image accepts them.
- **The state file is named by pid and unlocked by a nonce** in an
  environment variable that `main` removes before any thread starts, so no
  kernel inherits it and a stale file is never read.
- **The program path is `argv[0]` while it names the running file** (Linux),
  so a symlink an update repoints is followed; `current_exe` of a replaced
  binary ends in ` (deleted)`.
- **The kernels' host comm is closed before the `exec`**, or a cell's old
  client would send calls nobody answers.
- A restart dropped part way used to leave a kernel counted as booting,
  which `busy()` would report for good; `Booting` now finishes the boot.

Left open: a SIGTERM that lands between the last check for one and the
`exec` is lost, and one before the new image installs its handlers kills it
without a clean shutdown. A Ganymede server used as another's gateway
never delivers the reply to a cell (seen on the branch before this change
too), which leaves such a kernel busy and so blocks a restart.
