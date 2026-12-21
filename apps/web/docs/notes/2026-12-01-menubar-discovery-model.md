## 2026-12-01, Mac menu bar multi-server discovery and status model (#1091)

Phase 1 of the persistent macOS menu bar helper app (#1089): generalizes
`MenuBar.swift` and `ThisMacVerifier.swift` into a reusable, pure-Swift
discovery and view-model layer ready to be shared with the standalone
`GanymedeMenuBar.app` helper (#1092).

- **Hygiene-checked multi-server discovery (`MenuBarDiscovery.swift`).**
  `MenuBarServerDiscovery` scans `~/Library/Jupyter/runtime/jpserver-*.json`
  through `SystemMenuBarFileSystem`, using
  `open(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK)` + `fstat` to reject symlinks,
  FIFOs/directories, non-user-owned files, permissions looser than `0600`, and
  files larger than 64 KiB, and passes the validated bytes into
  `ThisMacVerifier.scan(in:readFile:)` without re-reading from disk. It ignores
  plain `jupyter_server` files (no `ganymede_version`) and `Ganymede.app`'s
  embedded info file (`ganymede_app: true`), validates live PIDs and literal
  loopback listening sockets (`127.0.0.1` / `::1`) via `ThisMacProbe`, and
  validates companion `jpserver-<pid>-open.html` files.
- **LaunchAgent vs Other Servers disambiguation (`ThisMacVerifier.swift`,
  `Place.swift`).** `ThisMacProbe` adds `parentPID(of:)` (implemented via
  `proc_pidinfo(PROC_PIDTBSDINFO)`) and `ThisMacServer` preserves optional
  `role` (tlockney/ganymede#1059). `MenuBarServerDiscovery` identifies the
  primary background server via explicit `role == "background"`, else
  `PPID == 1`, falling back to `BackgroundServerRouting.selectPrimaryServer`
  only when `parentPID` is unavailable, so manually started bundled CLI
  servers, Homebrew/`cargo` servers, and version-mismatched bundled helpers
  stay cleanly grouped under `otherServers`. `SystemThisMacProbe` also adds
  `enclosingAppBundledTool(for:)` and uses `self.bundledTool` when reading
  `bundledVersion`.
- **In-app kernel filtering, icon states, Open Notebook URLs, and confirmation
  prompts (`MenuBar.swift`).** `MenuBarKernelFilter` excludes `cdp-browser`,
  explicit `"provider": true` kernels, and display-only empty-`argv` / in-app
  kernelspecs (such as Pyodide `python`) from `/api/kernelspecs` while keeping
  genuine OS kernels. Added `MenuBarKernel.openNotebookURL(serverRoot:)`
  (building traversal-safe `ganymede://open?path=…` URLs), `MenuBarIconState`
  with tooltips and VoiceOver descriptions, `MenuBarServerConfirmation` for
  prompting when stopping/restarting servers with active kernels, and
  multi-server refresh + injectable `SIGTERM` `stopServer(_:)` on
  `MenuBarController`. All new code stays `#if os(macOS)` with zero `WebKit`
  or `DeviceBridge` dependencies.
- **Tests.** Added `MenuBarDiscoveryTests` and expanded `MenuBarTests` to
  cover every file-hygiene rejection, loopback/socket validation, LaunchAgent
  disambiguation, in-app kernel filtering (including parity checks with
  `AppKernels` and `AppURL`), `Open Notebook` URLs, all icon states,
  active-kernel confirmation prompts, and multi-server controller actions.
