## 2026-11-28, per-remote start folder (#827)

Adds an optional per-remote **Start folder** for connected machines
across macOS, iPadOS, and iOS:

- **Model & Settings UI (`Remote.swift`, `RemotesView.swift`,
  `AppModel.swift`)**: `Remote` gains an optional `startFolder: String?`
  (decoded as `nil` for existing saved remotes) with normalization
  (`startFolderSetting`, `resolvedStartFolder`) and validation rejecting
  `.` / `..` traversal (`isValidStartFolder`). `RemoteEditor` exposes
  a **Start folder** field when a server URL is set, and
  `AppModel.save(_:token:)` normalizes blank values to `nil`.
- **Opening machines at their start folder (`WindowTarget.swift`,
  `NavigatorSidebar.swift`, `ContentView.swift`, `WorkspaceTabHost.swift`,
  `NativeChrome.swift`, `IPadChrome.swift`)**: opening a connected
  machine window/scene or switching to it initializes its Files root at
  the normalized start folder instead of `/`, scoping `New Notebook`
  and sidebar search to the active folder, while keeping parent folder
  navigation (`FilesSectionHeader` `< folder`) up to `/` on Mac, iPad,
  and iPhone.
- **Missing-folder fallback (`FileSource.swift`, `MachineWindow.swift`,
  `WorkspaceTabStore.swift`, `src/App.tsx`)**: `FileSourceError.isMissingFolder`
  and `MachineFolder.fallbackIfMissingStartFolder` distinguish a missing
  folder or file-at-path from offline/auth/unmounted errors, falling
  back to `/` with a dismissible `StartFolderNoticeRow` banner and
  syncing the embedded web view's directory via the `set-dir` native
  command.
