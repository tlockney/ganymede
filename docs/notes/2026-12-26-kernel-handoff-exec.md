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
- An adopted kernel may be in the middle of a cell, so it is nudged until it
  answers or dies, never given up on. Clients' messages wait meanwhile, as
  they do during a start, so a cell waiting for input can only be
  interrupted.
- A kernel that ended between the handoff and the adoption is left out, not
  restarted. Its log says why.
- The exec test is `crates/ganymede-api/tests/handoff.rs`, with its own
  `main` so that it can fork from the main thread and be its own kernel.
