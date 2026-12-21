## 2026-12-15, iPhone API Reference review follow-ups (#1209)

Findings from the review of #1208.

- The third iOS root (an idiom that is neither pad nor phone) had no screen
  to push the reference onto, so Help and Settings › Help opened nothing. It
  now shows `APIReferenceSheet`, as a secondary scene's Help does.
- `WebViewStore` remembers whether a reference covers the notebook screen.
  The flag is sticky: `park(coveredByReference: true)` sets it, a plain
  `park()` leaves it (the server's start calls `load`, which parks plainly,
  while a reference may still cover the page), and only `rehost()` clears it.
  `WebView.updateUIView` calls `rehostIfUncovered()`: when the page is parked,
  nothing covers it, and the recorded host view is in a window
  (`phonePageShouldRehost`, unit tested; a covered screen's host is out of
  one, and a page put there would be suspended and reloaded, #1185), it goes
  back. The flag lives in `PhoneReferenceCover` (`PhoneChromeState.swift`),
  since `WebView.swift` isn't in the unit-test targets; its bookkeeping has a
  unit test (`testReferenceCoverStaysUntilRehost`).
- When SwiftUI replaces or frees the host on Back, no fallback is needed:
  `dismantleUIView` runs on the old one and `makeUIView` on the new screen
  returns the same `store.webView` (`made`), and SwiftUI's `addSubview` of it
  pulls it out of `parking`. The fallback stays as a narrow safety net for a
  live host that was never told to rehost.
- The third root's sheet is shown after Settings' sheet has finished closing
  (`afterPresentationEnds`, as `startGrant` does), as a sheet shown during the
  dismissal is dropped.
- UI test: no `gan-probe-2` test was added. The ticking-cell tests
  (#1210, `testPhoneReferenceOverANotebookKeepsThePageWithoutReloading` and
  `testPhoneNotebookKeepsItsPageUnderAReferenceFromTheList`) replaced the
  probe approach and already prove the page keeps its JS state: only a page
  holding the run shows the later ticks, which autosaved output cannot.

Review fixes (PR 1414):

- The wiring is covered by a UI test,
  `testPhoneNotebookStaysVisibleAfterAReferenceAndAQuickReopen`: a ticking
  notebook, the reference over it, Back, then the list and straight into the
  notebook again, and the run's tick 200 must show. Popping the notebook
  screen dismantles its web view, which parks the page plainly at once and
  0.6 s later, and the list's `onAppear` parks it too; the reopened notebook is
  on screen when the late one lands. Without `cover.rehost()` the flag set by
  the reference stays, a plain `park()` is taken for a covered one and parks
  the visible page, and the notebook goes blank. The test can't run here (no
  macOS); it is read against the code only.
- The third root's sheet has no test: it shows only on an idiom that is
  neither phone nor pad, and no target (iPhone, iPad) runs on one.
