## 2026-12-26, restarting the server in place (#1307)

`POST /api/server/restart` and `ganymede restart` run `ganymede serve`'s
program again in the same process, keeping its kernels, on the library
from #1306. Decisions worth knowing:

- **The new program is asked first.** `restart-check --format N --ip=IP --port=PORT (--running-root PATH |
  --running-mount NAME PATH...) -- <args>`
  runs the start-up checks that have no side effects (`serve::preflight`,
  shared with `run_with`), so a bad update or config is a 422 while
  everything still works. It opens the log file if there is one (else looks
  at the directory), and binds the address only when it differs from the
  running server's, letting an "in use" that the running server itself may
  cause go by.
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
- **Whose grant a kernel has is in the state file.** `HostApi` remembers the
  session a kernel was started for; without it a shared kernel would go to
  the lowest session id, perhaps another notebook's grant. While kernels and
  sessions are adopted the carried owners are the only answer.
- **No stop signal is lost to the `exec`** (`handoff`): std leaves the
  signal mask alone, so SIGINT and SIGTERM are blocked on the `exec`ing
  thread, a handler sends it those other threads receive, and the `exec` is
  given up if one came already. `main` unblocks them in the new image before
  any thread starts, with a handler that notes them for `run_with`. A signal
  taken by a thread that the `exec` ends before its handler's first
  instruction could still be lost.

- **A restart keeps the root.** Sessions, grant owners and a kernel's
  notebook are API paths under it. The check refuses another root or other
  mounts; the state file carries them too, and if they differ after the
  `exec` the kernels are kept with none of those and no grant.
- **Runs are counted apart from kernels** (`restart::Work`): between two
  cells the kernel is idle. A run takes a place before it sends anything,
  and the route holds the gate and looks in one step.
- **A variable the server set is taken back.** `CDP_KERNEL_CRASH_REPORTS`
  survives the `exec`, so the state file says the server set it and what was
  there. The other variable it sets for itself, `PATH` from the login shell,
  stays until a full restart: reading it again would start a process before
  the kernels are adopted.
- **On Apple systems a TCP socket doesn't say it listens**
  (`SO_ACCEPTCONN`), so the inherited listener is checked to be a TCP
  stream socket with a port and no peer. Whether a stop signal pending on
  the `exec`ing thread stays pending there has not been tried.

Left open: a Ganymede server used as another's gateway never delivers the
reply to a cell (#1337, seen on the branch before this change too), which
leaves such a kernel busy and so blocks a restart. And a terminal shell
that ignores SIGHUP outlives the restart, as it does a normal stop.
