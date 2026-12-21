## 2026-11-28, LaunchAgent login-shell PATH and log file flags (#963)

`GANYMEDE_REF` now includes `tlockney/ganymede#999`
(`--path-from-login-shell`), `tlockney/ganymede#1003` (`--log-file` with
`~/` expansion and `0700`/`0600` permissions), and `tlockney/ganymede#1005`
(`--own-server`), so the Mac app's bundled LaunchAgent plist can enable all
of the flags it needs.

- Updated `apple/LaunchAgents/com.ganymede-server.Ganymede.server.plist` so
  `ProgramArguments` runs `ganymede serve --own-server --port 0
--path-from-login-shell --log-file ~/Library/Logs/Ganymede/server.log` and
  removed the deferred-flag comments from #912.
- Removed `--no-browser` from the plist and added `--own-server`:
  `--no-browser` belongs only to `ganymede lab`/`ui` (passing it to
  `ganymede serve` fails argument parsing and crash-loops `KeepAlive`), and
  without `--own-server`, `ganymede#1005` attaches to an existing server
  covering `~` and exits `0`, which would also crash-loop `KeepAlive`.
- Kept `StandardOutPath` and `StandardErrorPath` out of the plist because
  `launchd` does not expand `~/` in static signed bundle plists; delegating
  log creation to `ganymede serve --log-file` gives every user the right
  home-relative path with private permissions.
- Extended `apple/scripts/check-app-bundle.sh` to assert every LaunchAgent
  flag in the bundled plist and check that `Contents/Helpers/ganymede serve
--help` actually supports each of them, updated
  `BackgroundServerTests.testLaunchAgentPlistHasExpectedKeysAndNoToken`, and
  updated `docs/apps.md` under `### Background server`.
