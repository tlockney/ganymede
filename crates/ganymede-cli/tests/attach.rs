//! Integration tests for attaching `ganymede serve`, `ganymede ui`, and
//! `ganymede mcp` to an existing running Ganymede server (#1005).

mod common;

use common::*;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

/// Isolate a `ganymede` command to `state` so nothing touches the developer's
/// runtime, config, or data directories.
fn isolate(cmd: &mut Command, state: &Path) {
    cmd.env("JUPYTER_RUNTIME_DIR", state.join("runtime"))
        .env("JUPYTER_CONFIG_DIR", state.join("config"))
        .env("GANYMEDE_CONFIG_DIR", state.join("config"))
        .env("JUPYTER_DATA_DIR", state.join("data"))
        .env("GANYMEDE_DATA_DIR", state.join("ganymede-data"))
        .env_remove("GANYMEDE_MCP_SKILLS");
}

/// Start a real `ganymede serve` rooted at `root` in `state`'s runtime dir and
/// return `(child, base_url_without_token)`.
fn start_server(root: &Path, state: &Path, token: &str, extra: &[&str]) -> (KillOnDrop, String) {
    let mut args = vec!["serve", "--port", "0", "--token", token];
    args.extend_from_slice(extra);
    let mut cmd = ganymede(&args);
    cmd.arg("--root-dir")
        .arg(root)
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    isolate(&mut cmd, state);
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let url = line.trim().to_string();
    assert!(
        url.starts_with("http://127.0.0.1:"),
        "expected server URL on stdout, got {url:?}"
    );
    let base = url.split('?').next().unwrap().to_string();
    (child, base)
}

fn write_fake_ui(state: &Path, version: &str) {
    let dir = state.join("ganymede-data").join("ui").join(version);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(
        dir.join("index.html"),
        format!("<!doctype html><title>ganymede-ui {version}</title>"),
    )
    .unwrap();
}

fn write_info_0600(runtime: &Path, name: &str, value: &Value) -> PathBuf {
    std::fs::create_dir_all(runtime).unwrap();
    let path = runtime.join(name);
    std::fs::write(&path, serde_json::to_vec_pretty(value).unwrap()).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    path
}

fn count_jpserver_files(runtime: &Path) -> usize {
    std::fs::read_dir(runtime)
        .unwrap()
        .flatten()
        .filter(|e| {
            let n = e.file_name();
            let n = n.to_string_lossy();
            n.starts_with("jpserver-") && n.ends_with(".json")
        })
        .count()
}

