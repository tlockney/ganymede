## 2026-12-15, Shutdown notice and remote connection count (#1135)

Part of ganymede-ui#782. A clean stop now tells websocket clients at once, and
`/api/status` reports how many are from other machines.

- `connections.rs` is new. Every websocket route (kernel channels, document
  rooms, events, terminals, language servers, and the `/machines/{id}/` relay)
  takes a `ConnGuard` when it accepts a client. The guard counts the
  connection and uncounts it on drop, so a close, an error, a panic or an
  aborted task all balance. It also carries the stop signal.
- `serve_until` runs a callback at the first stop signal, before graceful
  shutdown. It prints `Stopping: ending N client connections and M kernels.`
  (`ganymede serve` only; an embedded server prints nothing) and calls
  `Connections::begin_shutdown`. Each handler then sends close 1001 `server
  shutting down` and waits up to 750 ms for the client's close, so the frame
  isn't lost to a reset. Kernels stop after the drain, as before, so clients
  hear first and nothing waits on a slow one for more than the drain.
- "Remote" is a peer that isn't loopback (IPv4 127/8, `::1`, IPv4-mapped
  loopback), or a request let in by tailnet identity, since `tailscale serve`
  connects from loopback. No peer address counts as remote, so the app warns
  rather than stays quiet. The relay's sockets are counted on both servers; on
  the machine's server they arrive from the app's server and count as remote
  there if that address isn't loopback.
- `remote_connections` is a new optional key on `StatusModel`, behind the same
  auth as the rest of `/api/status`. `connections` is unchanged.
- Tests: classification table, guard balance (panic, abort), shutdown reaching
  later guards, the message text; an integration test that a stop sends 1001 to
  an open room, kernel-channel and events socket; a silent client doesn't hold
  the stop up; remote count through real sockets, including an abrupt drop.
