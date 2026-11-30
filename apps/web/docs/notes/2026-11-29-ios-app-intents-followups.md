## 2026-11-29, iOS App Intents follow-ups (#1033)

Addressed the three non-blocking follow-up items from the Round 2 and Round 3
independent reviews of `#1011` (`#1002`):

- **Mid-probe `ServerResumeGate.isIdle()` test (`ServerHostTests.swift`):**
  Added `testServerResumeGateSkipsRestartWhenIdleFlipsFalseMidProbe`, holding
  `startsRequested` constant while flipping `isIdle()` from `true` to `false`
  mid-probe, verifying the dead probe skips restarting, `inFlight` clears, and
  a subsequent dead probe while idle restarts normally. Mutation-checked by
  deleting `isIdle(),` from the post-await guard in `ServerHost.swift` and
  confirming the new test fails.
- **`AppKernels.showing(_:in:)` host membership check (`AppKernels.swift`):**
  Guarded `showing(_:in:)` on `ui` currently belonging to `hosts` before
  attaching `webView` (via `iosShowingShouldAttach` on iOS and an `isLent`
  guard on macOS, matching macOS `keepInWindow()`, which only selects from
  `hosts`). Added cross-platform and platform-specific tests in
  `NotebookIntentsTests.swift` verifying that direct `showing(_:in:)` calls on
  never-lent and already-unlent windowed `WKWebView` instances do not attach
  `webView`.
- **Unified iOS recents persistence (`NotebookIntents.swift`,
  `SpotlightIndex.swift`, `Runner/ScriptIntents.swift`):** Consolidated recent
  `.ipynb` persistence into `RecentNotebookStore` (`iosRecentNotebookPaths`),
  removing the duplicate `ScriptNotebooks.save` write from
  `SpotlightSettings.sync(recents:)` and migrating any existing
  `ganymede.runner.recentNotebooks` entries once without resurrection while
  deleting the legacy key. `ScriptNotebooks.save`, `load`, and
  `defaultRecents()` now delegate to `RecentNotebookStore` (using
  `RecentNotebookStore.shared` for live defaults and isolated instances for
  custom test defaults), keeping both Notebook Intents and Run Script on Device
  pickers immediately in sync across `ContentView.showNotebook(apiPath:)` opens
  with consistent symlink deduplication and the 50-entry cap.
