## 2026-12-12, API Reference location: two test nits, and the real-WebKit test stays Mac-only (#1280)

- **`recordLocation`'s guards.** `testRecordingANewReferenceLocationIsAChange`
  (Mac and iPad stores) checks with `withObservationTracking` that a new
  page or anchor from the page is an observed change. A first version also
  checked that recording the same location fires nothing, but that half
  could not fail: Swift 6.2's `@Observable` setter compares an Equatable
  value with the stored one and skips the mutation when they are equal
  (`shouldNotifyObservers` in the Observation macro), so it passed with the
  `!=` guards removed. The guards stay as belt and braces, and their
  comment in both stores now says so.
- **`try XCTUnwrap`.** The Mac store's
  `testRecordingTheReferenceLocationKeepsTheRequestToken` throws and
  unwraps the tab with `try XCTUnwrap`.
- **The real-WebKit navigation test stays macOS-only.** A first version
  ran `APIReferenceTests.testCoordinatorReportsThePagesOwnNavigationAndDoesNotReloadIt`
  on iOS too, with the web view in a `UIWindow` of its own. On CI the stub
  page never loaded: `GanymedeTests-iOS` has no host app, so the process
  has no `UIApplication` ("will not receive events"), WebKit's GPU and web
  processes took 6 to 12 seconds to start, and the GPU process then exited
  idle. A hostless test bundle can't host a live `WKWebView` on iOS. The
  iPad line for #1180 stays in #1206, and is now also on #1204 for a UI
  test in `IOSReferenceTabUITests`, which runs in the app, to take over.
