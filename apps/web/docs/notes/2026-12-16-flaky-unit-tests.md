## 2026-12-16, three flaky unit tests: #1442, #1423 (#1459)

Three tests failed on PRs that didn't touch what they test, and passed
on a re-run:

- iOS `PageModelTests.testAPageStopsListeningWhenItIsGone` (three PRs on
  2026-12-16): the page was still alive right after the `do` block that
  held its only reference. Foundation and WebKit can return an object
  autoreleased, such as a load from the weak table `attachedPages` that
  the page joins when it gets a web view; such a reference lives until the
  test's pool drains, after the assertion. The setup now runs in its own
  `autoreleasepool`, and the assertions are unchanged.
- iOS `WidgetRefreshTests`: a one-line widget notebook took longer than the
  tests' 30 s `ScriptRunner` limit with several iOS jobs on one runner. The
  limit for tests that aren't about timing is now 120 s.
- Web `App.test.tsx` "closes when a console replaces another console": the
  new console is in the DOM when React commits, and the effect that closes
  the reference on a new console runs a moment later (0.7 ms later in a
  local run). Under load, `show-reference` could land first and the late
  effect closed it. The test now lets the console's effects run first. A
  person can't send a command in that gap, so the app is unchanged.
