## 2026-12-01, New Notebook opens a tab and Close returns to the previous tab (#1110)

Fixed `File > New Notebook` (`⌘N`) replacing the current tab in place when a notebook, data file, or console is already open, and updated tab closing (`⌘W`) to return focus to the most recently active remaining tab instead of jumping to an arbitrary neighbor or dropping back to the start screen.

### What changed

- **Web React (`src/App.tsx`):** Updated `newNotebook` so apps with `openTab` open each new notebook in a new tab whenever the current tab already shows a notebook, data file, or console (skipping `guardClose` so dirty open notebooks stay untouched). Empty start-screen tabs are still reused in place and claimed synchronously via `openPathRef.current` so rapid concurrent `⌘N` presses route subsequent notebooks to new tabs.
- **macOS Tab Store (`apple/Sources/Ganymede/Tabs/WorkspaceTabStore.swift`):** Added MRU `selectionHistory` tracking to `WorkspaceTabController` so `detachSession(_:)` restores focus to the most recently active remaining tab (falling back to adjacent index when history is empty, such as after `restore(...)`). Added shared `WorkspaceTabController.activePlace(using:)` and `resolveNewNotebookDestination(...)` so page, editor, terminal, background-server, and non-workspace-window `⌘N` calls stay aligned with the target server's root.
- **macOS Tab Routing & Zero-Window `⌘N` (`apple/Sources/Ganymede/WindowTarget.swift`, `WorkspaceTabHost.swift`, `ContentView.swift`, `WorkspaceTabs.swift`, `NativeChrome.swift`):** Added `TabRequest.target(root:place:id:)` so `openTab` resolves connected-machine files as `.machineFile` (rejecting climbing paths and local-only DuckDB consoles), threaded the requesting tab's `Place` through `WorkspaceTabHost`, passed optional `scope?.serverFolder` from `NewCommands` so non-workspace windows delegate folder selection to the target host window, verified background-server routing before zero-window `⌘N`, and added `WorkspaceTabs.Request.resolvedAppearance(loaded:)` so `handleWindowAppear` keeps target and `newNotebookFolder` aligned if `ContentView.init` reroutes to the background server.
- **Docs (`docs/apps.md`):** Updated `File > Close (⌘W)` and `File > New Notebook (⌘N)` descriptions to match the new tab behavior.

### What was verified

- Added React tests in `src/App.test.tsx` covering empty-tab reuse + subsequent new tabs, concurrent `new-notebook` presses, dirty open notebooks (waiting for `dirty: true` before invoking `new-notebook`), backend switch mid-creation, and open data files.
- Added Swift tests in `WorkspaceTabStoreTests.swift`, `WorkspaceTabsTests.swift`, and `WindowTargetTests.swift` covering MRU close order, deduplication, empty-history fallback after restore, `activePlace(using:)` across every branch, `resolveNewNotebookDestination(...)` across rerouting/mismatch/nil-folder cases, `WorkspaceTabs.open` / `newNotebook` / `Request.resolvedAppearance(loaded:)`, and `TabRequest.target(root:place:)`.
- Ran `npm run check`, `npm test`, `npm run build`, and macOS `GanymedeTests` (1,406 tests passing), plus verified `Ganymede-iOS` and `GanymedeTests-iOS` compile cleanly.
