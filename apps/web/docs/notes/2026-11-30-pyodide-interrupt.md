## 2026-11-30, Pyodide kernel interrupt (#295)

Implemented [#295](https://github.com/tlockney/ganymede-ui/issues/295) (part of
[#258](https://github.com/tlockney/ganymede-ui/issues/258)): interrupting a
running Python (Pyodide) cell in the browser raises `KeyboardInterrupt` in
place via `SharedArrayBuffer` when the page is cross-origin isolated, and falls
back to restarting the kernel with a notice explaining why when it is not.

### Cross-origin isolation and COEP audit

- [`vite.config.ts`](../../vite.config.ts) adds
  `Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp` to both `server.headers` and
  `preview.headers` so `self.crossOriginIsolated` is `true` in `npm run dev`
  and `npm run preview` (including after reloads served from Workbox's
  precache).
- Audited everything loaded by the page under `COEP: require-corp`:
  - App HTML/JS/CSS, fonts, MathJax, `kernel-typescript/`, `pyodide/`, and
    module Workers are same-origin; sandboxed output and anywidget `srcdoc`
    iframes inherit COEP without needing HTTP response headers; remote
    Ganymede API fetches use CORS and WebSockets are unaffected.
  - [`public/lite-service-worker.js`](../../public/lite-service-worker.js)
    adds explicit `Content-Type: application/json` and
    `Cross-Origin-Resource-Policy: same-origin` headers on synthesized relay
    responses so `DriveJavaScriptKernel` stays compliant under `require-corp`.
  - Real jsDelivr serves `@duckdb/duckdb-wasm` with
    `Cross-Origin-Resource-Policy: cross-origin`; updated the DuckDB CDN mocks
    in [`e2e/offline-sql.spec.ts`](../../e2e/offline-sql.spec.ts),
    [`e2e/duckdb-console.spec.ts`](../../e2e/duckdb-console.spec.ts), and
    [`e2e/webkit-helpers.ts`](../../e2e/webkit-helpers.ts) to include it too.

### SharedArrayBuffer interrupt and `coincident@1.2.3` concurrency fixes

- [`src/lib/pyodide-coincident.worker.ts`](../../src/lib/pyodide-coincident.worker.ts)
  wraps `@jupyterlite/pyodide-kernel/lib/coincident.worker`'s
  `PyodideCoincidentKernel.prototype` synchronously before the first
  `initialize` message is dispatched:
  - `initGlobals` calls `pyodide.setInterruptBuffer(options.interruptBuffer)`
    right after bootstrap completes so a premature interrupt cannot break
    startup.
  - `sendInputRequest` calls `pyodide.checkInterrupt()` both before and after
    `baseSendInputRequest` so interrupting a cell before or during `input()`
    raises `KeyboardInterrupt` instead of returning an empty string.
- [`src/lib/pyodide-kernel.ts`](../../src/lib/pyodide-kernel.ts) allocates
  `new Int32Array(new SharedArrayBuffer(4))` only when `canInterruptInPlace()`
  is true (ignoring any caller-supplied buffer on non-isolated pages so
  `canInterruptInPlace` and `initWorker` never disagree), passes it through
  `initRemoteOptions` to the module worker, gates `interrupt()` until
  `#1036`'s `_configurePackagePolicy` finishes (and re-zeroes the buffer right
  before running policy setup) so an early click cannot abort startup with
  `KeyboardInterrupt`, wraps `coincident`'s `processStdinRequest` so a pending
  `SIGINT` returns `''` immediately without emitting an orphaned stdin prompt,
  resets the buffer to `0` before and after `executeRequest` (and before idle
  non-stdin requests so a late click never interrupts a later completion or
  widget comm), writes `SIGINT` (`2`) and wakes any pending stdin delegate on
  `interrupt()`, and zeroes the buffer on `dispose()`.
- Real-browser E2E under COOP/COEP exposed two upstream SharedArrayBuffer bugs
  in `coincident@1.2.3` (used by `@jupyterlite/pyodide-kernel` `0.8.7`):
  1. `coincident/esm/bridge.js` passes raw `Atomics.waitAsync(sb, 0)` to
     `waitFor(...).value.then(...)`, which throws `TypeError` when the Worker
     replies before the main thread enters `waitAsync` (`{ async: false, value: 'not-equal' }`).
  2. Both `coincident/esm/index.js` and `coincident.worker.js` wrote UTF-16
     phase-2 payloads starting at `ui16a[0]` before finishing the loop, letting
     a concurrent reader wake on `sb[0] !== 0` mid-copy and read zero tail
     bytes (`SyntaxError: Bad control character in string literal in JSON` on
     long Python tracebacks).
  - Added `coincidentPatch()` in
    [`scripts/pyodide-assets.ts`](../../scripts/pyodide-assets.ts) (wired into
    Vite `plugins`, `worker.plugins`, and
    [`vitest.config.ts`](../../vitest.config.ts), with `coincident` excluded
    from `optimizeDeps` in `vite.config.ts`) to wrap `waitAsync` non-async
    results in `Promise.resolve(...)` and write phase-2 tail chars before
    publishing `sb[0]` with `Atomics.store`.
- [`src/lib/output-labels.ts`](../../src/lib/output-labels.ts) recognizes
  Pyodide's `<class 'KeyboardInterrupt'>` `ename` alongside `KeyboardInterrupt`
  and `Interrupted` so interrupted Python cells render as `"Execution stopped"`.

### Non-isolated fallback

- [`src/lib/lite.ts`](../../src/lib/lite.ts): when `!kernel.canInterruptInPlace`,
  `CdpAwareKernelClient.interrupt()` terminates the runaway Worker immediately,
  selects a still-connected client session id (verifying `clients.has(parentSession)`
  so a rejoined client still receives the broadcast after an earlier client
  disconnected), broadcasts an `iopub`
  `status: { execution_state: 'restarting', reason: 'interrupt_unisolated' }`
  with `parentHeader: {}` so it bypasses active cell `future.handleMsg` routing,
  yields a macrotask (`setTimeout(..., 0)`) so `DefaultKernelConnection`'s
  `_msgChain` finishes `_clearKernelState()` and `_clearSocket()` before
  `kernel.dispose()` closes the old `mock-socket` server (while opening the
  replacement server before `_reconnect()`'s queued `setTimeout(..., 0)`),
  deduplicates concurrent interrupts, guards against disposal during the yield,
  and calls `this.restart(kernelId)`. Also avoids repeating the 5 s
  service-worker wait on restart once it has already timed out with no
  controller.
- [`src/lib/state-reset.ts`](../../src/lib/state-reset.ts),
  [`src/lib/problems.ts`](../../src/lib/problems.ts), and
  [`src/components/NotebookPane.tsx`](../../src/components/NotebookPane.tsx)
  surface and preserve the `"Interrupting Python restarted the kernel."` notice
  (explaining that the page isn't cross-origin isolated, with Restart & Run All
  and journal-view wording) across the restart transition.
- Updated [`README.md`](../../README.md) and
  [`docs/architecture.md`](../../docs/architecture.md) under their existing
  `**Unreleased.**` Pyodide sections.

### Verification

- Unit tests: [`scripts/pyodide-assets.test.mjs`](../../scripts/pyodide-assets.test.mjs),
  [`src/lib/pyodide-kernel.test.ts`](../../src/lib/pyodide-kernel.test.ts)
  (isolated `SharedArrayBuffer` wiring, non-isolated caller-buffer gate,
  startup package-policy interrupt gating, `interrupt()`-before-`processStdinRequest`
  race, stale-signal clearing, fast synchronous `coincident` reply regression,
  `CdpAwareKernelClient` isolated in-place interrupt, active-cell non-isolated
  fallback restart ordering + `parent_header: {}` + deduplication, stale
  `parentHeader.session` client fallback, and mid-interrupt dispose guard),
  [`src/lib/pyodide-settings.test.ts`](../../src/lib/pyodide-settings.test.ts),
  [`src/lib/state-reset.test.ts`](../../src/lib/state-reset.test.ts),
  [`src/lib/problems.test.ts`](../../src/lib/problems.test.ts),
  [`src/lib/output-labels.test.ts`](../../src/lib/output-labels.test.ts), and
  [`src/components/NotebookPane.test.tsx`](../../src/components/NotebookPane.test.tsx).
- Playwright E2E in headless Chromium against `vite preview`:
  - [`e2e/pyodide-interrupt.spec.ts`](../../e2e/pyodide-interrupt.spec.ts):
    verified `self.crossOriginIsolated === true` (including after SW-controlled
    reload), awaiting a `RUNNING` stdout marker before interrupting `while True`
    and interrupting `input()` in place with `KeyboardInterrupt` while
    preserving `x = 42` and running follow-up cells, and the non-isolated
    fallback against a headerless static server showing the restart notice and
    recovering cleanly (`AFTER False`).
  - [`e2e/pyodide-packages.spec.ts`](../../e2e/pyodide-packages.spec.ts):
    verified `#1036`'s package-install setting, Pyodide CDN index, and offline
    blocking work cleanly under COOP/COEP alongside `#1040`.
  - Verified existing browser E2E specs under COOP/COEP:
    [`e2e/pyodide-kernel.spec.ts`](../../e2e/pyodide-kernel.spec.ts),
    [`e2e/browser-kernel.spec.ts`](../../e2e/browser-kernel.spec.ts),
    [`e2e/browser-typescript.spec.ts`](../../e2e/browser-typescript.spec.ts),
    [`e2e/first-open.spec.ts`](../../e2e/first-open.spec.ts),
    [`e2e/offline-sql.spec.ts`](../../e2e/offline-sql.spec.ts),
    [`e2e/offline-charts.spec.ts`](../../e2e/offline-charts.spec.ts),
    [`e2e/stock-jupyter.spec.ts`](../../e2e/stock-jupyter.spec.ts), and
    [`e2e/kernel-host.spec.ts`](../../e2e/kernel-host.spec.ts).
- Verified `npm run dev` serves `/`, `/kernel.html`, and worker modules with
  COOP/COEP headers and applies `coincidentPatch()` to `bridge.js`, `index.js`,
  and `coincident.worker.js`, and `npm run build:quicklook` emits no `pyodide/`
  files.
