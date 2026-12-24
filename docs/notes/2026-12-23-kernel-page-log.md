## 2026-12-23, Kernel page log (#1249)

A cell on one iPad CI run stayed "Running", and nothing showed whether the
request, the kernel page or the reply stopped.

**Found.** The log's first two CI runs both failed, at different steps. In one,
the kernel page's load hadn't committed after 33 s, so the request was still
queued. In the other it committed after 17 s, and the cell then ran within
2 s; the next notebook's page was still empty 25 s after its tab opened.
WebKit logged 7.9 s to launch a web content process that started about when
the kernel page's load did; the load committed 8 s after that, which nothing
explains yet. So pages load slowly on the runner, but a load that never
finishes isn't ruled out.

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
- The iPad test waits up to 90 s, not 15 to 35 s, for each page it opens. A page
  that never loads still fails it, and the log says so for the kernel's page.
