## 2026-12-15, the app while an in-app kernel is busy or interrupted (#1230)

Why: UI test runs showed accessibility reads of 7-12 s while the in-app
kernel started or ran a cell, a `WebProcessProxy::didBecomeUnresponsive`
for one web process, and on the iPhone an app that never went idle again
after Interrupt and Back.

What the runs show:

- The unresponsive web process is the kernel web view's. `kernel.html`
  loads only when the first kernel starts (`AppKernels.serve`), and in
  run 47448980933 the third WebContent process launched about 2 s after
  Run, became unresponsive 8 s later, and XCUITest registered with its
  accessibility right then: XCUITest, like VoiceOver, read the hidden
  kernel web view's tree, which waits on that process while its page is
  busy starting a kernel.
- Interrupt does stop the in-app TypeScript kernel's cell: cdp-kernel's
  browser target runs cells in a Worker, abandons a cell whose Worker
  answers a ping within 500 ms, and terminates a Worker that doesn't (a
  spinning cell), starting a new one for the next cell. The new
  `testSpinningCellInterruptKeepsAppResponsive` runs a 300 s `while` loop,
  interrupts it and runs the next cell; every lookup and tap took under
  8 s on iPad and iPhone, before and after the change. Pyodide interrupts
  in place through `SharedArrayBuffer`, which a long call into C doesn't
  check.
- The iPhone hang (Back right after Interrupt of an awaiting cell) is the
  app's main thread: in run 47433974588 the app stopped answering
  XCUITest's main-thread requests from just after Back until the test
  ended, 2.5 min later. It reproduced in 1 of 3 runs on the current code
  (49608236856), then in none of 5 timed runs of the same test and 5 of
  the spinning one (49636862195), so its cause isn't known yet: the
  timed Back now samples the app's main thread when it happens again.

Changes:

- The kernel web view is hidden from accessibility on iOS with an empty
  `accessibilityElements`, so neither VoiceOver nor XCUITest waits on its
  web process. The first version set `accessibilityElementsHidden`, which
  #1227's runs showed reads back false on a `WKWebView` at once (run
  49753139609), so it hid nothing; its unit test also sat in
  `KernelHostTests`, which builds for macOS only, and never ran. The empty
  list is the kernel view's own, so the notebook page it is lent into
  (`AppKernels.lend` adds it as a subview) keeps its tree.
  `NotebookIntentsTests.testKernelWebViewIsHiddenFromAccessibility` (iOS)
  checks the list and element count, lent and not, and that the page's own
  list is untouched; `testSpinningCellInterruptKeepsAppResponsive` checks
  the tree: while the cell spins, the notebook page's document (labeled
  `spin`) is there and the kernel page's (`Ganymede kernels`) is not.
- `run-uitests.sh` runs a sampler outside the Simulator: a test that sees
  the app stall writes `NAME.request` into `UITEST_SAMPLE_DIR`, and the
  script samples the app and the Simulator's WebKit processes, prints the
  app's main thread to the log and keeps the samples with the results.
  `assertQuick` times a tap or a query, fails it at 10 s, and samples
  first.
- `testKernelBusyInterruptAndSettingsRemotesCRUD` times the iPhone's Back
  after Interrupt the same way.
