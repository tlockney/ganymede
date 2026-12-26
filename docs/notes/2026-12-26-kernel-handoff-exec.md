## 2026-12-26, Kernels kept across an exec (#1306)

Restarting `ganymede serve` kills its kernels. The design (#1149) keeps
them by having the running server `exec` the new one rather than start a
second process beside it: the pid stays the same, so the kernels are still
its children, `JPY_PARENT_PID` still names it, and their stdout and stderr
pipes stay open (a closed one would kill a kernel at its next write, with
`SIGPIPE`). A second server could not wait on them, and on Linux they
would die with the first. This change is the library half; the server does
not use it yet (#1307).

- On Linux a kernel's parent-death signal is tied to the *thread* that
  forked it, and an `exec` ends every thread but the caller. So `exec` runs
  on the spawner thread, which becomes the new image's main thread and the
  parent of the adopted kernels.
- That makes a second `exec` a trap: kernels forked by the new image's
  spawner thread would belong to another thread than the adopted ones, and
  no one thread could keep both. A host that may `exec` again must fork from
  its main thread (`handoff::host_kernels_on_this_thread`, called from
  `main`). `exec` refuses when an adopted kernel would die. The first image
  needs nothing, but every image after it does, so `serve` should just
  always call it.
- `std`'s `exec` resets `SIGPIPE` to its default and changes directory
  before it can fail, so both are restored after a failure.
- tokio can't wait on a child it didn't spawn: each adopted kernel gets a
  thread blocked in `waitpid`.
- A handoff names pipes by fd number, so `hand_off` gives the caller its own
  duplicates of them to hold until the `exec`. Without that, a kernel ending
  meanwhile frees its numbers, and the `exec` would keep whatever reused them.
  To duplicate from, each launched kernel holds two more fds on Unix.
- A kernel with a path that isn't UTF-8 is left behind: its state couldn't be
  written as JSON.
- `busy()` can only see what exists, so a host first takes
  `KernelManager::hold_launches` and then waits for `busy()` to be empty.
  While held, a start or restart is a 503 before it touches anything, and a
  crashed kernel is left dead, even if the `exec` then fails. A kernel that
  is still starting keeps its retries, since it counts as busy.
- A kernel being ended has left the map while its process may still run, so
  `busy()` names it until its launch is dropped. Dropping a shutdown part way
  drops the launch, which kills the kernel.
- Only an unanswered `execute_request` makes a kernel busy: a kernel never
  answers a type it doesn't know, which would hold up a restart for good.
- After the `exec`, a child that can't be taken over is killed and reaped:
  nothing else would ever end it, and it may hold pipes nobody reads. The
  exception is an fd that is close-on-exec, which means this image opened
  it: the handoff is refused and nothing is touched. A kernel reaped before
  the `exec` still has its pipes closed and connection file removed.
- An adopted kernel may be in the middle of a cell, so it is waited for until
  it answers or dies, never given up on. Once the startup timeout has passed,
  one `kernel_info_request` waits for it, so that requests don't pile up in
  its queue. Clients' messages wait meanwhile, as they do during a start, so
  a cell waiting for input can only be interrupted. A shutdown or restart
  cuts the wait short; if its caller goes away before getting the lock, the
  wait goes on.
- The answers to those requests don't count as the kernel's activity, or
  every restart of the server would put off idle culling.
- The old image's host comm can still send messages after adoption; #1307
  closes it before the restart.
- A limit: until an adopted kernel answers, `wait_started` blocks and the
  cell it was running can't call the host API (#1309).
- A kernel that ended between the handoff and the adoption is left out, not
  restarted. Its log says why.
- The exec test is `crates/ganymede-api/tests/handoff.rs`, with its own
  `main` so that it can fork from the main thread and be its own kernel.
