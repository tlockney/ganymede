## 2026-11-29, allow longer ScriptRunner timeout in WidgetRefreshTests (#1045)

Gave the non-timeout `ScriptRunner` tests in
[`WidgetRefreshTests.swift`](../../apple/Tests/GanymedeTests/WidgetRefreshTests.swift)
a 30-second test time limit while keeping production
`WidgetRefresher.timeLimit` unchanged at 10 seconds:

- **Root cause:** Under occasional iOS Simulator CI CPU spikes (job
  `141576879350`), cold JavaScriptCore startup in
  `testResolveTimelineMatchesDarwinPrivateVarCopyAndRunsUnderSelectedNotebookPath`
  exceeded the default 10-second `WidgetRefresher.timeLimit` (failing with
  `"the run took longer than 10 seconds and was stopped"`).
- **Fix ([`WidgetRefreshTests.swift`](../../apple/Tests/GanymedeTests/WidgetRefreshTests.swift)):**
  `WidgetRefresher.resolveTimeline` and `WidgetRefresher.runNotebook` in
  [`WidgetRefresh.swift`](../../apple/Sources/Widgets/WidgetRefresh.swift)
  already accept `timeLimit: TimeInterval = timeLimit` (defaulting to
  `WidgetRefresher.timeLimit = 10`), so no production code changed. Added
  `WidgetRefreshTests.testTimeLimit = 30` and passed
  `timeLimit: Self.testTimeLimit` on every non-timeout `engine: { bundled }`
  call to `WidgetRefresher.resolveTimeline`. Tightened
  `testResolveTimelineRespectsTightWidgetTimeBudget` from
  `XCTAssertLessThanOrEqual(WidgetRefresher.timeLimit, 10)` to
  `XCTAssertEqual(WidgetRefresher.timeLimit, 10)` while keeping its `0.2`-second
  timeout enforcement check
  (`"the run took longer than 0.2 seconds and was stopped"`), and guarded
  negative `refreshError` checks against matching a timeout error.
- **Verification:** Confirmed mutation sensitivity against temporary
  `WidgetRefresh.swift` edits (changing `WidgetRefresher.timeLimit` to `30` and
  hardcoding `0.5` in `runNotebook`): both failed
  `testResolveTimelineRespectsTightWidgetTimeBudget`. Passed macOS
  `WidgetRefreshTests` (15 tests), full `Ganymede` macOS XCTests (1,226 tests),
  `apple/scripts/check-app-bundle.sh`, `Ganymede-iOS` `build-for-testing` for
  `iOS Simulator` (`arm64`), and `npm run check`.
