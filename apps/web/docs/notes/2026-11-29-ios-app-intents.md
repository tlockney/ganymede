## 2026-11-29, iPad and iPhone App Intents (#1002)

`NotebookIntents.swift` was previously gated behind `#if os(macOS)` so
none of Ganymede's notebook Shortcuts actions (`OpenNotebookIntent`,
`NewNotebookIntent`, `RunNotebookIntent`,
`RunNotebookWithParametersIntent`, `RunCellIntent`,
`ReadOutputsIntent`, `KernelControlIntent`, `ListNotebooksIntent`,
`NotebookEntity`, `NotebookQuery`, `GanymedeShortcuts`) existed on iPad
or iPhone.

Removing the outer `#if os(macOS)` gate and isolating only the platform
hooks inside `IntentServer.Environment` brought all eight actions and
`GanymedeShortcuts` to iPad and iPhone while keeping macOS behavior
unchanged:

- **Discovery, security-scoped access, and iCloud placeholders.**
  `NotebookFinder` now walks multiple deduplicated roots on iOS (the
  currently open `serverRootFolder`, the app's `Documents` folder, and
  granted `LinkFolderStore` bookmarks via
  `LinkFolderStore.acquireAccess()` / `ScopedAccess`, kept open across
  the async walk and released in `defer`). `RecentNotebookStore`
  persists local iOS recents from `SpotlightSettings.sync(recents:)` and
  confirmed notebook opens in `UserDefaults` so Shortcuts can suggest
  recently opened notebooks on a cold launch without recording cancelled
  folder switches. `NotebookQuery.entities(for:)`, `NotebookFinder.all()`,
  and `IntentServer.ensureReadableFileExists` share one
  iCloud-placeholder-aware check (`IntentServer.isAvailableFile`) so
  evicted `.ipynb.icloud` files reach `OpenNotebookIntent` and trigger
  downloads through `LinkOpener`.
- **Server-root containment, window opening, and suspend recovery.**
  `NotebookActions.apiPath` delegates non-`/` roots to
  `LinkFolders.relativePath`, rejecting `..` traversals, sibling prefix
  collisions, and escaping (including dangling) symlinks before hitting
  the server. `OpenNotebookIntent` and `NewNotebookIntent` enqueue opens
  on `AppModel.pendingIntentOpens`, drained only by the active
  `ContentView` scene (`phase == .active`) and routed through
  `LinkOpener.openIntent(...)` (handling immediate opens, cold-launch
  parking until `pageReady`, switching back to `Documents`, granted
  folder switches, and notebook-specific error titles).
  `AppModel.readyServer()` and `scenePhase == .active` share
  `ServerResumeGate` so concurrent loopback liveness probes coalesce and
  stale probes never restart a freshly launched server. On iOS,
  `AppKernels.lend(_:)` and `keepInWindow()` prefer windowed lent hosts,
  then a live foreground `UIWindow`, never reparenting out of a live
  window into a windowless `WKWebView`.
- **Foreground vs remote execution and permissions.** Using iOS/macOS 26
  `supportedModes: IntentModes` (replacing deprecated `openAppWhenRun`),
  run and kernel-control intents declare
  `[.background, .foreground(.dynamic)]` on iOS: `IntentExecutionPolicy`
  transitions to the foreground via `continueInForeground` (with
  action-specific dialog copy for `KernelControlIntent`) when running
  on-device or targeting `cdp-browser`, and runs in the background when
  a remote kernel server is configured. Run intents verify
  `IntentServer.path(notebook.url)` before `confirmRun`, and
  `IntentRunConfirmation` (backed by AppIntents' `requestChoice` and
  `URLRunPermissions`) refuses to persist an unstamped "Always Allow"
  when `currentStamp` is `nil`, preserving `#584` external-edit
  revocation. Settings › Shortcuts Permissions calls
  `URLRunPermissions.pruneStale(accessing: .shared)` (holding
  `LinkFolderStore.shared.acquireAccess()` around `pruneStale()`) so
  externally modified notebooks in non-open granted folders are pruned
  reliably.
