## 2026-12-01, menu bar live `/api/status` metadata and LaunchAgent `--role background` (#1089)

Refs #1089 (Phase 4b), tlockney/ganymede#1059.

## What changed

- **Pinned `GANYMEDE_REF` to `c876760b`** (`.github/workflows/ci.yml`), picking up `tlockney/ganymede#1070`: non-secret `mcp_mode` and `tailscale` summary fields on `GET /api/status`, optional `"provider": true` on `KernelModel`, and `ganymede serve --role <ROLE>`.
- **Added `--role background` to the background server LaunchAgent** (`apple/LaunchAgents/com.ganymede-server.Ganymede.server.plist`), updated `apple/scripts/check-app-bundle.sh` to verify both the plist argument and `--role` in `ganymede serve --help`, and updated `BackgroundServerTests` (`testLaunchAgentPlistHasExpectedKeysAndNoToken`). `MenuBarServerDiscovery` already prefers `role == "background"` when selecting the primary LaunchAgent server, with `PPID == 1` fallback for older servers.
- **Wired live `GET /api/status` metadata in `MenuBarController` / `MenuBarSnapshot`** (`apple/Sources/Ganymede/MenuBar.swift`):
  - Added `MenuBarTailscaleSummary` and `MenuBarLiveServerStatus` with strict JSON parsing (`ThisMacVerifier.strictBool` / `strictInt`, non-negative `allow_count`, never reading tokens or individual login strings).
  - `MenuBarController.loadServerStatus(from:transport:)` fetches `GET /api/status` for the primary background server during refresh (ignoring errors/404s cleanly so older servers and transient failures fall back without surfacing an error) and respects task cancellation.
  - `MenuBarSnapshot.make(...)` prefers live `mcp_mode` and `tailscale` (`Tailnet: Off` or `Tailnet: Shared (N logins[, headers only])`) while the background server is running, falling back cleanly to `SharedConfig` / `Tailnet: Background server (ganymede.toml)` when stopped or connected to an older server.
- **Tests & docs:** Added unit tests in `MenuBarTests.swift` covering all four `mcp_mode` values, strict `tailscale` parsing and malformed-field rejection, `loadServerStatus` fallthrough, snapshot precedence/formatting/fallbacks, and `MenuBarController` refresh/clear/cancellation behavior; updated `docs/apps.md`.
