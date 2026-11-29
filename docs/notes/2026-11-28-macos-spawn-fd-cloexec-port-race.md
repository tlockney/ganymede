## 2026-11-28, macOS spawn/CLOEXEC port race and serve test timeouts (#383)

Two mechanisms made parallel kernel launches (`parallel_starts_through_serve`
and sibling `parallel_starts`) vulnerable on macOS:

- **macOS `socket()` / `FD_CLOEXEC` inheritance race (`ganymede-kernel-host`).**
  Unlike Linux (`SOCK_CLOEXEC`), macOS creates TCP sockets with `FD_CLOEXEC`
  clear and sets it via `fcntl` afterward (`mio` and `std::net`). Under
  concurrent kernel starts, `spawn_tied_to_host` (`posix_spawn` on macOS) can
  run in the window between `socket()` and `fcntl(FD_CLOEXEC)` inside another
  task's `allocate_ports` bind. The child duplicates the shared kernel socket
  FD before the parent calls `fcntl(FD_CLOEXEC)`, `bind(port)`, `listen()`, and
  `close()`, leaving the sibling kernel holding an unreachable `LISTEN` socket
  on the new kernel's port (observed via `lsof` with `node` holding 6 `LISTEN`
  sockets and `cdp-node` dying with `EADDRINUSE` after 5 s). On non-Linux Unix,
  `bind_cloexec_listener` in `allocate_ports` now binds `std::net::TcpListener`
  under `SPAWN_FD_LOCK.read()` while `spawn_tied_to_host` takes
  `SPAWN_FD_LOCK.write()` around `cmd.spawn()`.
- **Serve test timeout and hidden server logs (`crates/ganymede-cli/tests/server.rs`).**
  `parallel_starts_through_serve` sends `execute_request` over WebSocket right
  after `POST /api/kernels` returns `201`, while `core.boot` runs with a 60 s
  `startup_timeout` and up to 3 attempts. `exchange_step`'s 60 s frame wait
  (`FRAME_SECS`) sat at `startup_timeout`, leaving no margin for slow starts or
  relaunches, and `start_ganymede_with` sent `ganymede serve` stderr to
  `/dev/null`. Raised `FRAME_SECS` to 90 s, reported closed WebSockets cleanly
  instead of unwrapping `None`, and captured `ganymede.log` on `Server` to
  dump when a test panics.
