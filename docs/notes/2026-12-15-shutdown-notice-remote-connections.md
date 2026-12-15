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
  hear first. After the drain the stop waits until no websocket is open,
  at most 2 s (`CLOSE_WAIT`, a `Notify` woken by each guard's drop; a second
  stop signal cuts it short): the handlers write their close frames on their
  own tasks, and `ganymede serve` and the FFI drop the runtime right after
  `run_with` returns, which lost frames before. Axum's graceful shutdown
  doesn't wait for upgraded connections.
- "Remote" is a peer that isn't loopback (IPv4 127/8, `::1`, IPv4-mapped
  loopback), a request let in by tailnet identity (`tailscale serve` connects
  from loopback), a loopback request carrying `Tailscale-User-Login` whatever
  the allow list says, or, with `trust_xheaders`, one whose first
  `X-Forwarded-For` hop isn't loopback (or isn't an address). No peer address
  counts as remote, so the app warns rather than stays quiet. An SSH port
  forward can't be told apart and counts as local. The relay's sockets are counted on both servers; on
  the machine's server they arrive from the app's server and count as remote
  there if that address isn't loopback.
- `remote_connections` is a new optional key on `StatusModel`, behind the same
  auth as the rest of `/api/status`. `connections` is unchanged.
- The events socket and `go_away` share one bounded close (`go_away` is
  generic over the stream); the relay sends its two closes at once, each
  bounded.
- Tests: classification tables (peer, tailnet, headers), guard balance (panic,
  abort), `wait_closed`, `go_away` against a silent and a stuck client; every
  websocket route (channels, room, events, terminal, LSP, `/machines/` relay)
  counts a remote peer and not a loopback one, and gets 1001 on a stop; a
  clean stop over `run_with` reaches room, kernel and events sockets, also
  with the runtime dropped at once; a silent client holds the stop up only
  for the handlers' own bound; `ganymede serve` on SIGTERM prints the
  `Stopping:` line and sends the close.
