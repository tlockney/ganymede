## 2026-11-30, IOSSheetCoordinator defensive-guard unit tests (#1067)

Follow-up from Round 3 review of #1056 (Refs #423): added unit tests in
[`APIReferenceTests.swift`](../../apple/Tests/GanymedeTests/APIReferenceTests.swift)
covering the defensive guards in `IOSSheetCoordinator`
([`APIReference.swift`](../../apple/Sources/Ganymede/APIReference.swift)); no
production code changes were needed.

- **Idle dismissal guards
  (`testIOSSheetCoordinatorIdleDismissLeavesFlagsCleanAndDoesNotBlockPresentation`):**
  Calls `dismissSettings()` and `dismissAPIReference()` while idle (both from a
  fresh coordinator, after a completed dismissal, and while only the opposite
  sheet is presented) and asserts `dismissingSettings` /
  `dismissingAPIReference` stay `false` so subsequent
  `requestSettings(coverShown: false)` and `requestAPIReference(coverShown: false)`
  present immediately instead of stalling behind a phantom in-flight dismissal.
- **Out-of-order dismissal guard
  (`testIOSSheetCoordinatorIgnoresOutOfOrderDismissWhileOppositeSheetIsDismissingOrPresented`):**
  Exercises all four clauses of
  `guard !dismissingSettings, !dismissingAPIReference, !settings, !apiReference else { return }`
  in `presentPendingIfReady(coverShown:)` by firing out-of-order
  `settingsDismissed(coverShown: false)` and
  `apiReferenceDismissed(coverShown: false)` while the opposite sheet is still
  dismissing or currently presented, confirming pending presentations wait until
  the active sheet finishes dismissing.
- **Mutation & build verification:** Temporarily reverting each guard in
  `APIReference.swift` one by one killed all three mutations cleanly
  (`if settings` in `dismissSettings()`: 9 failures in the idle-dismiss test;
  `if apiReference` in `dismissAPIReference()`: 9 failures in the idle-dismiss
  test; `guard` in `presentPendingIfReady(coverShown:)`: 8 failures across all 4
  clauses of the out-of-order test, with the other 17 tests passing each time).
  Restored `APIReference.swift` with zero diff and confirmed macOS
  `APIReferenceTests` (18/18 passed, 0 warnings), `Ganymede-iOS`
  `build-for-testing` for `generic/platform=iOS Simulator` (`arm64`, 0 warnings),
  and `npm run check`.
