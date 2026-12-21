## 2026-12-11, Pyodide comlink worker on isolated pages without SharedArrayBuffer (#1311)

Cause: `GanymedePyodideKernel.initWorker` picked the worker with
`canInterruptInPlace()` (cross-origin isolated and `SharedArrayBuffer`), but
`super.initRemote` in `@jupyterlite/pyodide-kernel` chooses its RPC on
`crossOriginIsolated` alone. On an isolated page with no `SharedArrayBuffer`
the kernel started the Comlink worker and spoke coincident to it, so
`initialize` never arrived and no cell ran. Reproduced in Chromium with
COOP same-origin, COEP require-corp and `SharedArrayBuffer` deleted. #1119
introduced the mismatch: before it (commit 0199a9c0) the no-interrupt-buffer
branch called `super.initWorker(options)`, which picks `coincident.worker.js`
whenever `crossOriginIsolated`, matching the library's coincident
`initRemote`; #1119 changed that branch to `comlinkWorkerUrl`.

Fix: one private `useCoincident(options)` decides for both `initWorker` and
`initRemote`. When it is false, `initRemote` doesn't call the library's
version: it wraps the worker with Comlink, forwards `_kernelMessage` and
`_logMessage` events, and calls `initialize`, as the library's non-isolated
branch does. `comlink` (4.4.2, the version already bundled through the
library) is now a direct dependency so that import is declared.

Neighbour: `lite.ts` set `mountDrive = true` on `crossOriginIsolated` alone,
without waiting for the service worker. Only the coincident worker mounts
`/drive` without it; the Comlink worker's DriveFS and stdin go through the
service worker. It now uses `canInterruptInPlace()`. `docs/python.md` says
the same.

Tests: four unit tests in `pyodide-kernel.test.ts` (Comlink worker and
`initialize` posted, no coincident envelope; worker kernel messages reach
the kernel; a thrown `initialize` rejects `ready` and logs a critical
entry; worker log messages reach the logger) and an e2e in `pyodide-interrupt.spec.ts` that serves `dist/`
with COOP/COEP and no `SharedArrayBuffer`, runs a cell, and checks Interrupt
restarts the kernel. A second e2e in the same file serves the
same page with service workers blocked and checks the `lite.ts` `mountDrive`
change: cwd is `/home/pyodide` and a file can be written and read back in
memory. Before the change `mountDrive` was true on any isolated page, so cwd
was `/drive`, which isn't a directory without the service worker, and the
write failed with `OSError 28`.
