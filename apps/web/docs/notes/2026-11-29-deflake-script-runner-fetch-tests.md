## 2026-11-29, deflake ScriptRunner fetch streaming tests (#1037)

Replaced the fixed 5–10 ms chunk timers in `CountingStreamURLProtocol` with
demand-driven pacing against `BoundedFetchDelegate` so the streaming
cancellation tests in
[`ScriptRunnerTests.swift`](../../apple/Tests/GanymedeTests/ScriptRunnerTests.swift)
no longer race `URLSession`'s asynchronous callback and `stopLoading()`
delivery under iOS Simulator CI load:

- **Root cause:** `CountingStreamURLProtocol` pushed chunks on `streamQueue`
  every 5–10 ms regardless of whether `URLSession` had processed the response
  headers or earlier chunks. Under simulator load (jobs `141523407358` and
  `141527453365`), `streamQueue` emitted chunk 0 before `didReceive response:`
  cancelled on oversized `Content-Length` (`65536 != 0`), drained all
  `32 × 512` bytes of a misbehaving `304` before `didReceive chunk:` cancelled
  (`16384` not `< 16384`), and pushed 28 MiB of a chunked stream before the
  16 MiB cap cancellation reached `stopLoading()` (`29360128 > 18874368`).
- **Fix ([`ScriptRunner.swift`](../../apple/Sources/Ganymede/Runner/ScriptRunner.swift),
  [`ScriptRunnerTests.swift`](../../apple/Tests/GanymedeTests/ScriptRunnerTests.swift)):**
  Added an optional internal `ScriptRunner.FetchObserver` (`onResponseAllowed`,
  `onBytesAccepted`) on the test-only `ScriptRunner.fetch(_:session:maxBytes:observer:)`
  entry point (leaving the runtime's `RunState` fetch path untouched) and a
  `CountingStreamGate` in `ScriptRunnerTests`. Chunk `0` now waits for
  `onResponseAllowed` or `stopLoading()`, and each subsequent chunk waits until
  `onBytesAccepted` reaches the cumulative bytes already emitted (handling any
  CFNetwork chunk splitting) or `stopLoading()` wakes the gate. A 5-second
  fallback timeout drains the stream if cancellation stops firing so broken
  guards fail cleanly instead of hanging. Applied the gate to all four
  cancellation tests (`testFetchFastFailsOnOversizedContentLengthWithoutDownloadingBody`,
  `testFetchAllowsBodyless1xxHEAD204And304WithOversizedContentLength`,
  `testFetchStreamsChunkedResponseAndCancelsAt16MiBCap`, and
  `testFetchAllowsExactCapAndRejectsOneByteOver`), tightened byte-count
  assertions to the exact cap-crossing chunk, and synchronized
  `CountingStreamURLProtocol`'s `startLoading()`/`stopLoading()` tracker/gate
  handoff under `stopLock`.
- **Verification:** Verified mutation sensitivity on macOS against four
  temporary regressions in `BoundedFetchDelegate` (disabling the
  `Content-Length` pre-check, replacing `completionHandler(.cancel)` with
  `.allow`, disabling the streaming byte cap, and omitting `dataTask.cancel()`);
  each failed cleanly without hanging. Passed macOS `ScriptRunnerTests` (25
  iterations across all four streaming cancellation tests), full `Ganymede`
  macOS XCTests (1,112 tests), `check-app-bundle.sh`, `Ganymede-iOS`
  `build-for-testing` for `iOS Simulator` (`arm64`), and `npm run check`.
