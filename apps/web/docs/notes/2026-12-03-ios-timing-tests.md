## 2026-12-03, ios-app: wait for events, not a count of yields (#1156)

Two XCTests failed now and then on the iOS simulator in CI, on main and on unrelated PRs, and passed on re-run.

`ServerCapabilitiesTests`' `RemoteCapabilitiesStore` tests waited for a probe with `for _ in 0..<20 where … { await Task.yield() }`. Twenty yields is no time at all on a loaded simulator, so the probe task sometimes hadn't reached the test's gate yet. In `testRemoteCapabilitiesStoreCachesInvalidatesOnEndpointChangeAndBlocksStaleOverwrite` that was worse than slow: `gate.resolve(ep2.base, …)` ran before the probe registered its continuation, found nothing to resume, and the probe then waited forever, so `capabilities(for:matching:)` stayed nil. A `waitUntil` helper now polls the condition every 5 ms for up to 5 seconds, and that test waits until the gate holds each endpoint's probe before resolving it. The waits that check a stale result does _not_ land are unchanged: they can't flake, only miss.

`ScriptRunnerTests.testNonYieldingLoopTimesOutWithoutBlockingMainThread` gives the run 0.45 s. On a loaded simulator JavaScriptCore's startup can use all of it, so the run timed out before the script's `device.widget.update` call and the test failed on "count 0" with no loop to measure. The test now tries again, up to three times, when the run timed out before reaching the loop; any other early end fails, and the last attempt asserts as before.

The web build hit a third one on this PR: `Sidebar.test.tsx`'s "disables New Notebook and file drop at read-only virtual root" checked `onDirWritableChange`'s last call right after the Folders header appeared, but the sidebar reports it from an effect that can run later. It now waits for that call with `waitFor`.

No test was skipped or loosened: the timing bounds are the same.