#[test]
fn serve_attaches_to_running_server_for_root_and_subdir_without_leaking_token() {
    let root = tempfile::tempdir().unwrap();
    let sub = root.path().join("projects/alpha");
    std::fs::create_dir_all(&sub).unwrap();
    let state = tempfile::tempdir().unwrap();

    let token = "super-secret-serve-token";
    let (_server, base) = start_server(root.path(), state.path(), token, &[]);

    // Exact root match.
    let mut cmd = ganymede(&["serve", "--root-dir"]);
    cmd.arg(root.path());
    isolate(&mut cmd, state.path());
    let out = run_ok(cmd);
    assert_eq!(stdout(&out).trim(), base);
    assert!(
        !stdout(&out).contains(token),
        "stdout must never leak token: {}",
        stdout(&out)
    );
    assert!(
        stderr(&out).contains("attached to running Ganymede"),
        "{}",
        stderr(&out)
    );
    assert!(stderr(&out).contains(&base), "{}", stderr(&out));
    assert!(
        !stderr(&out).contains(token),
        "stderr must never leak token: {}",
        stderr(&out)
    );
    assert_eq!(count_jpserver_files(&state.path().join("runtime")), 1);

    // Subdirectory of root_dir also attaches.
    let mut cmd = ganymede(&["serve", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, state.path());
    let out = run_ok(cmd);
    assert_eq!(stdout(&out).trim(), base);
    assert!(
        stderr(&out).contains("attached to running Ganymede"),
        "{}",
        stderr(&out)
    );
    assert!(!stdout(&out).contains(token));
    assert!(!stderr(&out).contains(token));

    // When `mcp_enabled = true` is set in `ganymede.toml`, `serve` refuses to
    // attach to a running server without MCP and starts its own server.
    let mcp_cfg_dir = state.path().join("mcp-config");
    std::fs::create_dir_all(&mcp_cfg_dir).unwrap();
    std::fs::write(mcp_cfg_dir.join("ganymede.toml"), "mcp_enabled = true\n").unwrap();
    let mcp_err = state.path().join("serve-mcp-cfg.err");
    let mut cmd = ganymede(&[
        "serve",
        "--port",
        "0",
        "--token",
        "mcp-cfg-tok",
        "--root-dir",
    ]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(std::fs::File::create(&mcp_err).unwrap());
    isolate(&mut cmd, state.path());
    cmd.env("GANYMEDE_CONFIG_DIR", &mcp_cfg_dir);
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let mcp_base = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(
        mcp_base, base,
        "mcp_enabled = true in config must not attach to a non-MCP server"
    );
    let err = std::fs::read_to_string(&mcp_err).unwrap();
    assert!(err.contains("MCP is not enabled"), "{err}");
}

#[test]
fn serve_does_not_attach_outside_root_dir_and_own_server_bypasses_attach() {
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();

    let (_server, base1) = start_server(root.path(), state.path(), "tok1", &[]);

    // Outside root_dir starts its own server on a new port.
    let mut cmd = ganymede(&["serve", "--port", "0", "--token", "tok2", "--root-dir"]);
    cmd.arg(outside.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base2 = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(base2, base1, "outside root must start a separate server");
    assert_eq!(count_jpserver_files(&state.path().join("runtime")), 2);
    drop(child);

    // `--own-server` on the SAME root bypasses attach and starts a new server.
    let mut cmd = ganymede(&[
        "serve",
        "--own-server",
        "--port",
        "0",
        "--token",
        "tok3",
        "--root-dir",
    ]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base3 = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(base3, base1, "--own-server must start a separate server");
    assert!(line.contains("?token=tok3"), "{line}");
    assert!(
        state
            .path()
            .join("runtime")
            .join(format!("jpserver-{}.json", child.0.id()))
            .is_file(),
        "--own-server must write its own server info file"
    );
}

#[test]
fn serve_skips_stale_dead_pid_info_file() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let runtime = state.path().join("runtime");

    // Create a guaranteed-dead PID.
    let mut dead = Command::new(if cfg!(windows) { "cmd" } else { "true" })
        .spawn()
        .unwrap();
    let dead_pid = dead.id();
    let _ = dead.wait();

    write_info_0600(
        &runtime,
        &format!("jpserver-{dead_pid}.json"),
        &json!({
            "url": "http://127.0.0.1:1/",
            "pid": dead_pid,
            "root_dir": root.path(),
            "token": "stale",
            "ganymede_version": env!("CARGO_PKG_VERSION"),
            "version": "2.21.1",
        }),
    );

    let mut cmd = ganymede(&["serve", "--port", "0", "--token", "fresh", "--root-dir"]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert!(line.contains("?token=fresh"), "{line}");
}

#[test]
fn serve_refuses_attach_on_version_mismatch_with_warning() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let runtime = state.path().join("runtime");

    // Run a real server in a separate runtime dir, then advertise it in
    // `state`'s runtime dir with a mismatched `ganymede_version`.
    let other_state = tempfile::tempdir().unwrap();
    let other_tok = "mismatch-server-tok-999";
    let (server, base) = start_server(root.path(), other_state.path(), other_tok, &[]);
    write_info_0600(
        &runtime,
        &format!("jpserver-{}.json", server.0.id()),
        &json!({
            "url": base,
            "pid": server.0.id(),
            "root_dir": root.path(),
            "token": other_tok,
            "ganymede_version": "0.0.1",
            "version": "2.21.1",
        }),
    );

    let stderr_path = state.path().join("serve.err");
    let mut cmd = ganymede(&["serve", "--port", "0", "--token", "mine", "--root-dir"]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(std::fs::File::create(&stderr_path).unwrap());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let own_base = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(
        own_base, base,
        "must not attach to a mismatched server version"
    );
    let err = std::fs::read_to_string(&stderr_path).unwrap();
    assert!(err.contains("version mismatch"), "{err}");
    assert!(err.contains("0.0.1"), "{err}");
    assert!(err.contains(env!("CARGO_PKG_VERSION")), "{err}");
    assert!(
        !err.contains(other_tok),
        "must not leak server token: {err}"
    );
}

#[test]
fn ui_attaches_to_running_server_and_own_server_starts_dedicated_ui() {
    let root = tempfile::tempdir().unwrap();
    let sub = root.path().join("notebooks/team a");
    std::fs::create_dir_all(&sub).unwrap();
    let state = tempfile::tempdir().unwrap();
    write_fake_ui(state.path(), "0.17.0");

    let token = "ui-attach-secret";
    let (_server, base) = start_server(root.path(), state.path(), token, &[]);

    // `ganymede ui --no-browser` on a subdirectory prints the folder URL without token.
    let mut cmd = ganymede(&["ui", "--no-browser", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, state.path());
    let out = run_ok(cmd);
    assert_eq!(
        stdout(&out).trim(),
        format!("{base}?dir=notebooks%2Fteam%20a")
    );
    assert!(!stdout(&out).contains(token), "{}", stdout(&out));
    assert!(
        stderr(&out).contains("attached to running Ganymede"),
        "{}",
        stderr(&out)
    );
    assert!(!stderr(&out).contains(token), "{}", stderr(&out));

    // Exact root match prints base URL with no `?dir=`.
    let mut cmd = ganymede(&["ui", "--no-browser", "--root-dir"]);
    cmd.arg(root.path());
    isolate(&mut cmd, state.path());
    let out = run_ok(cmd);
    assert_eq!(stdout(&out).trim(), base);

    // `--own-server` bypasses attach and starts a dedicated UI server.
    let mut cmd = ganymede(&[
        "ui",
        "--own-server",
        "--no-browser",
        "--port",
        "0",
        "--token",
        "dedicated-ui",
        "--root-dir",
    ]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let ui_base = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(
        ui_base, base,
        "--own-server must start a separate UI server"
    );
    assert!(line.contains("?token=dedicated-ui"), "{line}");
}

#[test]
fn ui_refuses_attach_on_version_mismatch() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    write_fake_ui(state.path(), "0.17.0");

    let other_state = tempfile::tempdir().unwrap();
    let (server, base) = start_server(root.path(), other_state.path(), "secret", &[]);
    write_info_0600(
        &state.path().join("runtime"),
        &format!("jpserver-{}.json", server.0.id()),
        &json!({
            "url": base,
            "pid": server.0.id(),
            "root_dir": root.path(),
            "token": "secret",
            "ganymede_version": "0.0.1",
            "version": "2.21.1",
        }),
    );

    let stderr_path = state.path().join("ui.err");
    let mut cmd = ganymede(&[
        "ui",
        "--no-browser",
        "--port",
        "0",
        "--token",
        "fresh-ui",
        "--root-dir",
    ]);
    cmd.arg(root.path())
        .stdout(Stdio::piped())
        .stderr(std::fs::File::create(&stderr_path).unwrap());
    isolate(&mut cmd, state.path());
    let mut child = KillOnDrop(cmd.spawn().unwrap());
    let mut line = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let own_base = line.trim().split('?').next().unwrap().to_string();
    assert_ne!(own_base, base);
    let err = std::fs::read_to_string(&stderr_path).unwrap();
    assert!(err.contains("version mismatch"), "{err}");
    assert!(err.contains("0.0.1"), "{err}");
}

/// Minimal stdio MCP handshake + `notebooks_list` returning `(tool_text, stderr)`.
fn run_mcp_list(mut cmd: Command) -> (String, String) {
    let mut child: Child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout_lines = BufReader::new(child.stdout.take().unwrap()).lines();

    let send = |stdin: &mut std::process::ChildStdin, v: Value| {
        writeln!(stdin, "{v}").unwrap();
        stdin.flush().unwrap();
    };
    send(
        &mut stdin,
        json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "attach-test", "version": "1"}
            }
        }),
    );
    let _init = stdout_lines.next().expect("initialize reply").unwrap();
    send(
        &mut stdin,
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    );
    send(
        &mut stdin,
        json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {"name": "notebooks_list", "arguments": {}}
        }),
    );
    let reply_line = stdout_lines.next().expect("tools/call reply").unwrap();
    let reply: Value = serde_json::from_str(&reply_line).unwrap();
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "mcp exited {:?}", output.status);
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    let err = String::from_utf8_lossy(&output.stderr).into_owned();
    (text, err)
}

