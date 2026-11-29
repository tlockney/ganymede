## 2026-11-29, Connect to a machine over an SSH tunnel (#707)

Added SSH-tunneled connected machines on Mac, iPad, and iPhone so any existing
SSH remote can mount a remote host's loopback `ganymede serve` under
`/machines/{id}/` without exposing the server on the network or entering a
URL or token by hand.

### What was built

- **Remote model & UI (`Remote.swift`, `RemotesView.swift`)**: Added optional
  `Remote.SSHTunnel` (`autoStartServer`) with full Codable backwards
  compatibility for previously saved remotes, strict SSH host/user/port
  validation, and Settings › Remotes toggles plus live tunnel status and a
  manual Retry action.
- **Discovery, escaping, and reconnect state machine (`SSHTunnel.swift`)**:
  Runs a fixed, shell-agnostic discovery command over SSH (`ganymede info
--json` plus live `kill -0`-verified `jpserver-*.json` files in
  `runtime_dir`), validates loopback-only targets, keeps discovered tokens in
  memory only (redacting them from descriptions and errors), optionally starts
  a detached loopback `ganymede serve` (passing validated `startFolder` only as
  a single-quoted positional argument), and reconnects with capped exponential
  backoff (`1s`–`30s`, resetting after a stable connection). Unmounts from
  `ServerHost` before closing the local listening socket so a freed ephemeral
  port can never receive a remote token while still mounted.
- **Platform connectors (`MacSSHTunnelConnector.swift`, `IOSSSHTunnelConnector.swift`)**:
  Reused the existing SSH stack with zero new dependencies — `/usr/bin/ssh`
  ControlMaster (`-M -N` + `-O forward -L 127.0.0.1:<local>:<remote>`) on macOS
  and `swift-nio-ssh` (`exec` + `direct-tcpip` bound strictly to `127.0.0.1:0`
  on the SSH channel's `EventLoop`) on iOS.
- **App & iOS lifecycle (`AppModel.swift`, `Place.swift`, `PlaceReachability.swift`, `ContentView.swift`)**:
  Wired tunneled remotes into `MachineMounts`, `Place`, and server terminals,
  kept them out of `KernelLocations` and `ThisMacServers`, added reachability
  rechecks on reconnect and unhealthy-server recovery, and paused/resumed iOS
  tunnels cleanly across `scenePhase` background/foreground transitions (after
  background notebook saves complete).

### What was learned

- `ganymede info --json` reports `runtime_dir` rather than the running server's
  port/token directly, while running `ganymede serve` instances write
  `jpserver-<pid>.json` (mode `0600`) in `runtime_dir` (and the Mac app's
  embedded server marks its file with `ganymede_app: true`). Combining
  `ganymede info --json` with reading live non-app `jpserver-*.json` entries in
  one fixed SSH command works against current `ganymede` releases and remains
  compatible if a future `ganymede info --json` embeds server entries directly.
- On macOS, passing `-o ClearAllForwardings=yes -o GatewayPorts=no` on both the
  ControlMaster (`-M -N`) and `exec` calls (alongside `-o ControlPersist=no`,
  `-o ConnectTimeout=15`, and an owner-only `0700` control socket), plus
  `-F /dev/null -o GatewayPorts=no` on `-O forward` and `-O check` mux client
  requests, keeps `~/.ssh/config` `HostName`/`ProxyJump`/agent support on the
  master connection while preventing `~/.ssh/config` `LocalForward`,
  `RemoteForward`, `DynamicForward`, or `GatewayPorts yes` from leaking into
  Ganymede's tunnel.
- On iOS, `IOSSSHTunnelConnector` shares the `swift-nio-ssh` authentication,
  host-key TOFU, and error handlers with `SSHTerminalTransport`, keeps its
  `127.0.0.1:0` listener bound across unexpected parent channel drops until
  `SSHTunnelManager` unmounts `/machines/{id}/`, and waits for all iPad scenes'
  background saves to finish before pausing shared tunnels.
