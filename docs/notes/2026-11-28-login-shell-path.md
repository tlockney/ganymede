## 2026-11-28, login-shell PATH for background servers (#999)

`ganymede serve`, `lab`, and `ui` now take `--path-from-login-shell`, and
`ganymede.toml` takes `path_from_login_shell = true` (off by default).
A background server started by launchd inherits only `/usr/bin:/bin:/usr/sbin:/sbin`,
so kernelspecs whose `argv` names an executable by bare name fail to start
under a background service even when they work from a terminal.

When enabled on Unix, `ganymede_server::login_path::apply_login_shell_path`
runs `$SHELL -l -c 'printf %s "$PATH"'` (`$SHELL` unset or empty falls back
to `/bin/zsh` on macOS and `/bin/sh` elsewhere) with stdin attached to
`/dev/null`, stderr discarded, and a 5 s timeout. A non-empty answer
becomes the server process's `PATH`, so kernels, terminals, and language
servers inherit it. A spawn failure, non-zero exit, timeout, empty answer,
NUL byte, or invalid UTF-8 keeps the inherited `PATH` and logs one warning
saying why. On non-Unix platforms (Windows), the option is ignored with one
warning. The `PATH` source (`PATH from login shell` or `PATH inherited`) is
logged once at info level at startup; the `PATH` value itself is never
logged.

`ganymede` adopts the login shell's `PATH` via `adopt_login_shell_path`
in `main` before any background thread starts — before both
`crash::maybe_start` (Sentry's transport thread) and Tokio's worker pool —
and `login_shell_path` joins its stdout reader thread before returning on
success, so `std::env::set_var("PATH", ...)` runs strictly single-threaded.
The returned `LoginPathOutcome` is logged right after logging is
initialized and server config is validated. An embedded server
(`ganymede-ffi`) is untouched because the host app manages its own
environment. The host stays language-agnostic: it only sets `PATH` and
names no interpreter.

Reading stdout on a helper thread bounded to 1 MiB while polling
`try_wait` against the deadline avoids both stdout pipe deadlocks and
hanging on a shell whose background grandchild keeps stdout open past the
timeout.

Tests: unit tests in `crates/ganymede-server/src/login_path.rs` exercise
fake executable shell scripts as `$SHELL` (success with argument and
closed-stdin checks, non-zero exit, timeout with a short test timeout,
empty output, missing binary, NUL byte rejection, and disabled mode)
without depending on the developer's own shell. `serve.rs` and `main.rs`
tests check config-file and CLI flag plumbing for `serve`, `lab`, and
`ui`. End-to-end subprocess tests in `crates/ganymede-cli/tests/cli.rs`
start `ganymede serve` with a fake `$SHELL` via `--path-from-login-shell`
and via `ganymede.toml`, confirm a kernelspec whose `argv` names a probe
command only on the login-shell `PATH` runs with that `PATH`, and confirm
the log reports the source without ever printing the `PATH` value.
