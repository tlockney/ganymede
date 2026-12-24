## 2026-12-23, Kernel page log (#1249)

A cell on one iPad CI run stayed "Running", and nothing showed whether the
request, the kernel page or the reply stopped. The cause is still unknown.

**Changed.**

- The app logs the in-app kernel page (load, commit, ready, unload, end,
  load failure, a kernel that closes itself, a start past the restart limit)
  and each message (queued, sent, whether the page took it, answered or
  refused by the server, dropped), in the unified log, category `kernel`.
  Message lines are at debug level. For a background server "answered" means
  the message is queued for its socket.
- A line names the step, kernel, run and channel, never content. The message
  type is only in the UI tests' file and the unit tests' hook, because it
  takes parsing the JSON.
- A UI test passes `--uitest-kernel-log`, and a failed one prints the file
  between `KERNEL LOG` markers. One iPad test checks the app writes it.
- A test sends a request before the page is ready: it is queued, then sent
  once, after its start.
