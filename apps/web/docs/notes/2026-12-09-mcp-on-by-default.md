## 2026-12-09, Serve MCP to local agents by default in the Mac app (#1297)

With a journal open in the Mac app, the journal agent's `ganymede mcp`
connection was read-only. MCP was off by default, so `ganymede mcp` ran a
server of its own beside the app's, and the app's server owned the notebook.
Thomas chose that local agents join the app's server (tlockney/ganymede#1114
makes `ganymede mcp` say why when it can't).

On a Mac where nobody recorded an MCP choice, the app now defaults to **Edit
and run** with images off. "No choice" is: no `mcp_enabled`,
and neither `mcp_read_only` nor `mcp_no_execute` true, in `ganymede.toml`
(`SharedConfig.hasMCPChoice`, the rule of ganymede's `mcp_unset`),
after the legacy `mcpMode` in UserDefaults has been migrated into the file.
A recorded choice, Off included (`mcp_enabled = false`, or a legacy `"off"`
string, which only the Settings picker ever saved), is kept.

A first version wrote the default into `ganymede.toml` at launch so the
background server would serve `/mcp`. A pre-push review found that file is
shared: it turns `/mcp` on for every hand-run `ganymede serve`, `lab` and
`ui` that reads it. So the app does not write the default.

- `SharedConfig.mcpMode(from:)` and `Settings.mcpMode` default to `.full`
  in memory. Settings shows Edit and run, and `launchConfig` gives the
  embedded server MCP with the keychain token (`mcpKeychainToken`), so it
  serves `/mcp` and writes its server info file, as after turning MCP on in
  Settings.
- The background server's default comes from ganymede itself
  (tlockney/ganymede#1114, merged as ganymede `c3ba895`, PR #1115, not
  released yet: `ganymede serve --role background` serves MCP unless
  `mcp_enabled = false`). This moves `GANYMEDE_REF` to that commit, so the
  next ui release needs a ganymede release first. `readOnlySettings`, which
  feeds the menu bar's status line, reports `.full` for no choice, which
  that server now matches.
- Picking a mode in Settings writes it (`mcpPatch`) and restarts the
  background server, as before. Nothing is recorded until then, so
  `setMCP`'s "unchanged" guard would have made picking the shown default a
  no-op: `SharedConfig.shouldWriteMCP` also says to write when no choice is
  recorded (`Settings.mcpChoiceRecorded`, from the load; `AppModel` sets it
  after a write).
- An unreadable `ganymede.toml` loads as Off, not as the default: it may hold
  a choice. Migration no longer turns an unrecognised legacy `mcpMode` string
  into Off; that is no choice.
- The background server reads `ganymede.toml` only when it starts, so
  `MCPSettingsController.restartBackgroundServer` restarts it after `AppModel.setMCP`, only
  while the background server's `SMAppService` status is `.enabled` (not off,
  not awaiting approval), through `ServiceControlCLI.restartServerIfEnabled`,
  which unregisters and re-registers `.server` as `restart-server` does. The
  call waits on launchd, so it runs on a detached task, one restart at a
  time. Each MCP change restarts the server and its kernels without asking;
  the docs say so. `BackgroundServerRestartGate` coalesces: a change while a
  restart is queued adds none, since the queued one reads the file after it.
  A failure shows in Settings › MCP (`mcpRestartError`), cleared by the next
  MCP change and when the server's status stops being `.enabled`. This Mac's
  checks follow the server's exit and its new info file; the restart posts the
  status notification so the menu bar helper and Settings refresh. Tests cover
  the gate and the restart through a fake `ServiceControlBackend`
  (`MenuBarHelperTests`); `AppModel` itself has no unit tests.

Why it is safe as a default: an agent's own `ganymede mcp` server already
edits and runs code in its folder with no setting, and MCP is served on this
Mac only (loopback). The embedded server's token opens only `/mcp`; the
background server's agents use its server token from its 0600 info file. The
docs (`docs/apps-mac-automation.md`, Agents over MCP) carry an Unreleased
note.
