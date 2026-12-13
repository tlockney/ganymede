## 2026-12-13, UI tests: print the app's crash reports on failure (#1190)

The Dec 12 nightly failed `MacRemoteAndIntegrationUITests.testConnectedMachineNotebookAccessLinksAndDevicePrompts` at line 206: the app quit while the test opened View > Show Terminal Panel in a machine's window, and XCTest only said "Application com.ganymede-server.Ganymede is not running". The test passed in the other 24 UI test runs since Dec 5, so it happened once.

The reason was in a crash report on the runner. It only reached us inside the `ui-test-results` artifact, which is over 400 MB, so nobody looked.

When a UI test run fails, the workflow now:

- copies every `Ganymede*.ips` report from `~/Library/Logs/DiagnosticReports` into `apple/build/uitest-results/crash-reports/`, so the artifact carries them;
- prints each report's exception, termination reason, application info and the crashing thread's top 30 frames into the job log, with `apple/scripts/crash-report-summary.py`.

This doesn't fix the Dec 12 crash. It makes the next one readable from the log.