#[test]
fn mcp_attaches_with_clear_message_supports_mcp_token_and_handles_disabled_and_mismatch() {
    let root = tempfile::tempdir().unwrap();
    let sub = root.path().join("sub");
    std::fs::create_dir_all(&sub).unwrap();
    std::fs::write(
        sub.join("demo.ipynb"),
        r#"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#,
    )
    .unwrap();

    // 1. Server with MCP enabled + dedicated `mcp_token` in config.
    let state = tempfile::tempdir().unwrap();
    let config_dir = state.path().join("config");
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("ganymede.toml"),
        "mcp_enabled = true\nmcp_token = \"dedicated-mcp-secret\"\n",
    )
    .unwrap();
    let (server, base) = start_server(root.path(), state.path(), "server-secret", &[]);

    // Attach via normal server info file -> prints clear attach message on stderr without token.
    let mut cmd = ganymede(&["mcp", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, state.path());
    let (text, err) = run_mcp_list(cmd);
    assert_eq!(text, "demo.ipynb\n");
    assert!(err.contains("attached to running Ganymede"), "{err}");
    assert!(err.contains(&base), "{err}");
    assert!(!err.contains("server-secret"), "must not leak token: {err}");

    // Also test a `0600` server info file carrying only `mcp_token` (as the Mac app writes).
    let mcp_only_state = tempfile::tempdir().unwrap();
    write_info_0600(
        &mcp_only_state.path().join("runtime"),
        &format!("jpserver-{}.json", server.0.id()),
        &json!({
            "url": base,
            "pid": server.0.id(),
            "root_dir": root.path(),
            "mcp_token": "dedicated-mcp-secret",
            "ganymede_version": env!("CARGO_PKG_VERSION"),
            "version": "2.21.1",
        }),
    );
    let mut cmd = ganymede(&["mcp", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, mcp_only_state.path());
    let (text, err) = run_mcp_list(cmd);
    assert_eq!(text, "demo.ipynb\n");
    assert!(err.contains("attached to running Ganymede"), "{err}");
    assert!(
        !err.contains("dedicated-mcp-secret"),
        "must not leak mcp_token: {err}"
    );

    // 2. `--own-server` bypasses attach (no "attached to running Ganymede" message).
    let mut cmd = ganymede(&["mcp", "--own-server", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, state.path());
    let (text, err) = run_mcp_list(cmd);
    assert_eq!(text, "demo.ipynb\n");
    assert!(!err.contains("attached to running Ganymede"), "{err}");

    // 3. Version mismatch warns and starts its own server.
    let mismatch_state = tempfile::tempdir().unwrap();
    write_info_0600(
        &mismatch_state.path().join("runtime"),
        &format!("jpserver-{}.json", server.0.id()),
        &json!({
            "url": base,
            "pid": server.0.id(),
            "root_dir": root.path(),
            "token": "server-secret",
            "ganymede_version": "0.0.1",
            "version": "2.21.1",
        }),
    );
    let mut cmd = ganymede(&["mcp", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, mismatch_state.path());
    let (text, err) = run_mcp_list(cmd);
    assert_eq!(text, "demo.ipynb\n");
    assert!(err.contains("version mismatch"), "{err}");
    assert!(!err.contains("attached to running Ganymede"), "{err}");
    drop(server);

    // 4. Running server with MCP disabled: reports clearly and starts own server.
    let no_mcp_state = tempfile::tempdir().unwrap();
    let (_no_mcp_server, _base2) = start_server(root.path(), no_mcp_state.path(), "tok", &[]);
    let mut cmd = ganymede(&["mcp", "--root-dir"]);
    cmd.arg(&sub);
    isolate(&mut cmd, no_mcp_state.path());
    let (text, err) = run_mcp_list(cmd);
    assert_eq!(text, "demo.ipynb\n");
    assert!(err.contains("MCP is not enabled"), "{err}");
    assert!(!err.contains("attached to running Ganymede"), "{err}");
}

/// `serve --role background` serves `/mcp` when the config doesn't set
/// `mcp_enabled`, so `ganymede mcp` joins it; `mcp_enabled = false` keeps it
/// off, and a server without the role is off as before (#1114).
#[test]
fn mcp_joins_the_background_server_unless_config_turns_mcp_off() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("demo.ipynb"),
        r#"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#,
    )
    .unwrap();
    let join = |config: Option<&str>, extra: &[&str]| {
        let state = tempfile::tempdir().unwrap();
        if let Some(config) = config {
            let dir = state.path().join("config");
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("ganymede.toml"), config).unwrap();
        }
        let (_server, _base) = start_server(root.path(), state.path(), "tok", extra);
        let mut cmd = ganymede(&["mcp", "--root-dir"]);
        cmd.arg(root.path());
        isolate(&mut cmd, state.path());
        let (text, err) = run_mcp_list(cmd);
        assert_eq!(text, "demo.ipynb\n", "{err}");
        err
    };
    let background = ["--own-server", "--role", "background"];
    let err = join(None, &background);
    assert!(err.contains("attached to running Ganymede"), "{err}");
    let err = join(Some("mcp_enabled = false\n"), &background);
    assert!(err.contains("MCP is not enabled"), "{err}");
    assert!(!err.contains("attached to running Ganymede"), "{err}");
    let err = join(None, &["--own-server", "--role", "other"]);
    assert!(err.contains("MCP is not enabled"), "{err}");
    let err = join(None, &[]);
    assert!(err.contains("MCP is not enabled"), "{err}");
}

