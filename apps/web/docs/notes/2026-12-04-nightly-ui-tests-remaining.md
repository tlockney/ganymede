## 2026-12-04, Nightly UI Tests: iPad connected machine picks the visible web view (#1190)

`IOSConnectedMachineUITests` failed every night on iPad at the line that
looks up the links notebook's `RefusedRun` link. The test used
`app.webViews.firstMatch`. With iPad tabs, hidden tabs keep their web views
in the accessibility tree (12 web views at that point), so `firstMatch` was
another tab's and the link never appeared. `UITestCase.selectedWebView(timeout:)`
returns the first hittable web view, falling back to `firstMatch`, and this
test uses it. On the mini the test failed at that line before and passed
after; the UI Tests run on this branch passed every iPad test. Why hidden tabs
stay in the tree is #1227.

The Mac kernel popover failure is not fixed here. A UI Tests run on the
branch with `kernel-popover` set on the popover's hosting view still failed,
and the run's screen recording and UI hierarchy show why: the popover is on
screen, but on the macOS 26 runner its whole window is missing from the
app's accessibility tree, not only the identifier. It's tracked in #1229, since VoiceOver
likely can't reach the popover either.
