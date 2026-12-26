## 2026-12-26, Pyodide subshells (#1277)

- The `python` kernel answers `create_subshell_request`,
  `delete_subshell_request` and `list_subshell_request` and lists
  `kernel subshells`, so the server opens `ganymede.host.v1` to it and a
  cell awaiting a comm reply gets it. A subshell here is not a thread:
  comm, `comm_info` and `kernel_info` messages run while the cell awaits;
  an `execute_request` on a subshell queues like any other.
- Both queues ask `skipsKernelQueue`: the in-app host's, and JupyterLite's
  per-kernel lock. The lock is in a closure with no seam, so
  `lite.ts` wraps the server end of the fake websocket as the client is
  recorded in `_clients`, just before it is listened on. mock-socket's
  proxy ignores an assigned `on`, so it wraps `target.addEventListener`.
- The prebuilt Workers bind `execute` and `commMsg` to their instance as
  they load, so patching those on the prototype does nothing. `setup` is
  looked up on each call, and Python's `kernel.run` and comm manager can
  be wrapped from Python.
- A comm message makes itself the kernel's parent. Python saves the
  cell's parent as `run` is called, not as its coroutine starts, and puts
  it back after each comm handler. It is kept after the cell ends, since
  the cell's error is published a turn of the event loop later, so a task
  a handler starts while the kernel is idle now prints under the last cell.
- `SIGINT` in the buffer is seen only when Python runs, so an awaiting
  cell never stopped, whatever it awaited. `interrupt()` now also posts to
  the Worker, which takes the signal out of the buffer and cancels the
  cell's task, reported as `KeyboardInterrupt`.
- With JSPI, `time.sleep` is `run_sync(asyncio.sleep(t))`: the stack is
  suspended, the Worker's loop is free, and the task still counts as
  running, so `task.cancel()` waits for the next `await`. `run_sync` is
  wrapped to remember what each task waits on, and that is cancelled.
  `coro.cr_running` tells the two states apart.
- A background task or comm handler can take the signal first. A SIGINT
  handler records whether the cell's own stack got it; if not, the
  message still ends the cell.
- Clients and the server take any `idle` with a `comm_msg` parent as the
  kernel's, and a sender's future needs that `idle`. So beside a running
  cell each subshell `idle` is followed by `busy` for the cell. An
  `input_reply` still sends its own `idle` mid-cell, as before.
- A non-isolated interrupt restarts the kernel and forgets its subshells.
  The server doesn't see that restart, so its host comm stays stale until
  a real one. The apps' `kernel.html` is isolated.
- The server closes a second host comm with `taken` until Python's
  `comm_close` for the first reaches it, which a cell run as the kernel
  starts can beat.
- Checked in Chromium against real Pyodide, and against a real
  `ganymede serve` with the test as the kernel provider. WebKit was not
  run.