#[test]
fn serve_role_flag_writes_role_in_info_file_and_omits_when_unset() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();

    // Without `--role`, `jpserver-<pid>.json` omits `"role"`.
    let (plain_server, _base1) = start_server(root.path(), state.path(), "tok-plain", &[]);
    let plain_path = state
        .path()
        .join("runtime")
        .join(format!("jpserver-{}.json", plain_server.0.id()));
    let plain_json: Value = serde_json::from_slice(&std::fs::read(&plain_path).unwrap()).unwrap();
    assert!(
        plain_json.get("role").is_none(),
        "plain server must omit role: {plain_json}"
    );

    // With `--role background`, `jpserver-<pid>.json` records `"role": "background"`.
    let (bg_server, _base2) = start_server(
        root.path(),
        state.path(),
        "tok-bg",
        &["--own-server", "--role", "background"],
    );
    let bg_path = state
        .path()
        .join("runtime")
        .join(format!("jpserver-{}.json", bg_server.0.id()));
    let bg_json: Value = serde_json::from_slice(&std::fs::read(&bg_path).unwrap()).unwrap();
    assert_eq!(bg_json["role"], "background");

    drop(bg_server);
    drop(plain_server);

    // Invalid roles fail CLI parsing cleanly before starting a server.
    for bad in ["", "bad/role", "has space", "café", &"a".repeat(65)] {
        let mut cmd = ganymede(&["serve", "--role", bad, "--port", "0"]);
        isolate(&mut cmd, state.path());
        let out = cmd.output().unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            !out.status.success(),
            "role {bad:?} should be rejected by CLI parser"
        );
        assert!(
            stderr.to_ascii_lowercase().contains("role"),
            "expected role validation error for {bad:?}, got: {stderr}"
        );
    }
}
