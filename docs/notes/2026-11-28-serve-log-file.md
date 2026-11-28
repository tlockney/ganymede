## 2026-11-28, optional log file expansion, permissions, and config key (#1003)

Follow-up from `tlockney/ganymede-ui#912` (PR #921), part of #965 §4.

`ganymede serve` (along with `lab` and `ui`, which share `ServeArgs`)
already accepted `--log-file <FILE>`, but opened the path literally
without creating parent directories or setting private permissions, and
had no matching `log_file` key in `ganymede.toml`. That blocked a sealed
macOS `SMAppService` LaunchAgent plist from passing
`--log-file ~/Library/Logs/Ganymede/server.log` without hardcoding a
username.

Changes:

- **`Config::log_file` (`crates/ganymede-server/src/config.rs`)**:
  optional `PathBuf` key in `ganymede.toml`, defaulting to `None`
  (stderr). `ServeArgs::into_config_with` overrides it from `--log-file`,
  with an empty `--log-file ""` resetting it to `None`.
- **`expand_home`, `resolve_log_file`, and `open_log_file`
  (`crates/ganymede-server/src/serve.rs`)**:
  - Leading `~` / `~/` expands against `dirs::home_dir()`; `~user/...`
    and non-leading `~` stay literal, and a missing/empty home directory
    returns a clear error.
  - Missing parent directories are created recursively (`0700` on Unix),
    leaving already-existing parent directories' modes untouched.
  - The log file is opened with `create(true).append(true)` and mode
    `0600` on Unix.
  - `init_logging_with` resolves `--log-file` first, then `log_file` from
    `--config` or `default_config()` (returning `None` on missing or
    invalid config so `into_config` reports the error cleanly after
    logging is initialized).
  - Non-server commands (`ServeArgs` is `None`) continue logging to
    stderr unchanged.
- **Docs (`docs/reference.md`)**: documented `log_file`, `--log-file ""`,
  leading `~/` expansion, `0700` parent directories, and `0600` file
  mode under `## Logging` and the `ganymede.toml` reference with an
  `**Unreleased.**` note.

Tests:

- Unit (`crates/ganymede-server/src/serve.rs`):
  `expand_home_expands_leading_tilde_only`,
  `open_log_file_creates_private_parent_and_appends`,
  `resolve_log_file_uses_flag_then_config_and_empty_flag_disables`.
- CLI integration (`crates/ganymede-cli/tests/cli.rs`):
  `serve_writes_logs_to_tilde_log_file_from_flag_and_config` verifies
  `--log-file ~/Library/Logs/Ganymede/server.log` (`0700` dir, `0600`
  file, real log lines, no ANSI escapes, empty stderr), `log_file` in
  `ganymede.toml` appending to the same file, and `--log-file ""`
  returning logs to stderr.
- Docs checks: `cargo test -p ganymede-cli --bin ganymede reference` and
  `node docs/scripts/check-unreleased.mjs`.
