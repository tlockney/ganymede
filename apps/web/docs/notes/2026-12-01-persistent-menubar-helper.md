## 2026-12-01, standalone persistent Mac menu bar helper (#1092)

Moved the macOS menu bar out of `Ganymede.app`'s inline SwiftUI `MenuBarExtra`
into a dedicated, persistent `LSUIElement` AppKit helper app
(`GanymedeMenuBar.app`) embedded at `Contents/Helpers/GanymedeMenuBar.app` and
managed by `launchd` via `SMAppService` (Phase 2 of #1089):

- **Zero-dependency helper target and LaunchAgent (`apple/project.yml`,
  `apple/LaunchAgents/com.ganymede-server.Ganymede.menubar.plist`).**
  Extracted `ServerEndpoint.swift` and `ThisMacTypes.swift` so the new
  `GanymedeMenuBar` target compiles with zero third-party packages and no
  `GanymedeFFI`, `WebKit`, `SwiftUI`, `SwiftTerm`, `Sparkle`, `Sentry`, or
  `TreeSitter` dependencies (`SKIP_INSTALL = YES`, embedded in
  `Contents/Helpers/GanymedeMenuBar.app`). Added the `Aqua`-scoped `KeepAlive`
  LaunchAgent plist and runnable `GanymedeMenuBar` Xcode scheme.
- **Headless `--service-control` entry point (`main.swift`,
  `ServiceControl.swift`, `SharedConfig.swift`).** Replaced `@main` on
  `GanymedeApp` with explicit `main.swift` handling
  `Ganymede --service-control` (`status`, `start-server`, `stop-server`,
  `restart-server`, `start-menubar`, `stop-menubar`, `restart-menubar`) across
  the two hardcoded allowlisted plists before AppKit initializes (zero Dock
  bounce, zero window, JSON stdout). Status responses also carry non-secret
  `mcpMode` (read-only from `ganymede.toml` via `SharedConfig.readOnlySettings`
  and `GanymedeFFI`) and `tailnetShare` so `GanymedeMenuBar.app` reads migrated
  MCP settings without linking `GanymedeFFI` or parsing TOML. `Quit Menu Bar`
  spawns `--service-control stop-menubar` detached in its own process group via
  `posix_spawn` (`POSIX_SPAWN_SETPGROUP`) so `launchd` teardown cannot race the
  unregister call and explicit opt-out is persisted in `UserDefaults`.
- **AppKit `NSStatusItem` + `NSMenu` UI (`Sources/MenuBar/`,
  `MenuBarTree.swift`).** Added `MenuBarIconRenderer` (18×18 vector glyph +
  semantic status badges with Differentiate Without Color shapes and VoiceOver
  labels/values), `MenuBarMenuBuilder` (pure testable menu tree), runtime
  directory + PID exit watches, `NSMenuDelegate.menuWillOpen(_:)` refresh,
  coalesced event-driven `--service-control status` refreshes (so the adaptive
  background timer polls local HTTP kernels only with zero subprocess spawns),
  confirmation alerts via `MenuBarServerConfirmation` when stopping/restarting
  servers with active kernels, **Other Servers (N)** subtrees with **Open in
  Browser** and **Stop Server**, **Quit Ganymede**, and **Quit Menu Bar**.
- **Main app integration, signing, and bundle checks (`GanymedeApp.swift`,
  `AppModel.swift`, `SettingsWindow.swift`, `MenuBarAgent.swift`,
  `release-app.sh`, `check-app-bundle.sh`).** Removed inline `MenuBarExtra`
  (no duplicate icons), added `applicationShouldHandleReopen(_:hasVisibleWindows:)`,
  added Settings › General › **Show Ganymede in the menu bar** with
  `DistributedNotificationCenter` sync, one-time first-launch registration,
  post-update helper reconciliation comparing kernel process start time via
  `proc_pidinfo(PROC_PIDTBSDINFO)` (with `NSRunningApplication.launchDate` as
  fallback, since `launchd` LaunchAgents report `launchDate == nil`) against
  the embedded helper's on-disk `max(mtime, ctime)` (plus helper-side
  `MenuBarBundleIdentity` inode/`Info.plist` self-exit on in-place Sparkle
  updates), and `-UITesting` isolation. Signed `GanymedeMenuBar.app` innermost
  in `release-app.sh` and verified both the helper bundle and
  `com.ganymede-server.Ganymede.menubar.plist` in `check-app-bundle.sh`.
