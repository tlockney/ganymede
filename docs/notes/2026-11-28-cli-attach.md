## 2026-11-28, attach serve, ui, and mcp to a running server (#1005)

`ganymede serve`, `ganymede ui`, and `ganymede mcp` now discover and attach
to a running Ganymede server whose `root_dir` contains the target folder,
with a version check and `--own-server` to keep today's dedicated-server
behaviour. This is part of #965 §4 (one server per Mac).

Discovery lives in a new module, `crates/ganymede-cli/src/attach.rs`, so
`serve`, `ui`, `mcp`, `mcp call`, and `mcp watch` all share one discovery
and validation path while keeping `ganymede-server` free of HTTP client
dependencies.

### Security and validation

Before attaching to any `jpserver-<pid>.json` in `JUPYTER_RUNTIME_DIR`:

- The file must be a regular file (never a symlink) owned by the current
  user with owner-only permissions (`mode & 0o077 == 0` on Unix), verified
  on both `symlink_metadata` and the opened file descriptor, and capped at
  64 KiB.
- Non-Ganymede `jupyter_server` info files (lacking `ganymede_version` and
  `ganymede_app`) are skipped.
- `pid` must be positive and alive (`kill(pid, 0)` on Unix); stale files
  left by dead processes are skipped without making any network request.
- `url` must be a loopback `http://` or `https://` URL (`localhost`,
  `127.0.0.0/8`, or `[::1]`) with an explicit non-zero port and no
  userinfo, query, or fragment. Probes disable HTTP proxies and redirects
  and use a 2 s timeout.
- Both `target_dir` and `root_dir` are canonicalized before checking
  `target.starts_with(&server_root)`, handling symlinks and preventing
  sibling-prefix false matches. When multiple live servers cover the
  folder, the deepest `root_dir` (and newest info file on a tie) wins.
- After confirming liveness on `GET /api`, the server's `ganymede_version`
  (and `GET /api/update`'s `running` base version when reachable) must
  match `env!("CARGO_PKG_VERSION")`. On mismatch, the CLI refuses to attach
  and prints a warning to stderr naming both versions before starting its
  own server.

### Command behaviour

- `ganymede serve`: attaches when `GET /api/status` succeeds with the info
  file's token (and `/mcp` is enabled when `--mcp` is passed), prints the
  attach message on stderr and the server's unauthenticated base URL on
  stdout, and exits `0`. Tokens are never written to stdout or stderr.
- `ganymede ui`: attaches via the same API probe, prints the attach
  message on stderr and the target-folder URL (`/?dir=...` for
  subdirectories, without any token) on stdout, opens the browser via an
  atomic `0600` redirect page (`ganymede-attach-<pid>-open.html`) in the
  runtime dir unless `--no-browser` or `--no-redirect-file` is set, and
  exits `0`.
- `ganymede mcp`: attaches using `mcp_token` from the `0600` info file
  when present, falling back to `token`, and prints the attach message to
  stderr (leaving stdout exclusively for JSON-RPC). When a covering server
  has MCP disabled or lacks a valid MCP token, it reports why on stderr
  and falls back to its own in-process server.
- `--own-server` is available on `serve`, `ui`, and `mcp` to bypass
  discovery and always start a dedicated server.

### Tests

- Unit tests in `crates/ganymede-cli/src/attach.rs` cover loopback URL
  validation, display/open URL token handling, `0600` redirect file
  generation, symlink and canonical path containment, rejecting outside
  paths, dead PIDs, non-Ganymede servers, wide-permission or symlinked
  info files, version mismatches (both info file and live `/api/update`),
  `mcp_token` handling, MCP-disabled reporting, and deepest-root priority.
- Integration tests in `crates/ganymede-cli/tests/attach.rs` exercise real
  `ganymede serve`, `ganymede ui`, and `ganymede mcp` binaries for attach,
  subdirectory attach, outside-root non-attach, stale dead-PID skipping,
  version mismatch refusal, MCP-disabled fallback, `mcp_token`-only info
  files, no token leakage, and `--own-server`.
