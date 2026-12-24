## 2026-12-23, Kernel page log (#1249)

A cell on one iPad CI run stayed "Running", and nothing showed whether the
request, the kernel page or the reply stopped. The cause is still unknown.

**Changed.**

- The app logs the in-app kernel page (load, commit, ready, unload, end,
  load failure) and each message to it (queued, sent, whether the page took
  it, answered, dropped for a run that has ended), in the unified log,
  category `kernel`. Message lines are at debug level.
- A line names the step, kernel, run, channel and message type, never
  content.
- A UI test passes `--uitest-kernel-log`, and a failed one prints the file
  between `KERNEL LOG` markers.
- A test sends a request before the page is ready: it is queued, then sent
  once, after its start.
