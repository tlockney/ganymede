## 2026-12-11, nightly WebKit e2e: Pyodide relay test and suite time limit (#1198)

The nightly WebKit e2e run had failed since 2026-12-01 on two counts.

**Pyodide relay test.** `e2e/kernel-relay.spec.ts` came in with the
in-app Pyodide kernel (#292, PR #1059, merged 2026-11-30 after that day's
nightly) and never passed in WebKit. The cause was the test's header
injection, not the app. The test added COOP/COEP to `kernel.html` and COEP
to `/assets/*` in the browser with `context.route` + `route.fulfill`. In
Playwright 1.65.2's WebKit, headers injected that way make
`crossOriginIsolated` true but give no `SharedArrayBuffer`, so the kernel
took the non-isolated `comlink` worker instead of the `coincident` one the
apps' WKWebView uses.

- On 2026-12-01 the comlink path still ran the first cell and failed
  later, at `waitForIdle`.
- From 2026-12-02, after #1119 replaced the library's prebuilt comlink
  worker with the module shim `src/lib/pyodide-comlink.worker.ts`, that
  worker never starts under `require-corp`, so the first cell waited out
  its 120 s. That was not bisected; the worker problem itself is filed as
  #1311.

The fix serves the headers from a real server. The spec now starts a small
local HTTP proxy in front of `ganymede serve` that sends the same headers
as `AppKernels.staticHeaders` on the wire, loads `kernel.html` and the
contents `baseUrl` through it, and closes it in `finally`. With real
headers WebKit has `SharedArrayBuffer`, takes the `coincident` worker, and
the whole test passes on `webkit-desktop` (about 28 s). The spec also
asserts `typeof SharedArrayBuffer === 'function'` on the kernel page, so it
can't silently take the comlink path again. The spec runs in WebKit and
Chromium. A real WKWebView (the apps' kernel web view) is still only
checked by hand: #1202's XCUITest lines for in-app kernels.

**Time limit.** The suite (200 tests on `webkit-desktop` and the touch
projects) passed the 20-minute `--global-timeout`, so later specs never
ran. Measured: in the 2026-12-10 nightly, the 147 tests that ran took
878 s on `macos-latest`, 1.31x the same tests in the container (672 s).
Estimated: the 53 that didn't run take 256 s in the container, about 335 s
on the runner. With about 30 s for the relay test when it passes and about
30 s of per-test overhead (the nightly's wall clock ran that much over the
sum of its test times), the whole suite comes to about 21 minutes
(estimated). The limit is now 30 minutes, about 9 minutes of headroom, and
the job's `timeout-minutes` 40.

**Proof on macOS.** The acceptance's manual WebKit run on `main` also needs
#1256's fix (PR #1309): the overlay-key tests in `e2e/shortcuts.spec.ts`
fail on the macOS runner until it merges. A run dispatched on this branch
shows the relay test and the time limit; the run on `main` follows both
merges.
