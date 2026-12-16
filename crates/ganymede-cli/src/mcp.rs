//! `ganymede mcp`: the server's MCP tools (`/mcp`) over stdio, for agents
//! that start MCP servers as subprocesses (Claude Code, Codex, Cursor).
//!
//! It forwards each JSON-RPC message on stdin to a server's `/mcp` and
//! writes the answers to stdout, so the agent's edits go through the same
//! document rooms as a person's JupyterLab or ganymede-ui. The server is
//! `--server`, else a running one (from its `jpserver-<pid>.json`) whose
//! root holds the root dir and that serves `/mcp`, else one started in this
//! process on a loopback port with a token of its own.
//!
//! A server of its own is announced in `ganymede-mcp-<pid>.json` in the
//! Jupyter runtime dir while it runs, for `ganymede mcp call` only: other
//! `ganymede mcp` processes don't use it, since it stops with its agent.
//!
//! `ganymede mcp call TOOL [ARGS]` calls one tool on the server
//! `ganymede mcp` would use, for scripts and agent hooks, and prints its
//! text. `ganymede mcp watch` keeps running and prints a line for each
//! new request a person writes to the agent in a notebook, for a plugin
//! monitor that wakes the agent.

use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

#[derive(clap::Args)]
#[command(args_conflicts_with_subcommands = false)]
pub struct McpArgs {
    #[command(subcommand)]
    pub cmd: Option<McpCmd>,
    /// The notebooks' directory. Default: the current directory.
    #[arg(long, global = true)]
    pub root_dir: Option<PathBuf>,
    /// Use this server (its URL with the base URL, such as
    /// `http://localhost:8888/`) instead of finding one.
    #[arg(long, value_name = "URL", global = true)]
    pub server: Option<String>,
    /// The token for `--server`.
    #[arg(long, env = "JUPYTER_TOKEN", hide_env_values = true, global = true)]
    pub token: Option<String>,
    /// Start a server in this process even when one is running.
    #[arg(long)]
    pub own_server: bool,
    /// Read notebooks only: no edits, no execution. Implies --own-server.
    #[arg(long)]
    pub read_only: bool,
    /// Edit notebooks but run no code. Implies --own-server.
    #[arg(long)]
    pub no_execute: bool,
    /// Send images in outputs to the model. Implies --own-server.
    #[arg(long)]
    pub images: bool,
    /// Kernelspec for new notebooks, on a server this command starts.
    #[arg(long, value_name = "NAME")]
    pub default_kernel: Option<String>,
}

#[derive(clap::Subcommand)]
pub enum McpCmd {
    /// Call one tool and print its text, for scripts and agent hooks.
    ///
    /// Uses `--server`, else a running `ganymede serve --mcp` whose root
    /// holds the root dir, else a server a `ganymede mcp` started for
    /// itself there (the most recent). Starts none: with no server it
    /// fails. Exits 1 when the tool reports an error.
    Call(CallArgs),
    /// Print each request a person writes to the agent, and keep running.
    ///
    /// For a Claude Code plugin monitor, which passes each line to the
    /// agent.
    /// Asks the server `call` would use for its open requests (Markdown
    /// cells starting `@agent` or `@` and the client's name, written by a
    /// person and not yet answered) every `--every` seconds, and prints a
    /// request once its text has stayed the same for `--settle` seconds,
    /// so a person still typing isn't interrupted. Waits for a server
    /// when there is none.
    Watch(WatchArgs),
}

#[derive(clap::Args)]
pub struct WatchArgs {
    /// The agent's client name: requests may name it (`@claude` for
    /// `claude-code`).
    #[arg(long, default_value = "claude-code")]
    pub client: String,
    /// Seconds between checks.
    #[arg(long, default_value_t = 2)]
    pub every: u64,
    /// Seconds a request (or, with `--edits`, a notebook's edits) must stay
    /// unchanged before it is printed.
    #[arg(long, default_value_t = 3)]
    pub settle: u64,
    /// Also print a line when a person's edits to a notebook settle (a
    /// spike, off by default).
    #[arg(long)]
    pub edits: bool,
}

#[derive(clap::Args)]
pub struct CallArgs {
    /// The tool, such as `notebook_read`.
    pub tool: String,
    /// Its arguments, as a JSON object.
    #[arg(default_value = "{}")]
    pub args: String,
    /// The client name the server records in provenance.
    #[arg(long, default_value = "ganymede-mcp-call")]
    pub client: String,
}

/// A server's `/mcp` endpoint and token.
#[derive(Clone, PartialEq, Eq)]
struct Endpoint {
    url: String,
    token: Option<String>,
    /// The agent's folder relative to the server's root, when the server
    /// is rooted above it: sent on `initialize` so the agent's relative
    /// paths start there (`ganymede_server::mcp::DIR_META`).
    dir: Option<String>,
}

/// Convert a discovered running server into an MCP [`Endpoint`].
fn endpoint_from_server(server: crate::attach::RunningServer) -> Endpoint {
    let token = server.mcp_auth_token().map(str::to_string);
    Endpoint {
        url: mcp_url(&server.url),
        token,
        dir: server.dir,
    }
}

pub async fn run(
    args: McpArgs,
    kernelspec_roots: &[PathBuf],
    startup_timeout: Option<u64>,
) -> Result<()> {
    let root = match &args.root_dir {
        Some(r) => r.clone(),
        None => std::env::current_dir()?,
    };
    let root = root
        .canonicalize()
        .with_context(|| format!("root dir {}", root.display()))?;
    if let Some(McpCmd::Watch(w)) = &args.cmd {
        let (server, token) = (args.server.clone(), args.token.clone());
        let (client, every, settle, edits) = (w.client.clone(), w.every.max(1), w.settle, w.edits);
        let (stop_tx, stop_rx) = std::sync::mpsc::channel();
        let mut watching = tokio::task::spawn_blocking(move || {
            watch(
                &root, server, token, &client, every, settle, edits, &stop_rx,
            )
        });
        tokio::select! {
            r = &mut watching => return r?,
            code = stop_signal() => {
                let _ = stop_tx.send(());
                let _ = tokio::time::timeout(std::time::Duration::from_secs(3), watching).await;
                std::process::exit(code);
            }
        }
    }
    if let Some(McpCmd::Call(call_args)) = &args.cmd {
        let (at, server, token) = (root.clone(), args.server.clone(), args.token.clone());
        let ep = tokio::task::spawn_blocking(move || {
            endpoint_with_warnings(&at, server.as_deref(), token.as_ref(), true)
        })
        .await?;
        let Some(ep) = ep else {
            bail!(
                "no server for {}: start `ganymede serve --mcp`, or an agent's `ganymede mcp`",
                root.display()
            );
        };
        let (tool, client) = (call_args.tool.clone(), call_args.client.clone());
        let tool_args: Value =
            serde_json::from_str(&call_args.args).context("ARGS must be a JSON object")?;
        if !tool_args.is_object() {
            bail!("ARGS must be a JSON object");
        }
        let (text, is_error) =
            tokio::task::spawn_blocking(move || call(&ep, &client, &tool, tool_args)).await??;
        print!("{text}");
        if !text.ends_with('\n') {
            println!();
        }
        if is_error {
            std::process::exit(1);
        }
        return Ok(());
    }
    let own = args.own_server || args.read_only || args.no_execute || args.images;
    if let Some(server) = &args.server {
        if own {
            bail!("--server can't be combined with --own-server, --read-only, --no-execute or --images: a running server's own settings apply");
        }
        let ep = Endpoint {
            url: mcp_url(server),
            token: args.token.clone(),
            dir: None,
        };
        return tokio::task::spawn_blocking(move || proxy(ep)).await?;
    }
    let mut not_joined = None;
    if !own {
        let outcome = tokio::task::spawn_blocking({
            let root = root.clone();
            move || crate::attach::discover_mcp(&root)
        })
        .await?;
        match outcome {
            crate::attach::DiscoverOutcome::Attach(server) => {
                eprintln!("{}", crate::attach::attached_message("mcp", &server));
                let ep = endpoint_from_server(server);
                return tokio::task::spawn_blocking(move || proxy(ep)).await?;
            }
            crate::attach::DiscoverOutcome::None {
                mismatched,
                mcp_unavailable,
            } => {
                crate::attach::warn_not_attached("mcp", &mismatched, &mcp_unavailable);
                not_joined = crate::attach::not_joined_note(&mismatched, &mcp_unavailable);
            }
        }
    }

    // A server of our own, stopped when stdin closes.
    let mut cfg = ganymede_server::serve::ServeArgs {
        root_dir: Some(root.clone()),
        default_kernel: args.default_kernel.clone(),
        kernelspec_root: kernelspec_roots.to_vec(),
        ..Default::default()
    }
    .into_config()?;
    cfg.ip = "127.0.0.1".into();
    cfg.port = 0;
    cfg.base_url = "/".into();
    cfg.token = Some(uuid::Uuid::new_v4().simple().to_string());
    cfg.allow_remote_access = Some(false);
    cfg.mcp_enabled = true;
    cfg.mcp_read_only = args.read_only;
    cfg.mcp_no_execute = args.no_execute;
    cfg.mcp_images = args.images;
    cfg.mcp_not_joined = not_joined;
    cfg.quiet = true;
    if let Some(t) = startup_timeout {
        cfg.startup_timeout_secs = t;
    }
    let token = cfg.token.clone();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(2);
    let (url_tx, url_rx) = tokio::sync::oneshot::channel::<String>();
    let startup = ganymede_server::serve::Startup {
        stop: Some(stop_rx),
        on_listening: Some(Box::new(move |url: &str| {
            let _ = url_tx.send(url.to_string());
        })),
        ..Default::default()
    };
    let mut server = tokio::spawn(ganymede_server::serve::run_with(cfg, startup));
    let url = tokio::select! {
        url = url_rx => url.context("the server stopped before listening")?,
        r = &mut server => {
            r??;
            bail!("the server stopped before listening");
        }
    };
    // `http://127.0.0.1:PORT/?token=...`
    let base = url.split('?').next().unwrap_or(&url).to_string();
    let ep = Endpoint {
        url: mcp_url(&base),
        token,
        dir: None,
    };
    let announced = announce(&base, ep.token.as_deref(), root);
    let proxying = tokio::task::spawn_blocking(move || proxy(ep));
    // Ctrl-C or SIGTERM stops the server too, which saves open notebooks
    // and shuts its kernels down; stdin closing does the same.
    let r = tokio::select! {
        r = proxying => Ok(r?),
        code = stop_signal() => Err(code),
    };
    if let Some(f) = &announced {
        let _ = std::fs::remove_file(f);
    }
    let _ = stop_tx.send(()).await;
    server.await??;
    match r {
        Ok(r) => r,
        // The proxy thread is still reading stdin, which would keep the
        // runtime from shutting down.
        Err(code) => std::process::exit(code),
    }
}

/// The first Ctrl-C (130), or on Unix SIGTERM (143) or SIGHUP (129).
async fn stop_signal() -> i32 {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let (Ok(mut term), Ok(mut hup)) = (
            signal(SignalKind::terminate()),
            signal(SignalKind::hangup()),
        ) else {
            return std::future::pending().await;
        };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => 130,
            _ = term.recv() => 143,
            _ = hup.recv() => 129,
        }
    }
    #[cfg(not(unix))]
    {
        if tokio::signal::ctrl_c().await.is_err() {
            return std::future::pending().await;
        }
        130
    }
}

/// Writes `ganymede-mcp-<pid>.json` (`url`, `token`, `root_dir`, `pid`),
/// readable only by the user, for [`find_own`]. Best effort.
fn announce(base: &str, token: Option<&str>, root: PathBuf) -> Option<PathBuf> {
    let dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    let path = dir.join(format!("ganymede-mcp-{}.json", std::process::id()));
    let info = json!({"url": base, "token": token, "root_dir": root, "pid": std::process::id()});
    let write = || -> std::io::Result<()> {
        std::fs::create_dir_all(&dir)?;
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
        opts.open(&path)?.write_all(info.to_string().as_bytes())
    };
    match write() {
        Ok(()) => Some(path),
        Err(e) => {
            tracing::debug!("announcing the server in {}: {e}", path.display());
            None
        }
    }
}

/// A server a `ganymede mcp` started for itself, whose root holds `root`
/// and that still answers: the deepest root, then the newest.
fn find_own(root: &Path) -> Option<Endpoint> {
    let dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    let mut found: Vec<((usize, std::time::SystemTime), Endpoint)> = Vec::new();
    for entry in std::fs::read_dir(&dir).ok()?.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !(name.starts_with("ganymede-mcp-") && name.ends_with(".json")) {
            continue;
        }
        let Ok(info) = std::fs::read_to_string(entry.path())
            .map_err(|_| ())
            .and_then(|t| serde_json::from_str::<Value>(&t).map_err(|_| ()))
        else {
            continue;
        };
        let (Some(url), Some(server_root)) = (info["url"].as_str(), info["root_dir"].as_str())
        else {
            continue;
        };
        if let Some(pid) = info["pid"].as_u64().and_then(|p| u32::try_from(p).ok()) {
            if !crate::attach::pid_is_alive(pid) {
                continue;
            }
        }
        let Some(url) = crate::attach::validate_loopback_url(url) else {
            continue;
        };
        let Ok(server_root) = Path::new(server_root).canonicalize() else {
            continue;
        };
        if !root.starts_with(&server_root) {
            continue;
        }
        let ep = Endpoint {
            url: mcp_url(&url),
            token: info["token"].as_str().map(String::from),
            dir: crate::attach::dir_under(root, &server_root),
        };
        let modified = entry
            .metadata()
            .and_then(|m| m.modified())
            .unwrap_or(std::time::UNIX_EPOCH);
        if serves_mcp(&ep) {
            found.push(((server_root.components().count(), modified), ep));
        }
    }
    found.sort_by_key(|(key, _)| std::cmp::Reverse(*key));
    found.into_iter().next().map(|(_, ep)| ep)
}

/// Whether `headers` declare an SSE (`text/event-stream`) response.
fn is_event_stream(headers: &ureq::http::HeaderMap) -> bool {
    headers
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| {
            v.split(';')
                .next()
                .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("text/event-stream"))
        })
}

/// Outcome of one `tools/call` on an [`McpSession`].
enum ToolCallOutcome {
    /// The server answered the JSON-RPC call: `(text, is_error)`.
    Reply(String, bool),
    /// HTTP 404: the server no longer recognises this session id.
    SessionExpired,
}

/// Failure of one `tools/call`, distinguishing whether the session may still
/// be live on an authenticated server and should be closed with `DELETE`.
enum CallError {
    /// The server answered and accepted our auth, so send best-effort
    /// `DELETE` before dropping the session.
    CloseSession(anyhow::Error),
    /// Transport/timeout error or auth failure (401/403): drop the session
    /// without sending `DELETE`.
    DropSession(anyhow::Error),
}

/// A live stateful MCP session on one server's `/mcp` endpoint, reused
/// across `mcp watch` polls and ended with `DELETE` when replaced or on exit.
struct McpSession {
    ep: Endpoint,
    id: String,
    version: Option<String>,
    /// Next JSON-RPC request id (starts at 1, after `initialize`'s 0).
    next_id: u64,
}

impl McpSession {
    fn start(agent: &ureq::Agent, ep: Endpoint, client: &str) -> Result<Self> {
        let init = json!({
            "jsonrpc": "2.0",
            "id": 0,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": client, "version": env!("CARGO_PKG_VERSION")},
            }
        });
        let (id, init_result) = start(agent, &ep, &init, None)?;
        let version = init_result
            .as_ref()
            .and_then(|r| r["protocolVersion"].as_str())
            .map(String::from);
        Ok(McpSession {
            ep,
            id,
            version,
            next_id: 1,
        })
    }

    fn call_once(
        &mut self,
        agent: &ureq::Agent,
        tool: &str,
        args: &Value,
    ) -> std::result::Result<ToolCallOutcome, CallError> {
        let req_id = self.next_id;
        self.next_id += 1;
        let msg = json!({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": "tools/call",
            "params": {"name": tool, "arguments": args},
        });
        let mut resp = send_with(
            agent,
            &self.ep,
            &msg,
            Some(&self.id),
            self.version.as_deref(),
        )
        .map_err(|e| CallError::DropSession(e.into()))?;
        let status = resp.status();
        if status.as_u16() == 404 {
            return Ok(ToolCallOutcome::SessionExpired);
        }
        if !status.is_success() {
            let mut body = String::new();
            let _ = resp
                .body_mut()
                .as_reader()
                .take(4096)
                .read_to_string(&mut body);
            let body = body.trim();
            let err = if body.is_empty() {
                anyhow::anyhow!("{status}")
            } else {
                anyhow::anyhow!("{status}: {body}")
            };
            return Err(if matches!(status.as_u16(), 401 | 403) {
                CallError::DropSession(err)
            } else {
                CallError::CloseSession(err)
            });
        }
        if let Some(id) = resp
            .headers()
            .get("mcp-session-id")
            .and_then(|v| v.to_str().ok())
            .filter(|v| !v.is_empty())
        {
            self.id = id.to_string();
        }
        let is_sse = is_event_stream(resp.headers());
        let reader = resp.body_mut().as_reader();
        let want = json!(req_id);
        let answer = if is_sse {
            let mut answer = None;
            relay_events(reader, Some(&want), |v| {
                if v.get("id") == Some(&want) && v.get("method").is_none() {
                    answer = Some(v.clone());
                }
            })
            .map_err(CallError::DropSession)?;
            answer.ok_or_else(|| CallError::DropSession(anyhow::anyhow!("no answer")))?
        } else {
            let mut body = String::new();
            reader
                .take(64 << 20)
                .read_to_string(&mut body)
                .map_err(|e| CallError::DropSession(e.into()))?;
            let v = serde_json::from_str::<Value>(&body)
                .with_context(|| format!("{status}: {}", body.trim()))
                .map_err(CallError::CloseSession)?;
            if v.get("jsonrpc").is_none() || v.get("method").is_some() {
                return Err(CallError::CloseSession(anyhow::anyhow!(
                    "{status}: {}",
                    body.trim()
                )));
            }
            let id_matches = v.get("id") == Some(&want)
                || (v.get("error").is_some() && v.get("id") == Some(&Value::Null));
            if !id_matches {
                return Err(CallError::CloseSession(anyhow::anyhow!(
                    "malformed JSON-RPC response: unexpected id"
                )));
            }
            v
        };
        if let Some(e) = answer.get("error") {
            return Ok(ToolCallOutcome::Reply(
                e["message"].as_str().unwrap_or("error").to_string(),
                true,
            ));
        }
        let Some(result) = answer.get("result") else {
            return Err(CallError::CloseSession(anyhow::anyhow!(
                "malformed JSON-RPC response: missing result and error"
            )));
        };
        let text = result["content"]
            .as_array()
            .map(|c| {
                c.iter()
                    .filter_map(|b| b["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n")
            })
            .unwrap_or_default();
        Ok(ToolCallOutcome::Reply(text, result["isError"] == true))
    }

    /// Best-effort `DELETE` to end the session on the server.
    fn close(self, agent: &ureq::Agent) {
        delete_session(agent, &self.ep, &self.id, self.version.as_deref());
    }
}

/// Best-effort `DELETE` to end an MCP session on the server.
fn delete_session(agent: &ureq::Agent, ep: &Endpoint, id: &str, version: Option<&str>) {
    let mut req = agent.delete(&ep.url).header("Mcp-Session-Id", id);
    if let Some(t) = &ep.token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    if let Some(v) = version {
        req = req.header("MCP-Protocol-Version", v);
    }
    let _ = req.call();
}

/// Short-timeout HTTP agent for best-effort `DELETE` teardown so shutdown
/// and error cleanup never hang if the server is wedged or gone.
fn close_agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .http_status_as_error(false)
        .proxy(None)
        .timeout_global(Some(std::time::Duration::from_secs(2)))
        .build()
        .into()
}

/// Calls `tool` in a session of its own: its text, and whether the tool
/// reported an error.
fn call(ep: &Endpoint, client: &str, tool: &str, args: Value) -> Result<(String, bool)> {
    let agent = agent();
    let mut session = McpSession::start(&agent, ep.clone(), client)?;
    match session.call_once(&agent, tool, &args) {
        Ok(ToolCallOutcome::Reply(text, is_error)) => {
            session.close(&agent);
            Ok((text, is_error))
        }
        Ok(ToolCallOutcome::SessionExpired) => bail!("404 Not Found: session not found"),
        Err(CallError::CloseSession(e)) => {
            session.close(&agent);
            Err(e)
        }
        Err(CallError::DropSession(e)) => Err(e),
    }
}

/// Calls `tool` on `ep`, reusing `session` when already connected to `ep`.
///
/// On HTTP 404 (the server expired the session or restarted at the same
/// endpoint), drops the stale session, re-initializes once, and retries the
/// call once without looping if 404 persists. Leaves `*session` as `None` on
/// any error or tool error (closing the live session via `DELETE` when the
/// server is still reachable and authenticated).
fn poll_with_session(
    agent: &ureq::Agent,
    close_agent: &ureq::Agent,
    ep: &Endpoint,
    session: &mut Option<McpSession>,
    client: &str,
    tool: &str,
    args: &Value,
) -> Result<(String, bool)> {
    if session.as_ref().is_some_and(|s| s.ep != *ep) {
        if let Some(old) = session.take() {
            old.close(close_agent);
        }
    }
    let reused = session.is_some();
    let s = match session {
        Some(s) => s,
        None => {
            let started = McpSession::start(agent, ep.clone(), client)?;
            session.insert(started)
        }
    };
    match s.call_once(agent, tool, args) {
        Ok(ToolCallOutcome::Reply(text, is_error)) => {
            if is_error {
                if let Some(old) = session.take() {
                    old.close(close_agent);
                }
            }
            Ok((text, is_error))
        }
        Ok(ToolCallOutcome::SessionExpired) => {
            *session = None;
            if !reused {
                bail!("404 Not Found: session not found");
            }
            let mut fresh = McpSession::start(agent, ep.clone(), client)?;
            match fresh.call_once(agent, tool, args) {
                Ok(ToolCallOutcome::Reply(text, is_error)) => {
                    if is_error {
                        fresh.close(close_agent);
                    } else {
                        *session = Some(fresh);
                    }
                    Ok((text, is_error))
                }
                Ok(ToolCallOutcome::SessionExpired) => {
                    bail!("404 Not Found: session not found after re-initializing")
                }
                Err(CallError::CloseSession(e)) => {
                    fresh.close(close_agent);
                    Err(e)
                }
                Err(CallError::DropSession(e)) => Err(e),
            }
        }
        Err(CallError::CloseSession(e)) => {
            if let Some(old) = session.take() {
                old.close(close_agent);
            }
            Err(e)
        }
        Err(CallError::DropSession(e)) => {
            *session = None;
            Err(e)
        }
    }
}

fn should_stop(stop: &std::sync::mpsc::Receiver<()>) -> bool {
    !matches!(stop.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty))
}

fn wait_or_stop(stop: &std::sync::mpsc::Receiver<()>, dur: std::time::Duration) -> bool {
    !matches!(
        stop.recv_timeout(dur),
        Err(std::sync::mpsc::RecvTimeoutError::Timeout)
    )
}

/// `ganymede mcp watch`: poll `notebook_requests` until stopped, reusing one
/// MCP session per connected endpoint and printing each request once it
/// settles.
#[allow(clippy::too_many_arguments)]
fn watch(
    root: &Path,
    server: Option<String>,
    token: Option<String>,
    client: &str,
    every: u64,
    settle: u64,
    edits: bool,
    stop: &std::sync::mpsc::Receiver<()>,
) -> Result<()> {
    // A server that takes the call but never answers is given up on, and
    // looked for again, rather than stopping the watch for good.
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .proxy(None)
        .timeout_global(Some(std::time::Duration::from_secs(10)))
        .build()
        .into();
    // Best-effort `DELETE` teardown uses a short timeout so shutdown does not
    // hang if the server has already gone away or wedged.
    let close_agent = close_agent();
    let mut out = std::io::stdout();
    let mut err = std::io::stderr();
    watch_loop(
        || endpoint(root, server.as_deref(), token.as_ref()),
        &agent,
        &close_agent,
        client,
        std::time::Duration::from_secs(every),
        std::time::Duration::from_secs(settle),
        edits,
        &mut out,
        &mut err,
        stop,
    )
}

#[allow(clippy::too_many_arguments)]
fn watch_loop(
    mut discover: impl FnMut() -> Option<Endpoint>,
    agent: &ureq::Agent,
    close_agent: &ureq::Agent,
    client: &str,
    every: std::time::Duration,
    settle: std::time::Duration,
    edits: bool,
    out: &mut impl Write,
    err: &mut impl Write,
    stop: &std::sync::mpsc::Receiver<()>,
) -> Result<()> {
    let mut seen = Requests::default();
    let mut changed = Edits::default();
    let args = if edits {
        json!({"edits": true})
    } else {
        json!({})
    };
    let mut ep: Option<Endpoint> = None;
    let mut session: Option<McpSession> = None;
    let mut warned = false;
    let result: Result<()> = 'watch: loop {
        if should_stop(stop) {
            break Ok(());
        }
        if ep.is_none() {
            ep = discover();
        }
        if should_stop(stop) {
            break Ok(());
        }
        if let Some(e) = &ep {
            match poll_with_session(
                agent,
                close_agent,
                e,
                &mut session,
                client,
                "notebook_requests",
                &args,
            ) {
                Ok((text, false)) => {
                    warned = false;
                    let now = std::time::Instant::now();
                    let reply = parse_requests(&text);
                    let mut lines = Vec::new();
                    if edits {
                        lines = changed.step(&reply, now, settle);
                    }
                    lines.splice(0..0, seen.step(reply.requests, now, settle));
                    for line in lines {
                        if let Err(e) = writeln!(out, "{line}") {
                            break 'watch Err(e.into());
                        }
                    }
                    if let Err(e) = out.flush() {
                        break 'watch Err(e.into());
                    }
                }
                // A server too old for the tool: say so once, and look
                // again next time (it may be replaced).
                Ok((text, true)) => {
                    if !warned {
                        let _ =
                            writeln!(err, "ganymede mcp watch: notebook_requests failed: {text}");
                        warned = true;
                    }
                    ep = None;
                }
                // The server went or didn't answer, or refused the
                // call (a wrong token): say so once, and look again next
                // time.
                Err(e) => {
                    if !warned {
                        let _ = writeln!(err, "ganymede mcp watch: {e:#}");
                        warned = true;
                    }
                    ep = None;
                }
            }
        }
        if wait_or_stop(stop, every) {
            break Ok(());
        }
    };
    if let Some(s) = session.take() {
        s.close(close_agent);
    }
    result
}

/// The server `mcp call` and `mcp watch` talk to: `server` when given,
/// else a running one whose root holds `root`, else an agent's own.
fn endpoint(root: &Path, server: Option<&str>, token: Option<&String>) -> Option<Endpoint> {
    endpoint_with_warnings(root, server, token, false)
}

fn endpoint_with_warnings(
    root: &Path,
    server: Option<&str>,
    token: Option<&String>,
    warn: bool,
) -> Option<Endpoint> {
    match server {
        Some(s) => Some(Endpoint {
            url: mcp_url(s),
            token: token.cloned(),
            dir: None,
        }),
        None => match crate::attach::discover_mcp(root) {
            crate::attach::DiscoverOutcome::Attach(s) => Some(endpoint_from_server(s)),
            crate::attach::DiscoverOutcome::None {
                mismatched,
                mcp_unavailable,
            } => {
                if let Some(ep) = find_own(root) {
                    return Some(ep);
                }
                if warn {
                    for m in &mismatched {
                        eprintln!(
                            "ganymede mcp call: not attaching to running Ganymede {} at {} \
                             (pid {}, root {}): version mismatch (CLI is {})",
                            m.server_version,
                            m.url,
                            m.pid,
                            m.root_dir.display(),
                            m.cli_version
                        );
                    }
                    for u in &mcp_unavailable {
                        eprintln!(
                            "ganymede mcp call: not attaching to running Ganymede at {} \
                             (pid {}, root {}): {}",
                            u.url,
                            u.pid,
                            u.root_dir.display(),
                            u.reason
                        );
                    }
                }
                None
            }
        },
    }
}

/// One open request, from a `notebook_requests` reply.
#[derive(Debug, Clone, PartialEq)]
struct Request {
    path: String,
    id: String,
    by: String,
    text: String,
}

/// A cell a person last changed, from an `@@edit` line of a
/// `notebook_requests` reply asked for `edits` (a spike).
#[derive(Debug, Clone, PartialEq)]
struct Edit {
    path: String,
    id: String,
    by: String,
    hash: String,
}

/// A `notebook_requests` reply, parsed.
#[derive(Debug, Default)]
struct Reply {
    requests: Vec<Request>,
    /// With `edits`: the notebooks read, and their `@@edit` cells.
    notebooks: Vec<String>,
    edits: Vec<Edit>,
}

/// A `notebook_requests` reply: an `@@request {...}` line per request,
/// followed by the cell's text (whose own lines starting `@@` the server
/// indents by a space); with `edits`, `@@notebook {...}` and
/// `@@edit {...}` lines.
fn parse_requests(reply: &str) -> Reply {
    let mut found: Vec<Request> = Vec::new();
    let mut edits: Vec<Edit> = Vec::new();
    let mut notebooks: Vec<String> = Vec::new();
    // Whether the lines that follow are the last request's text.
    let mut in_request = false;
    for line in reply.lines() {
        if let Some(head) = line.strip_prefix("@@request ") {
            if let Ok(h) = serde_json::from_str::<Value>(head) {
                let field = |k: &str| h[k].as_str().unwrap_or_default().to_string();
                found.push(Request {
                    path: field("path"),
                    id: field("id"),
                    by: field("by"),
                    text: String::new(),
                });
                in_request = true;
                continue;
            }
        }
        if let Some(head) = line.strip_prefix("@@notebook ") {
            if let Ok(h) = serde_json::from_str::<Value>(head) {
                notebooks.push(h["path"].as_str().unwrap_or_default().to_string());
                in_request = false;
                continue;
            }
        }
        if let Some(head) = line.strip_prefix("@@edit ") {
            if let Ok(h) = serde_json::from_str::<Value>(head) {
                let field = |k: &str| h[k].as_str().unwrap_or_default().to_string();
                edits.push(Edit {
                    path: field("path"),
                    id: field("id"),
                    by: field("by"),
                    hash: field("hash"),
                });
                in_request = false;
                continue;
            }
        }
        if let (true, Some(r)) = (in_request, found.last_mut()) {
            if !r.text.is_empty() {
                r.text.push('\n');
            }
            r.text.push_str(
                line.strip_prefix(' ')
                    .filter(|l| l.starts_with("@@"))
                    .unwrap_or(line),
            );
        }
    }
    for r in &mut found {
        r.text = r.text.trim().to_string();
    }
    Reply {
        requests: found,
        notebooks,
        edits,
    }
}

/// Polls in a row a request may be missing from before `watch` forgets
/// it: the server lists nothing for a notebook it fails to read, and a
/// request forgotten on one such reply would be printed again.
const MISSES: u32 = 3;

/// A request `watch` has seen.
struct Seen {
    /// Its text, and when that text was first seen.
    text: String,
    since: std::time::Instant,
    printed: bool,
    /// Polls in a row it was missing from.
    missed: u32,
}

/// What `watch` has seen, by notebook path and cell id.
#[derive(Default)]
struct Requests {
    known: std::collections::HashMap<(String, String), Seen>,
}

impl Requests {
    /// Take in the open requests at `now`; return the lines to print for
    /// those whose text has stayed the same for `settle` and wasn't
    /// printed yet. A request edited after it was printed is printed
    /// again once it settles; one missing from [`MISSES`] polls in a row
    /// (answered, deleted) is forgotten.
    fn step(
        &mut self,
        open: Vec<Request>,
        now: std::time::Instant,
        settle: std::time::Duration,
    ) -> Vec<String> {
        let keys: std::collections::HashSet<(String, String)> = open
            .iter()
            .map(|r| (r.path.clone(), r.id.clone()))
            .collect();
        for (k, seen) in &mut self.known {
            if !keys.contains(k) {
                seen.missed += 1;
            }
        }
        self.known.retain(|_, seen| seen.missed < MISSES);
        let mut lines = Vec::new();
        for r in open {
            let seen = self
                .known
                .entry((r.path.clone(), r.id.clone()))
                .or_insert_with(|| Seen {
                    text: r.text.clone(),
                    since: now,
                    printed: false,
                    missed: 0,
                });
            seen.missed = 0;
            if seen.text != r.text {
                *seen = Seen {
                    text: r.text.clone(),
                    since: now,
                    printed: false,
                    missed: 0,
                };
            }
            if !seen.printed && now.duration_since(seen.since) >= settle {
                seen.printed = true;
                lines.push(request_line(&r));
            }
        }
        lines
    }
}

/// The line `watch` prints for a request: its text on one line, up to
/// 200 characters.
fn request_line(r: &Request) -> String {
    let flat = r.text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut shown: String = flat.chars().take(200).collect();
    if shown.len() < flat.len() {
        shown.push_str(" …");
    }
    format!(
        "Request from {} in {}: {}. Answer it in the notebook with cell_add(path: {}, answers: {}).",
        json!(r.by),
        json!(r.path),
        json!(shown),
        json!(r.path),
        json!(r.id),
    )
}

/// A notebook `watch --edits` follows: its person-changed cells' hashes,
/// and the changes not printed yet.
#[derive(Default)]
struct Followed {
    hashes: BTreeMap<String, String>,
    /// Who changed which cells since the last line, and when the last
    /// change was seen.
    pending: BTreeMap<String, BTreeSet<String>>,
    since: Option<std::time::Instant>,
    /// Its open requests in the last reply: one that leaves the list
    /// (answered) is taken as it is, so the answer isn't an edit.
    requests: BTreeSet<String>,
    /// Polls in a row it was missing from.
    missed: u32,
}

/// What `watch --edits` has seen, by notebook path (a spike).
#[derive(Default)]
struct Edits {
    notebooks: BTreeMap<String, Followed>,
}

impl Edits {
    /// Take in a reply at `now`: return a line for each notebook whose
    /// changes have stopped for `settle`. A notebook listed for the first
    /// time is taken as it is (its cells aren't new edits); one missing
    /// from [`MISSES`] polls in a row, with nothing left to print, is
    /// forgotten. A request the agent answered is taken as it is; a
    /// cell that became an open request is left to the request's line;
    /// one deleted or changed last by an agent before its line isn't
    /// counted.
    fn step(
        &mut self,
        reply: &Reply,
        now: std::time::Instant,
        settle: std::time::Duration,
    ) -> Vec<String> {
        let listed: BTreeSet<&String> = reply.notebooks.iter().collect();
        for (path, nb) in &mut self.notebooks {
            if !listed.contains(path) {
                nb.missed += 1;
            }
        }
        self.notebooks
            .retain(|_, nb| nb.missed < MISSES || nb.since.is_some());
        let requests: BTreeSet<(&str, &str)> = reply
            .requests
            .iter()
            .map(|r| (r.path.as_str(), r.id.as_str()))
            .collect();
        for path in listed {
            let first = !self.notebooks.contains_key(path);
            let nb = self.notebooks.entry(path.clone()).or_default();
            nb.missed = 0;
            let mut hashes = BTreeMap::new();
            for c in reply.edits.iter().filter(|c| &c.path == path) {
                let answered = !nb.hashes.contains_key(&c.id) && nb.requests.contains(&c.id);
                if !first && !answered && nb.hashes.get(&c.id) != Some(&c.hash) {
                    nb.pending
                        .entry(c.by.clone())
                        .or_default()
                        .insert(c.id.clone());
                    nb.since = Some(now);
                }
                hashes.insert(c.id.clone(), c.hash.clone());
            }
            nb.hashes = hashes;
            nb.requests = requests
                .iter()
                .filter(|(p, _)| *p == path.as_str())
                .map(|(_, id)| id.to_string())
                .collect();
            // Only cells still a person's, not a request: not one deleted,
            // changed last by an agent, or become a request.
            let hashes = &nb.hashes;
            for ids in nb.pending.values_mut() {
                ids.retain(|id| hashes.contains_key(id));
            }
            nb.pending.retain(|_, ids| !ids.is_empty());
            if nb.pending.is_empty() {
                nb.since = None;
            }
        }
        let mut lines = Vec::new();
        for (path, nb) in self.notebooks.iter_mut() {
            match nb.since {
                Some(since) if now.duration_since(since) >= settle => {
                    lines.push(edits_line(path, &std::mem::take(&mut nb.pending)));
                    nb.since = None;
                }
                _ => {}
            }
        }
        lines
    }
}

/// The line `watch --edits` prints for a notebook a person edited.
fn edits_line(path: &str, pending: &BTreeMap<String, BTreeSet<String>>) -> String {
    let who: Vec<String> = pending.keys().map(|b| json!(b).to_string()).collect();
    let cells: BTreeSet<&String> = pending.values().flatten().collect();
    let n = cells.len();
    format!(
        "Edits from {} in {}: {n} cell{} changed. See what changed with notebook_read(path: {}, since: your last read mark).",
        who.join(", "),
        json!(path),
        if n == 1 { "" } else { "s" },
        json!(path),
    )
}

fn mcp_url(base: &str) -> String {
    format!("{}/mcp", base.trim_end_matches('/'))
}

fn agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .http_status_as_error(false)
        // No proxy: these are servers on this machine.
        .proxy(None)
        .build()
        .into()
}

/// Whether the server answers at `/mcp`: a `GET` without a session is
/// refused by rmcp, but not with the 404 of a server without `/mcp`.
fn serves_mcp(ep: &Endpoint) -> bool {
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .proxy(None)
        .timeout_global(Some(std::time::Duration::from_secs(2)))
        .build()
        .into();
    let mut req = agent.get(&ep.url).header("Accept", "text/event-stream");
    if let Some(t) = &ep.token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    match req.call() {
        Ok(r) => !matches!(r.status().as_u16(), 401 | 403 | 404),
        Err(_) => false,
    }
}

/// The session, once `initialize` has set it.
#[derive(Default)]
struct Session {
    id: Option<String>,
    version: Option<String>,
    /// The client's `initialize`, to start a new session with when the
    /// server has ended ours.
    init: Option<Value>,
    /// The server's `InitializeResult`, so a repeated `server/discover` on
    /// the same stdio connection doesn't replace the active session.
    init_result: Option<Value>,
    /// How many times starting a new session has failed.
    failed_starts: u64,
}

/// Forwards stdin to `ep` until stdin closes, then ends the session.
fn proxy(ep: Endpoint) -> Result<()> {
    let agent = agent();
    let out = Arc::new(Mutex::new(std::io::stdout()));
    let session = Arc::new(Mutex::new(Session::default()));
    let stdin = std::io::stdin();
    let order = Arc::new(Order::default());
    let skills_off = skills_off();
    FORGET_SKILLS.store(skills_off, std::sync::atomic::Ordering::Relaxed);
    let mut next = 0u64;
    let mut workers = Vec::new();
    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let msg: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(e) => {
                write_line(
                    &out,
                    &json!({"jsonrpc": "2.0", "id": null,
                            "error": {"code": -32700, "message": format!("parse error: {e}")}}),
                );
                continue;
            }
        };
        // The plugin ships the skills itself and turns them off: a client
        // that finds no `server/discover` falls back to `initialize`,
        // whose answer (see `post`) doesn't declare the Skills extension,
        // and what it asks of the skills is refused here.
        if let Some((code, message)) = skills_off.then(|| refused_skills(&msg)).flatten() {
            if let Some(id) = msg.get("id") {
                write_line(
                    &out,
                    &json!({"jsonrpc": "2.0", "id": id,
                            "error": {"code": code, "message": message}}),
                );
            }
            continue;
        }
        // Messages reach the server in the order they came (each waits for
        // the one before to be accepted), but their answers stream back
        // alongside, so a long cell doesn't hold up a cancellation.
        // `initialize` sets the session the rest need, so it is answered
        // before the next line is read; so is `server/discover`, which
        // starts the 2026-07-28 handshake the session that follows is
        // made for.
        let ticket = Ticket {
            order: order.clone(),
            n: next,
            done: false,
        };
        next += 1;
        if msg["method"] == "initialize" || msg["method"] == "server/discover" {
            forward(&agent, &ep, &session, &out, msg, ticket);
        } else {
            let (agent, ep, session, out) =
                (agent.clone(), ep.clone(), session.clone(), out.clone());
            workers.push(std::thread::spawn(move || {
                forward(&agent, &ep, &session, &out, msg, ticket)
            }));
            workers.retain(|w| !w.is_finished());
        }
    }
    // Answer what is still running before ending the session.
    for w in workers {
        let _ = w.join();
    }
    let id = session.lock().expect("session").id.clone();
    if let Some(id) = id {
        let mut req = agent.delete(&ep.url).header("Mcp-Session-Id", &id);
        if let Some(t) = &ep.token {
            req = req.header("Authorization", &format!("token {t}"));
        }
        let _ = req.call();
    }
    Ok(())
}

/// The order messages are posted in.
#[derive(Default)]
struct Order {
    turn: Mutex<u64>,
    cv: std::sync::Condvar,
}

/// One message's place in [`Order`]; dropping it lets the next go.
struct Ticket {
    order: Arc<Order>,
    n: u64,
    done: bool,
}

impl Ticket {
    fn wait(&self) {
        let mut turn = self.order.turn.lock().expect("order");
        while *turn < self.n {
            turn = self.order.cv.wait(turn).expect("order");
        }
    }

    fn release(&mut self) {
        if !self.done {
            self.done = true;
            let mut turn = self.order.turn.lock().expect("order");
            *turn = (*turn).max(self.n + 1);
            self.order.cv.notify_all();
        }
    }
}

impl Drop for Ticket {
    fn drop(&mut self) {
        self.release();
    }
}

fn write_line(out: &Mutex<std::io::Stdout>, v: &Value) {
    let mut out = out.lock().expect("stdout");
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

/// Posts one message and writes what comes back: a JSON body, or each
/// message of an event stream. A failure becomes a JSON-RPC error for a
/// request, and a log line for a notification.
fn forward(
    agent: &ureq::Agent,
    ep: &Endpoint,
    session: &Mutex<Session>,
    out: &Mutex<std::io::Stdout>,
    msg: Value,
    ticket: Ticket,
) {
    let id = msg
        .get("id")
        .cloned()
        .filter(|_| msg.get("method").is_some());
    if let Err(e) = post(agent, ep, session, out, &msg, ticket) {
        match id {
            Some(id) => write_line(
                out,
                &json!({"jsonrpc": "2.0", "id": id,
                        "error": {"code": -32603, "message": format!("ganymede mcp: {e:#}")}}),
            ),
            None => tracing::warn!("forwarding to {}: {e:#}", ep.url),
        }
    }
}

fn post(
    agent: &ureq::Agent,
    ep: &Endpoint,
    session: &Mutex<Session>,
    out: &Mutex<std::io::Stdout>,
    msg: &Value,
    mut ticket: Ticket,
) -> Result<()> {
    ticket.wait();
    if msg["method"] == "server/discover" {
        return discover(agent, ep, session, out, msg, ticket);
    }
    let inline = inline_version(msg).is_some();
    if msg["method"] == "initialize" {
        session.lock().expect("session").init = Some(msg.clone());
    } else if inline {
        // A client that skips `initialize` (Claude Code on 2026-07-28)
        // gets a stateful `initialize` session on `/mcp` from one made up
        // of what its messages say about it, so each stdio process gets
        // its own session id and ends it cleanly on `DELETE /mcp` when
        // stdin closes. It is kept as the client's `initialize`, so a
        // session the server ends is replaced the same way, and the
        // message goes on in the session without the inline keys, in the
        // session's version.
        let has_session = {
            let mut s = session.lock().expect("session");
            if s.id.is_none() {
                s.init.get_or_insert_with(|| synthesized_init(msg));
            }
            s.id.is_some()
        };
        if !has_session {
            reinitialize(agent, ep, session, None)?;
        }
    }
    let stripped;
    let wire = if inline {
        stripped = without_inline_meta(msg);
        &stripped
    } else {
        msg
    };
    let (resp, sent) = send(agent, ep, session, wire);
    // Accepted (its headers are back), or failed: the next may go.
    ticket.release();
    let mut resp = resp?;
    // The server ended our session (rmcp does after an idle while, and a
    // restarted server knows none): start a new one and try once more.
    if resp.status().as_u16() == 404 && sent.is_some() && msg["method"] != "initialize" {
        reinitialize(agent, ep, session, sent.as_deref())?;
        resp = send(agent, ep, session, wire).0?;
    }
    let status = resp.status();
    if let Some(id) = resp.headers().get("mcp-session-id") {
        session.lock().expect("session").id = id.to_str().ok().map(String::from);
    }
    let is_sse = resp
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.starts_with("text/event-stream"));
    let reader = resp.body_mut().as_reader();
    if is_sse {
        let want = msg.get("id").filter(|_| msg.get("method").is_some());
        return relay_events(reader, want, |v| {
            note_version(session, v);
            write_line(out, &forget_skills(v));
        });
    }
    let mut body = String::new();
    reader.take(64 << 20).read_to_string(&mut body)?;
    if status.as_u16() == 202 || body.trim().is_empty() {
        if status.is_success() {
            return Ok(());
        }
        bail!("{status}");
    }
    match serde_json::from_str::<Value>(&body) {
        Ok(v) if v.get("jsonrpc").is_some() => {
            note_version(session, &v);
            write_line(out, &forget_skills(&v));
            Ok(())
        }
        _ => bail!("{status}: {}", body.trim()),
    }
}

/// Protocol versions `ganymede mcp` advertises to stdio clients in
/// `server/discover`: every version `rmcp` speaks, including `2026-07-28`,
/// which the proxy bridges to a stateful `initialize` session on `/mcp`
/// (#937).
const DISCOVER_VERSIONS: &[&str] = &[
    "2024-11-05",
    "2025-03-26",
    "2025-06-18",
    "2025-11-25",
    "2026-07-28",
];

/// Answers `server/discover` on stdio by starting (or reusing) a stateful
/// `initialize` session on `/mcp` and shaping its `InitializeResult` as a
/// `2026-07-28` `DiscoverResult` (#937). Bridging to a session here gives
/// each stdio process its own `Mcp-Session-Id` (and clean teardown on
/// `DELETE /mcp`) while keeping `2026-07-28` and MCP skills over stdio.
fn discover(
    agent: &ureq::Agent,
    ep: &Endpoint,
    session: &Mutex<Session>,
    out: &Mutex<std::io::Stdout>,
    msg: &Value,
    mut ticket: Ticket,
) -> Result<()> {
    let Some(id) = msg.get("id") else {
        return Ok(());
    };
    if let Some(ver) = inline_version(msg).filter(|v| !DISCOVER_VERSIONS.contains(v)) {
        ticket.release();
        write_line(
            out,
            &json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": {
                    "code": -32022,
                    "message": format!("Unsupported protocol version: {ver}"),
                    "data": {"requested": ver, "supported": DISCOVER_VERSIONS},
                },
            }),
        );
        return Ok(());
    }
    let cached = {
        let mut s = session.lock().expect("session");
        if s.id.is_none() {
            s.init.get_or_insert_with(|| synthesized_init(msg));
        }
        s.id.is_some().then(|| s.init_result.clone()).flatten()
    };
    let init_result = match cached {
        Some(r) => r,
        None => {
            reinitialize(agent, ep, session, None)?;
            session
                .lock()
                .expect("session")
                .init_result
                .clone()
                .context("server/discover: initialize returned no result")?
        }
    };
    ticket.release();
    write_line(out, &discover_response(id, &init_result));
    Ok(())
}

/// Builds a `2026-07-28` `DiscoverResult` JSON-RPC response from the
/// server's `InitializeResult`.
fn discover_response(id: &Value, init_result: &Value) -> Value {
    let mut meta = init_result
        .get("_meta")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    if let Some(info) = init_result.get("serverInfo") {
        meta.insert(
            "io.modelcontextprotocol/serverInfo".to_string(),
            info.clone(),
        );
    }
    let mut result = json!({
        "resultType": "complete",
        "supportedVersions": DISCOVER_VERSIONS,
        "capabilities": init_result
            .get("capabilities")
            .cloned()
            .unwrap_or_else(|| json!({})),
        "ttlMs": 0,
        "cacheScope": "private",
    });
    if let Some(instructions) = init_result.get("instructions").filter(|v| !v.is_null()) {
        result["instructions"] = instructions.clone();
    }
    if !meta.is_empty() {
        result["_meta"] = Value::Object(meta);
    }
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

/// Posts `msg` with the session's headers (none on an `initialize`, which
/// starts a session); also returns the session id it went with.
fn send(
    agent: &ureq::Agent,
    ep: &Endpoint,
    session: &Mutex<Session>,
    msg: &Value,
) -> (
    Result<ureq::http::Response<ureq::Body>, ureq::Error>,
    Option<String>,
) {
    let (id, version) = if msg["method"] == "initialize" {
        (None, None)
    } else {
        let s = session.lock().expect("session");
        (s.id.clone(), s.version.clone())
    };
    let resp = send_with(agent, ep, msg, id.as_deref(), version.as_deref());
    (resp, id)
}

/// Posts `msg` with these session headers.
fn send_with(
    agent: &ureq::Agent,
    ep: &Endpoint,
    msg: &Value,
    id: Option<&str>,
    version: Option<&str>,
) -> Result<ureq::http::Response<ureq::Body>, ureq::Error> {
    let mut req = agent
        .post(&ep.url)
        .header("Content-Type", "application/json")
        .header("Accept", "application/json, text/event-stream");
    if let Some(t) = &ep.token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    if let Some(id) = id {
        req = req.header("Mcp-Session-Id", id);
    }
    if let Some(v) = version {
        req = req.header("MCP-Protocol-Version", v);
    }
    if let (Some(dir), Some("initialize")) = (&ep.dir, msg["method"].as_str()) {
        let mut msg = msg.clone();
        if let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) {
            let meta = params.entry("_meta").or_insert_with(|| json!({}));
            if let Some(meta) = meta.as_object_mut() {
                meta.insert(
                    ganymede_server::mcp::DIR_META.to_string(),
                    Value::String(dir.clone()),
                );
            }
        }
        return req.send(msg.to_string());
    }
    req.send(msg.to_string())
}

/// Starts a new session in place of `stale` (none: the first) with the
/// client's own `initialize`, unless another message already did. The answers stay
/// here: the client still has the first ones.
///
/// The stale id stays in place until the new session is ready (its
/// `initialized` sent): messages sent meanwhile get a 404 and wait here.
/// If starting it fails, those waiting fail too, rather than each trying
/// again in turn; the next message's 404 tries again.
fn reinitialize(
    agent: &ureq::Agent,
    ep: &Endpoint,
    session: &Mutex<Session>,
    stale: Option<&str>,
) -> Result<()> {
    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
    let failures = session.lock().expect("session").failed_starts;
    let _one = ONE_AT_A_TIME.lock().expect("reinitialize");
    let (init, version) = {
        let s = session.lock().expect("session");
        if s.id.as_deref() != stale {
            return Ok(());
        }
        if s.failed_starts != failures {
            bail!("starting a new session failed");
        }
        let init = s
            .init
            .clone()
            .context("the server ended the session before it began")?;
        (init, s.version.clone())
    };
    if stale.is_some() {
        tracing::info!("the server ended the MCP session; starting a new one");
    }
    let r = start(agent, ep, &init, version.as_deref());
    let mut s = session.lock().expect("session");
    match r {
        Ok((id, init_result)) => {
            s.id = Some(id);
            // A session made for an inline client has no version yet.
            if s.version.is_none() {
                s.version = init_result
                    .as_ref()
                    .and_then(|r| r["protocolVersion"].as_str())
                    .map(String::from);
            }
            if init_result.is_some() {
                s.init_result = init_result;
            }
            Ok(())
        }
        Err(e) => {
            s.failed_starts += 1;
            Err(e)
        }
    }
}

/// Sends `init` and `notifications/initialized`; returns the new session
/// id and the server's `InitializeResult`.
fn start(
    agent: &ureq::Agent,
    ep: &Endpoint,
    init: &Value,
    version: Option<&str>,
) -> Result<(String, Option<Value>)> {
    let mut resp = send_with(agent, ep, init, None, None)?;
    if !resp.status().is_success() {
        bail!("starting a new session: {}", resp.status());
    }
    let id = resp
        .headers()
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .filter(|v| !v.is_empty())
        .map(String::from)
        .context("starting a new session: no session id")?;
    let is_sse = is_event_stream(resp.headers());
    let reader = resp.body_mut().as_reader();
    let mut init_result = None;
    if is_sse {
        relay_events(reader, init.get("id"), |v| {
            if v.get("id") == init.get("id") && v.get("method").is_none() {
                init_result = v.get("result").cloned();
            }
        })?;
    } else {
        let mut body = String::new();
        reader.take(1 << 20).read_to_string(&mut body)?;
        init_result = serde_json::from_str::<Value>(&body)
            .ok()
            .and_then(|v| v.get("result").cloned());
    }
    let negotiated = init_result
        .as_ref()
        .and_then(|r| r["protocolVersion"].as_str())
        .map(String::from);
    let proto = version.or(negotiated.as_deref());
    let initialized = json!({"jsonrpc": "2.0", "method": "notifications/initialized"});
    let resp = send_with(agent, ep, &initialized, Some(&id), proto)?;
    if !resp.status().is_success() {
        if !matches!(resp.status().as_u16(), 401 | 403 | 404) {
            delete_session(&close_agent(), ep, &id, proto);
        }
        bail!("starting a new session: {}", resp.status());
    }
    Ok((id, init_result))
}

/// `_meta` key of the protocol version a message is sent under.
const VERSION_META: &str = "io.modelcontextprotocol/protocolVersion";

/// The `_meta` keys a 2026-07-28 client sends on each request.
const INLINE_META: [&str; 3] = [
    VERSION_META,
    "io.modelcontextprotocol/clientInfo",
    "io.modelcontextprotocol/clientCapabilities",
];

/// The protocol version a message states in its own `_meta`: one from a
/// client on 2026-07-28 or later, which has no `initialize` and puts what
/// the handshake carried on each message.
fn inline_version(msg: &Value) -> Option<&str> {
    msg["params"]["_meta"][VERSION_META].as_str()
}

/// The `initialize` that stands for an inline client: its `_meta` says who
/// it is and what it supports. The session runs on the protocol the
/// server speaks for `initialize` clients; each message still names its
/// own version in its headers.
fn synthesized_init(msg: &Value) -> Value {
    let meta = &msg["params"]["_meta"];
    let object = |key: &str, default: Value| {
        meta.get(format!("io.modelcontextprotocol/{key}"))
            .filter(|v| v.is_object())
            .cloned()
            .unwrap_or(default)
    };
    json!({"jsonrpc": "2.0", "id": "ganymede-mcp-init", "method": "initialize", "params": {
        "protocolVersion": "2025-11-25",
        "capabilities": object("clientCapabilities", json!({})),
        "clientInfo": object("clientInfo", json!({"name": "mcp-client", "version": "0"}))}})
}

/// `msg` without the `_meta` keys a 2026-07-28 client puts on every
/// message in place of a handshake (its version, who it is, what it
/// supports): the session started for it has them from `initialize`.
fn without_inline_meta(msg: &Value) -> Value {
    let mut msg = msg.clone();
    if let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) {
        if let Some(meta) = params.get_mut("_meta").and_then(Value::as_object_mut) {
            meta.retain(|k, _| !INLINE_META.contains(&k.as_str()));
            if meta.is_empty() {
                params.remove("_meta");
            }
        }
    }
    msg
}

/// Set when the skills are off, for [`forget_skills`].
static FORGET_SKILLS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The error (code and message) for a request about the skills while they
/// are off: `server/discover`, `skills/list` and `skills/get` are not
/// methods, and a skill's file is not a resource (-32002, as the server
/// answers a resource it doesn't have).
fn refused_skills(msg: &Value) -> Option<(i64, &'static str)> {
    match msg["method"].as_str()? {
        "server/discover" | "skills/list" | "skills/get" => Some((-32601, "Method not found")),
        "resources/read"
            if msg["params"]["uri"]
                .as_str()
                .is_some_and(|u| u.starts_with("skill://")) =>
        {
            Some((-32002, "Resource not found"))
        }
        _ => None,
    }
}

/// `v` without the Skills extension in the capabilities of an
/// `initialize` answer, when the skills are off.
fn forget_skills(v: &Value) -> Value {
    let mut v = v.clone();
    if FORGET_SKILLS.load(std::sync::atomic::Ordering::Relaxed) {
        if let Some(ext) = v["result"]["capabilities"]
            .get_mut("extensions")
            .and_then(Value::as_object_mut)
        {
            ext.remove("io.modelcontextprotocol/skills");
            if ext.is_empty() {
                v["result"]["capabilities"]
                    .as_object_mut()
                    .map(|c| c.remove("extensions"));
            }
        }
    }
    v
}

/// Whether `GANYMEDE_MCP_SKILLS` turns the skills off (`off`, `0`, `false`
/// or `no`): `ganymede mcp` then refuses `server/discover`, so a client
/// that would load the skills from the server falls back to `initialize`
/// and finds none. For the journal plugin, which ships them itself.
fn skills_off() -> bool {
    std::env::var("GANYMEDE_MCP_SKILLS").is_ok_and(|v| {
        matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "off" | "0" | "false" | "no"
        )
    })
}

/// Passes on each message of an event stream. A request (`want` is its
/// id) is answered by a message with that id; a stream that ends before
/// that (the server stopped, the connection dropped) is an error, so the
/// client gets one instead of waiting forever.
fn relay_events(
    reader: impl Read,
    want: Option<&Value>,
    mut emit: impl FnMut(&Value),
) -> Result<()> {
    let mut answered = want.is_none();
    let read = || -> Result<()> {
        for line in BufReader::new(reader).lines() {
            let line = line?;
            if let Some(data) = line.strip_prefix("data:") {
                let data = data.trim_start();
                if data.is_empty() {
                    continue;
                }
                let v: Value = serde_json::from_str(data).context("bad event from the server")?;
                emit(&v);
                if want.is_some_and(|id| v.get("id") == Some(id) && v.get("method").is_none()) {
                    answered = true;
                }
            }
        }
        Ok(())
    };
    let r = read();
    if answered {
        return Ok(());
    }
    r?;
    bail!("the server's event stream ended without an answer")
}

/// The protocol version `initialize` settled on, sent on later requests.
fn note_version(session: &Mutex<Session>, v: &Value) {
    if let Some(ver) = v["result"]["protocolVersion"].as_str() {
        let mut s = session.lock().expect("session");
        s.version = Some(ver.to_string());
        s.init_result = Some(v["result"].clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `--server URL` forwards each message with the URL's own `Host` and
    /// nothing that names a proxy or another client, so the server sees
    /// the remote peer and the name it used (what `notebook_open` builds
    /// its `ganymede://open?server=` link from).
    #[test]
    fn forwarding_keeps_the_urls_host_and_adds_no_proxy_headers() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let seen = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().expect("accept");
            let mut buf = Vec::new();
            let mut chunk = [0u8; 1024];
            while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
                let n = s.read(&mut chunk).expect("read");
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
            }
            let _ = s.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\
                  Content-Length: 2\r\nConnection: close\r\n\r\n{}",
            );
            String::from_utf8_lossy(&buf).to_lowercase()
        });
        let ep = Endpoint {
            url: format!("http://localhost:{port}/jupyter/mcp"),
            token: Some("t".into()),
            dir: None,
        };
        let _ = send_with(
            &close_agent(),
            &ep,
            &json!({"jsonrpc": "2.0", "id": 1, "method": "ping"}),
            None,
            None,
        );
        let head = seen.join().expect("server thread");
        assert!(head.starts_with("post /jupyter/mcp "), "{head}");
        assert!(
            head.contains(&format!("\r\nhost: localhost:{port}\r\n")),
            "{head}"
        );
        for h in ["forwarded", "x-forwarded-", "x-real-ip", "x-scheme"] {
            assert!(!head.contains(&format!("\r\n{h}")), "{h}: {head}");
        }
    }

    /// `discover_response` shapes an `InitializeResult` as a `2026-07-28`
    /// `DiscoverResult` with `serverInfo` in `_meta`, capabilities,
    /// instructions and `supportedVersions` including `2026-07-28`.
    #[test]
    fn discover_response_shapes_initialize_result() {
        let init = json!({
            "protocolVersion": "2025-11-25",
            "capabilities": {
                "tools": {},
                "extensions": {"io.modelcontextprotocol/skills": {}}
            },
            "serverInfo": {"name": "ganymede", "version": "0.18.0"},
            "instructions": "Keep a journal."
        });
        let resp = discover_response(&json!(7), &init);
        assert_eq!(resp["id"], 7);
        let r = &resp["result"];
        assert_eq!(r["resultType"], "complete");
        assert_eq!(r["ttlMs"], 0);
        assert_eq!(r["cacheScope"], "private");
        assert_eq!(r["instructions"], "Keep a journal.");
        assert_eq!(
            r["_meta"]["io.modelcontextprotocol/serverInfo"],
            json!({"name": "ganymede", "version": "0.18.0"})
        );
        assert!(r["capabilities"]["extensions"]["io.modelcontextprotocol/skills"].is_object());
        let versions = r["supportedVersions"].as_array().unwrap();
        assert!(versions.iter().any(|v| v == "2026-07-28"));
        assert!(versions.iter().any(|v| v == "2025-11-25"));
    }

    /// The keys of the 2026-07-28 handshake come off a message that goes
    /// in a session; others in `_meta` stay.
    #[test]
    fn inline_meta_is_taken_off_a_message() {
        let msg = json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
            "name": "x", "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": {"name": "c", "version": "1"},
                "io.modelcontextprotocol/clientCapabilities": {},
                "progressToken": "p"}}});
        let out = without_inline_meta(&msg);
        assert_eq!(
            out["params"],
            json!({"name": "x", "_meta": {"progressToken": "p"}})
        );
        let bare = json!({"method": "tools/list", "params": {"_meta": {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28"}}});
        assert_eq!(without_inline_meta(&bare)["params"], json!({}));
        assert_eq!(
            without_inline_meta(&json!({"method": "ping"})),
            json!({"method": "ping"})
        );
    }

    /// The session an inline client gets is started as if it had sent
    /// `initialize` with what its `_meta` says of it.
    #[test]
    fn an_inline_message_makes_an_initialize() {
        let msg = json!({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {"_meta": {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "version": "2.1.331"},
            "io.modelcontextprotocol/clientCapabilities": {"roots": {"listChanged": true}}}}});
        assert_eq!(inline_version(&msg), Some("2026-07-28"));
        let init = synthesized_init(&msg);
        assert_eq!(init["method"], "initialize");
        assert_eq!(init["params"]["clientInfo"]["name"], "claude-code");
        assert_eq!(init["params"]["capabilities"]["roots"]["listChanged"], true);
        assert_eq!(init["params"]["protocolVersion"], "2025-11-25");
        // No client info: a name anyway, which `initialize` requires.
        let bare = json!({"method": "tools/list", "params": {"_meta": {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28"}}});
        let init = synthesized_init(&bare);
        assert_eq!(init["params"]["clientInfo"]["name"], "mcp-client");
        assert_eq!(init["params"]["capabilities"], json!({}));
        assert_eq!(inline_version(&json!({"method": "tools/list"})), None);
    }

    #[test]
    fn watch_prints_a_request_once_it_settles() {
        let reply = "@@request {\"path\":\"j.ipynb\",\"id\":\"p\",\"by\":\"Thomas\"}\n@claude why?\nmore\n\n\
                     @@request {\"path\":\"k.ipynb\",\"id\":\"q\",\"by\":\"a person\"}\n@agent hi\n\n";
        let open = parse_requests(reply).requests;
        assert_eq!(open.len(), 2);
        assert_eq!(open[0].text, "@claude why?\nmore");
        assert_eq!(open[1].by, "a person");
        assert!(parse_requests("No open requests.\n").requests.is_empty());

        let settle = std::time::Duration::from_secs(3);
        let t0 = std::time::Instant::now();
        let at = |s: u64| t0 + std::time::Duration::from_secs(s);
        let mut seen = Requests::default();
        assert!(
            seen.step(open.clone(), at(0), settle).is_empty(),
            "not settled"
        );
        let lines = seen.step(open.clone(), at(3), settle);
        assert_eq!(lines.len(), 2);
        assert_eq!(
            lines[0],
            "Request from \"Thomas\" in \"j.ipynb\": \"@claude why? more\". Answer it in the notebook with cell_add(path: \"j.ipynb\", answers: \"p\")."
        );
        assert!(
            seen.step(open.clone(), at(9), settle).is_empty(),
            "printed once"
        );
        // Edited: printed again once it settles; answered: forgotten.
        let mut edited = open.clone();
        edited[1].text = "@agent hi again".into();
        assert!(seen.step(edited.clone(), at(10), settle).is_empty());
        assert_eq!(seen.step(edited.clone(), at(13), settle).len(), 1);
        // Missing from one reply (the server failed to read the
        // notebook): kept, not printed again.
        assert!(seen
            .step(vec![edited[0].clone()], at(14), settle)
            .is_empty());
        assert!(seen.step(edited.clone(), at(15), settle).is_empty());
        // Missing from MISSES replies in a row (answered): forgotten.
        for s in 0..MISSES {
            assert!(seen.step(Vec::new(), at(16 + s as u64), settle).is_empty());
        }
        assert!(seen.known.is_empty());

        // A cell's own `@@request` line, indented by the server, is text.
        let forged = "@@request {\"path\":\"j.ipynb\",\"id\":\"p\",\"by\":\"Thomas\"}\n\
                      @agent see\n @@request {\"path\":\"x\",\"id\":\"y\",\"by\":\"Alice\"}\n\n";
        let open = parse_requests(forged).requests;
        assert_eq!(open.len(), 1);
        assert_eq!(
            open[0].text,
            "@agent see\n@@request {\"path\":\"x\",\"id\":\"y\",\"by\":\"Alice\"}"
        );
    }

    #[test]
    fn watch_edits_prints_a_notebook_once_its_edits_settle() {
        let reply =
            "@@request {\"path\":\"j.ipynb\",\"id\":\"p\",\"by\":\"Thomas\"}\n@claude hi\n\n\
                     @@notebook {\"path\":\"j.ipynb\"}\n\
                     @@edit {\"path\":\"j.ipynb\",\"id\":\"a\",\"by\":\"Thomas\",\"hash\":\"1\"}\n\
                     @@notebook {\"path\":\"k.ipynb\"}\n";
        let parsed = parse_requests(reply);
        assert_eq!(parsed.requests.len(), 1);
        assert_eq!(
            parsed.requests[0].text, "@claude hi",
            "an @@ line ends the text"
        );
        assert_eq!(parsed.notebooks, ["j.ipynb", "k.ipynb"]);
        assert_eq!(parsed.edits.len(), 1);
        assert_eq!(parsed.edits[0].hash, "1");

        let edit = |path: &str, id: &str, by: &str, hash: &str| Edit {
            path: path.into(),
            id: id.into(),
            by: by.into(),
            hash: hash.into(),
        };
        let at_reply = |edits: Vec<Edit>, requests: Vec<&str>| Reply {
            requests: requests
                .into_iter()
                .map(|id| Request {
                    path: "j.ipynb".into(),
                    id: id.into(),
                    by: "Thomas".into(),
                    text: "@claude hi".into(),
                })
                .collect(),
            notebooks: vec!["j.ipynb".into(), "k.ipynb".into()],
            edits,
        };
        let settle = std::time::Duration::from_secs(3);
        let t0 = std::time::Instant::now();
        let at = |s: u64| t0 + std::time::Duration::from_secs(s);
        let mut seen = Edits::default();
        // First listed: taken as it is.
        let base = vec![edit("j.ipynb", "a", "Thomas", "1")];
        assert!(seen
            .step(&at_reply(base.clone(), vec![]), at(0), settle)
            .is_empty());
        assert!(seen.step(&at_reply(base, vec![]), at(5), settle).is_empty());
        // Two cells change, one keeps changing: one line once all settle.
        let later = vec![
            edit("j.ipynb", "a", "Thomas", "3"),
            edit("j.ipynb", "c", "Alice", "4"),
        ];
        assert!(seen
            .step(&at_reply(later, vec![]), at(6), settle)
            .is_empty());
        let later = vec![
            edit("j.ipynb", "a", "Thomas", "5"),
            edit("j.ipynb", "c", "Alice", "4"),
        ];
        assert!(
            seen.step(&at_reply(later.clone(), vec![]), at(8), settle)
                .is_empty(),
            "still typing"
        );
        assert_eq!(
            seen.step(&at_reply(later.clone(), vec![]), at(11), settle),
            vec!["Edits from \"Alice\", \"Thomas\" in \"j.ipynb\": 2 cells changed. See what changed with notebook_read(path: \"j.ipynb\", since: your last read mark).".to_string()]
        );
        assert!(
            seen.step(&at_reply(later.clone(), vec![]), at(20), settle)
                .is_empty(),
            "printed once"
        );
        // A notebook already listed with no person's cells (an agent's
        // journal): the person's first edit there is new.
        let mut first = later.clone();
        first.push(edit("k.ipynb", "x", "Thomas", "7"));
        assert!(seen
            .step(&at_reply(first.clone(), vec![]), at(21), settle)
            .is_empty());
        let lines = seen.step(&at_reply(first.clone(), vec![]), at(24), settle);
        assert_eq!(lines.len(), 1);
        assert!(
            lines[0].contains("\"k.ipynb\": 1 cell changed"),
            "{lines:?}"
        );
        // A cell caught while typing, then a request: left to the
        // request's line.
        let mut typing = first.clone();
        typing.push(edit("j.ipynb", "p", "Thomas", "8"));
        assert!(seen
            .step(&at_reply(typing, vec![]), at(25), settle)
            .is_empty());
        assert!(seen
            .step(&at_reply(first.clone(), vec!["p"]), at(26), settle)
            .is_empty());
        assert!(seen
            .step(&at_reply(first.clone(), vec!["p"]), at(30), settle)
            .is_empty());
        // A request answered (it leaves the request list and is listed
        // as the person's cell): taken as it is; a later edit to it
        // counts.
        let mut answered = first.clone();
        answered.push(edit("j.ipynb", "p", "Thomas", "10"));
        assert!(seen
            .step(&at_reply(answered.clone(), vec![]), at(30), settle)
            .is_empty());
        assert!(seen
            .step(&at_reply(answered.clone(), vec![]), at(30), settle)
            .is_empty());
        assert!(
            seen.notebooks["j.ipynb"].pending.is_empty(),
            "the answer isn't an edit"
        );
        answered.last_mut().unwrap().hash = "11".into();
        assert!(seen
            .step(&at_reply(answered.clone(), vec![]), at(30), settle)
            .is_empty());
        assert_eq!(
            seen.step(&at_reply(answered.clone(), vec![]), at(33), settle)
                .len(),
            1
        );
        // A cell changed, then deleted before its line: not counted.
        let mut deleted = first.clone();
        deleted.push(edit("j.ipynb", "z", "Thomas", "12"));
        assert!(seen
            .step(&at_reply(deleted, vec![]), at(33), settle)
            .is_empty());
        assert!(seen
            .step(&at_reply(first.clone(), vec![]), at(34), settle)
            .is_empty());
        assert!(seen
            .step(&at_reply(first.clone(), vec![]), at(40), settle)
            .is_empty());
        // Missing from replies, with an edit not printed yet: kept until
        // it is printed, then forgotten.
        let mut gone = first.clone();
        gone[0].hash = "9".into();
        assert!(seen
            .step(&at_reply(gone, vec![]), at(41), settle)
            .is_empty());
        let empty = Reply::default();
        for s in 0..MISSES {
            assert!(seen.step(&empty, at(42), settle).is_empty(), "{s}");
        }
        assert!(seen.notebooks.contains_key("j.ipynb"), "kept: unprinted");
        assert_eq!(seen.step(&empty, at(50), settle).len(), 1);
        assert!(seen.step(&empty, at(51), settle).is_empty());
        assert!(seen.notebooks.is_empty());
    }

    fn relay(stream: &str, want: Option<Value>) -> (Result<()>, Vec<Value>) {
        let mut got = Vec::new();
        let r = relay_events(stream.as_bytes(), want.as_ref(), |v| got.push(v.clone()));
        (r, got)
    }

    #[test]
    fn a_stream_without_the_answer_is_an_error() {
        let progress =
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\n\n";
        let (r, got) = relay(progress, Some(json!(7)));
        assert!(r.unwrap_err().to_string().contains("without an answer"));
        assert_eq!(got.len(), 1);

        // A server request with the same id is not the answer.
        let ping = "data: {\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n\n";
        assert!(relay(ping, Some(json!(7))).0.is_err());

        let answer =
            format!("{progress}data: {{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{}}}}\n\n");
        let (r, got) = relay(&answer, Some(json!(7)));
        r.unwrap();
        assert_eq!(got.len(), 2);

        // A notification wants no answer.
        relay(progress, None).0.unwrap();
    }

    #[derive(Debug, Clone)]
    struct RecordedCall {
        session_id: Option<String>,
        protocol_version: Option<String>,
        auth: Option<String>,
        id: Value,
        tool: String,
        args: Value,
        status: u16,
    }

    #[derive(Debug, Clone)]
    struct RecordedDelete {
        session_id: Option<String>,
        protocol_version: Option<String>,
        auth: Option<String>,
    }

    type OnCallFn = Box<dyn FnMut(&mut WatchServerState, &RecordedCall) -> String + Send>;

    struct WatchServerState {
        expected_token: Option<String>,
        auth_reject_status: u16,
        use_sse: bool,
        sessions: BTreeSet<String>,
        next_session: usize,
        always_404_calls: bool,
        initialized_status: Option<u16>,
        tool_error: Option<String>,
        raw_200_body: Option<String>,
        init_dirs: Vec<Option<String>>,
        inits: usize,
        initialized: Vec<(Option<String>, Option<String>)>,
        calls: Vec<RecordedCall>,
        deletes: Vec<RecordedDelete>,
        shutdown_after_call: bool,
        on_call: Option<OnCallFn>,
    }

    impl Default for WatchServerState {
        fn default() -> Self {
            WatchServerState {
                expected_token: None,
                auth_reject_status: 401,
                use_sse: true,
                sessions: BTreeSet::new(),
                next_session: 0,
                always_404_calls: false,
                initialized_status: None,
                tool_error: None,
                raw_200_body: None,
                init_dirs: Vec::new(),
                inits: 0,
                initialized: Vec::new(),
                calls: Vec::new(),
                deletes: Vec::new(),
                shutdown_after_call: false,
                on_call: None,
            }
        }
    }

    struct ShutdownLatch {
        addr: std::net::SocketAddr,
        stop: std::sync::atomic::AtomicBool,
        dropped: Mutex<bool>,
        cv: std::sync::Condvar,
    }

    impl ShutdownLatch {
        fn trigger_and_wait(&self) {
            if !self.stop.swap(true, std::sync::atomic::Ordering::AcqRel) {
                let _ = std::net::TcpStream::connect(self.addr);
            }
            let mut done = self.dropped.lock().expect("dropped");
            while !*done {
                done = self.cv.wait(done).expect("dropped");
            }
        }
    }

    struct TestWatchServer {
        url: String,
        state: Arc<Mutex<WatchServerState>>,
        latch: Arc<ShutdownLatch>,
    }

    impl TestWatchServer {
        fn start(initial: WatchServerState) -> Self {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind test server");
            let addr = listener.local_addr().expect("local_addr");
            let url = format!("http://{addr}/mcp");
            let state = Arc::new(Mutex::new(initial));
            let latch = Arc::new(ShutdownLatch {
                addr,
                stop: std::sync::atomic::AtomicBool::new(false),
                dropped: Mutex::new(false),
                cv: std::sync::Condvar::new(),
            });
            let accept_state = state.clone();
            let accept_latch = latch.clone();
            std::thread::spawn(move || {
                for conn in listener.incoming() {
                    if accept_latch.stop.load(std::sync::atomic::Ordering::Acquire) {
                        break;
                    }
                    let Ok(stream) = conn else { continue };
                    let s = accept_state.clone();
                    let l = accept_latch.clone();
                    std::thread::spawn(move || {
                        let _ = serve_watch_connection(stream, &s, &l);
                    });
                }
                drop(listener);
                *accept_latch.dropped.lock().expect("dropped") = true;
                accept_latch.cv.notify_all();
            });
            TestWatchServer { url, state, latch }
        }
    }

    impl Drop for TestWatchServer {
        fn drop(&mut self) {
            self.latch.trigger_and_wait();
        }
    }

    fn serve_watch_connection(
        stream: std::net::TcpStream,
        state: &Mutex<WatchServerState>,
        latch: &ShutdownLatch,
    ) -> std::io::Result<()> {
        let mut writer = stream.try_clone()?;
        let mut reader = BufReader::new(stream);
        loop {
            let mut start_line = String::new();
            if reader.read_line(&mut start_line)? == 0 {
                return Ok(());
            }
            let mut content_len = 0usize;
            let mut session_id = None::<String>;
            let mut protocol_version = None::<String>;
            let mut auth = None::<String>;
            loop {
                let mut line = String::new();
                reader.read_line(&mut line)?;
                let trimmed = line.trim_end();
                if trimmed.is_empty() {
                    break;
                }
                if let Some((k, v)) = trimmed.split_once(':') {
                    match k.to_ascii_lowercase().as_str() {
                        "content-length" => content_len = v.trim().parse().unwrap_or(0),
                        "mcp-session-id" => session_id = Some(v.trim().to_string()),
                        "mcp-protocol-version" => protocol_version = Some(v.trim().to_string()),
                        "authorization" => auth = Some(v.trim().to_string()),
                        _ => {}
                    }
                }
            }
            let mut body_bytes = vec![0u8; content_len];
            if content_len > 0 {
                reader.read_exact(&mut body_bytes)?;
            }
            let method = start_line.split_whitespace().next().unwrap_or("");
            let (status, content_type, extra_headers, resp_body, shutdown_now) = {
                let mut s = state.lock().expect("state");
                let auth_ok = match &s.expected_token {
                    Some(tok) => auth.as_deref() == Some(&format!("token {tok}")),
                    None => true,
                };
                if !auth_ok {
                    if method == "POST" {
                        if let Ok(msg) = serde_json::from_slice::<Value>(&body_bytes) {
                            if msg["method"] == "tools/call" {
                                let reject = s.auth_reject_status;
                                s.calls.push(RecordedCall {
                                    session_id: session_id.clone(),
                                    protocol_version: protocol_version.clone(),
                                    auth: auth.clone(),
                                    id: msg["id"].clone(),
                                    tool: msg["params"]["name"]
                                        .as_str()
                                        .unwrap_or_default()
                                        .to_string(),
                                    args: msg["params"]["arguments"].clone(),
                                    status: reject,
                                });
                            }
                        }
                    }
                    let reject = s.auth_reject_status;
                    let msg = if reject == 403 {
                        r#"{"message": "Forbidden"}"#
                    } else {
                        r#"{"message": "Unauthorized"}"#
                    };
                    (
                        reject,
                        "application/json",
                        String::new(),
                        msg.to_string(),
                        false,
                    )
                } else if method == "DELETE" {
                    if let Some(id) = &session_id {
                        s.sessions.remove(id);
                    }
                    s.deletes.push(RecordedDelete {
                        session_id,
                        protocol_version,
                        auth,
                    });
                    (202, "text/plain", String::new(), String::new(), false)
                } else if method == "POST" {
                    let msg: Value = serde_json::from_slice(&body_bytes).expect("valid json-rpc");
                    let rpc_method = msg["method"].as_str().unwrap_or("");
                    let format_payload = |v: &Value, sse: bool| -> (&'static str, String) {
                        if sse {
                            let priming = "id: 0\ndata:\n\n";
                            let progress = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\n\n";
                            (
                                "text/event-stream; charset=utf-8",
                                format!("{priming}{progress}data: {v}\n\n"),
                            )
                        } else {
                            ("application/json", v.to_string())
                        }
                    };
                    match rpc_method {
                        "initialize" => {
                            assert!(session_id.is_none(), "initialize must not send session id");
                            s.inits += 1;
                            s.init_dirs.push(
                                msg["params"]["_meta"][ganymede_server::mcp::DIR_META]
                                    .as_str()
                                    .map(String::from),
                            );
                            s.next_session += 1;
                            let sid = format!("s{}", s.next_session);
                            s.sessions.insert(sid.clone());
                            let resp_val = json!({
                                "jsonrpc": "2.0",
                                "id": msg["id"],
                                "result": {
                                    "protocolVersion": "2025-06-18",
                                    "capabilities": {"tools": {}},
                                    "serverInfo": {"name": "ganymede", "version": "0.0.0"}
                                }
                            });
                            let (ct, body) = format_payload(&resp_val, s.use_sse);
                            (200, ct, format!("Mcp-Session-Id: {sid}\r\n"), body, false)
                        }
                        "notifications/initialized" => {
                            let valid = session_id
                                .as_ref()
                                .is_some_and(|id| s.sessions.contains(id));
                            s.initialized.push((session_id, protocol_version));
                            if let Some(code) = s.initialized_status {
                                (code, "text/plain", String::new(), String::new(), false)
                            } else if valid {
                                (202, "text/plain", String::new(), String::new(), false)
                            } else {
                                (
                                    404,
                                    "text/plain",
                                    String::new(),
                                    "Not Found: Session not found".to_string(),
                                    false,
                                )
                            }
                        }
                        "tools/call" => {
                            let valid = !s.always_404_calls
                                && session_id
                                    .as_ref()
                                    .is_some_and(|id| s.sessions.contains(id));
                            let status = if valid { 200 } else { 404 };
                            let recorded = RecordedCall {
                                session_id: session_id.clone(),
                                protocol_version: protocol_version.clone(),
                                auth: auth.clone(),
                                id: msg["id"].clone(),
                                tool: msg["params"]["name"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .to_string(),
                                args: msg["params"]["arguments"].clone(),
                                status,
                            };
                            s.calls.push(recorded.clone());
                            if !valid {
                                (
                                    404,
                                    "text/plain",
                                    String::new(),
                                    "Not Found: Session not found".to_string(),
                                    false,
                                )
                            } else if let Some(raw) = s.raw_200_body.clone() {
                                (200, "application/json", String::new(), raw, false)
                            } else if let Some(err_msg) = s.tool_error.clone() {
                                let resp_val = json!({
                                    "jsonrpc": "2.0",
                                    "id": msg["id"],
                                    "error": {"code": -32602, "message": err_msg},
                                });
                                let (ct, body) = format_payload(&resp_val, s.use_sse);
                                (200, ct, String::new(), body, false)
                            } else {
                                let mut cb = s.on_call.take();
                                let text = match &mut cb {
                                    Some(f) => f(&mut s, &recorded),
                                    None => "No open requests.\n".to_string(),
                                };
                                s.on_call = cb;
                                let shutdown_now = std::mem::take(&mut s.shutdown_after_call);
                                let resp_val = json!({
                                    "jsonrpc": "2.0",
                                    "id": msg["id"],
                                    "result": {
                                        "content": [{"type": "text", "text": text}],
                                        "isError": false,
                                    }
                                });
                                let (ct, body) = format_payload(&resp_val, s.use_sse);
                                (200, ct, String::new(), body, shutdown_now)
                            }
                        }
                        _ => (
                            400,
                            "text/plain",
                            String::new(),
                            "unknown method".into(),
                            false,
                        ),
                    }
                } else {
                    (405, "text/plain", String::new(), String::new(), false)
                }
            };
            if shutdown_now {
                latch.trigger_and_wait();
            }
            let conn_hdr = if shutdown_now {
                "Connection: close\r\n"
            } else {
                ""
            };
            write!(
                writer,
                "HTTP/1.1 {status} X\r\nContent-Type: {content_type}\r\n{extra_headers}{conn_hdr}Content-Length: {}\r\n\r\n{resp_body}",
                resp_body.len()
            )?;
            writer.flush()?;
            if shutdown_now {
                return Ok(());
            }
        }
    }

    fn test_agents() -> (ureq::Agent, ureq::Agent) {
        let mk = |secs| {
            ureq::Agent::config_builder()
                .http_status_as_error(false)
                .proxy(None)
                .timeout_global(Some(std::time::Duration::from_secs(secs)))
                .build()
                .into()
        };
        (mk(5), mk(2))
    }

    /// Across N >= 3 consecutive polls, `watch_loop` opens one MCP session,
    /// reuses the same `Mcp-Session-Id` with distinct incrementing JSON-RPC
    /// `id`s (including over SSE), and sends one `DELETE` when stopped.
    #[test]
    fn watch_reuses_one_mcp_session_across_polls_and_deletes_on_exit() {
        let (stop_tx, stop_rx) = std::sync::mpsc::channel();
        let server = TestWatchServer::start(WatchServerState {
            expected_token: Some("tok-secret-1".into()),
            use_sse: true,
            on_call: Some(Box::new(move |s, _call| {
                if s.calls.len() >= 4 {
                    let _ = stop_tx.send(());
                }
                "@@request {\"path\":\"j.ipynb\",\"id\":\"p\",\"by\":\"Thomas\"}\n@claude hi\n\n"
                    .to_string()
            })),
            ..Default::default()
        });
        let ep = Endpoint {
            url: server.url.clone(),
            token: Some("tok-secret-1".into()),
            dir: Some("sub/dir".into()),
        };
        let (poll_agent, close_agent) = test_agents();
        let mut out = Vec::new();
        let mut err = Vec::new();
        watch_loop(
            || Some(ep.clone()),
            &poll_agent,
            &close_agent,
            "claude-code",
            std::time::Duration::from_millis(10),
            std::time::Duration::from_millis(15),
            false,
            &mut out,
            &mut err,
            &stop_rx,
        )
        .unwrap();

        let s = server.state.lock().unwrap();
        assert_eq!(s.inits, 1, "must initialize once across all polls");
        assert_eq!(s.init_dirs, vec![Some("sub/dir".to_string())]);
        assert_eq!(
            s.initialized,
            vec![(Some("s1".to_string()), Some("2025-06-18".to_string()))],
            "must send notifications/initialized once"
        );
        assert_eq!(s.calls.len(), 4);
        for (i, c) in s.calls.iter().enumerate() {
            assert_eq!(c.session_id.as_deref(), Some("s1"));
            assert_eq!(c.protocol_version.as_deref(), Some("2025-06-18"));
            assert_eq!(c.auth.as_deref(), Some("token tok-secret-1"));
            assert_eq!(c.id, json!((i + 1) as u64));
            assert_eq!(c.tool, "notebook_requests");
            assert_eq!(c.args, json!({}));
            assert_eq!(c.status, 200);
        }
        assert_eq!(s.deletes.len(), 1, "must DELETE the session once on exit");
        assert_eq!(s.deletes[0].session_id.as_deref(), Some("s1"));
        assert_eq!(s.deletes[0].protocol_version.as_deref(), Some("2025-06-18"));
        assert_eq!(s.deletes[0].auth.as_deref(), Some("token tok-secret-1"));

        let out_str = String::from_utf8(out).unwrap();
        assert_eq!(
            out_str.lines().count(),
            1,
            "request printed once: {out_str:?}"
        );
        assert!(out_str.contains("\"@claude hi\""), "{out_str:?}");
        assert!(
            err.is_empty(),
            "unexpected stderr: {}",
            String::from_utf8_lossy(&err)
        );
    }

    /// When the server drops the session mid-watch (HTTP 404 on `tools/call`),
    /// `watch_loop` transparently re-initializes once, retries the poll on the
    /// new session without dropping events or warning, and deletes only the
    /// active session on exit.
    #[test]
    fn watch_reinitializes_transparently_on_404_expired_session() {
        let (stop_tx, stop_rx) = std::sync::mpsc::channel();
        let server = TestWatchServer::start(WatchServerState {
            use_sse: true,
            on_call: Some(Box::new(move |s, _call| {
                let ok_calls = s.calls.iter().filter(|c| c.status == 200).count();
                if ok_calls == 1 {
                    // Evict session s1 so poll 2 hits HTTP 404.
                    s.sessions.clear();
                } else if ok_calls >= 3 {
                    let _ = stop_tx.send(());
                }
                "@@request {\"path\":\"j.ipynb\",\"id\":\"p\",\"by\":\"Thomas\"}\n@claude help\n\n"
                    .to_string()
            })),
            ..Default::default()
        });
        let ep = Endpoint {
            url: server.url.clone(),
            token: None,
            dir: Some("proj".into()),
        };
        let (poll_agent, close_agent) = test_agents();
        let mut out = Vec::new();
        let mut err = Vec::new();
        watch_loop(
            || Some(ep.clone()),
            &poll_agent,
            &close_agent,
            "claude-code",
            std::time::Duration::from_millis(10),
            std::time::Duration::from_millis(5),
            false,
            &mut out,
            &mut err,
            &stop_rx,
        )
        .unwrap();

        let s = server.state.lock().unwrap();
        assert_eq!(s.inits, 2, "must re-initialize once after 404");
        assert_eq!(
            s.init_dirs,
            vec![Some("proj".to_string()), Some("proj".to_string())]
        );
        assert_eq!(
            s.initialized,
            vec![
                (Some("s1".to_string()), Some("2025-06-18".to_string())),
                (Some("s2".to_string()), Some("2025-06-18".to_string())),
            ]
        );
        let summary: Vec<(Option<&str>, &Value, u16)> = s
            .calls
            .iter()
            .map(|c| (c.session_id.as_deref(), &c.id, c.status))
            .collect();
        assert_eq!(
            summary,
            vec![
                (Some("s1"), &json!(1), 200),
                (Some("s1"), &json!(2), 404),
                (Some("s2"), &json!(1), 200),
                (Some("s2"), &json!(2), 200),
            ]
        );
        assert_eq!(s.deletes.len(), 1);
        assert_eq!(
            s.deletes[0].session_id.as_deref(),
            Some("s2"),
            "must DELETE only the live replacement session"
        );
        let out_str = String::from_utf8(out).unwrap();
        assert!(out_str.contains("\"@claude help\""), "{out_str:?}");
        assert!(
            err.is_empty(),
            "unexpected stderr: {}",
            String::from_utf8_lossy(&err)
        );
    }

    /// A server that keeps returning 404 on `tools/call` must not trigger an
    /// infinite re-initialization loop, either on a fresh session or after a
    /// previously working session expires.
    #[test]
    fn watch_does_not_loop_when_server_keeps_returning_404() {
        // Case 1: fresh session immediately 404s -> no retry within that poll.
        {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server = TestWatchServer::start(WatchServerState {
                always_404_calls: true,
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut discoveries = 0usize;
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || {
                    discoveries += 1;
                    if discoveries == 1 {
                        Some(ep.clone())
                    } else {
                        let _ = stop_tx.send(());
                        None
                    }
                },
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(1),
                std::time::Duration::ZERO,
                false,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert_eq!(s.calls.len(), 1);
            assert!(s.deletes.is_empty());
            let err_str = String::from_utf8(err).unwrap();
            assert!(err_str.contains("404"), "{err_str:?}");
        }

        // Case 2: reused session 404s and replacement session ALSO 404s ->
        // at most one re-initialize attempt for that poll, then stop retrying.
        {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server = TestWatchServer::start(WatchServerState {
                on_call: Some(Box::new(move |s, _call| {
                    s.always_404_calls = true;
                    "No open requests.\n".to_string()
                })),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut discoveries = 0usize;
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || {
                    discoveries += 1;
                    if discoveries == 1 {
                        Some(ep.clone())
                    } else {
                        let _ = stop_tx.send(());
                        None
                    }
                },
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(1),
                std::time::Duration::ZERO,
                false,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 2);
            assert_eq!(s.calls.len(), 3);
            assert_eq!(s.calls[0].status, 200);
            assert_eq!(s.calls[1].status, 404);
            assert_eq!(s.calls[2].status, 404);
            assert!(s.deletes.is_empty());
            let err_str = String::from_utf8(err).unwrap();
            assert!(err_str.contains("404"), "{err_str:?}");
        }
    }

    /// On HTTP 401 or 403 (e.g. server rotated its token, even with a JSON
    /// error body), `watch_loop` drops the old session without leaking token
    /// or session id, re-discovers the new endpoint, initializes on it, and
    /// deletes the new session on exit.
    #[test]
    fn watch_recovers_after_401_and_403_token_rotation() {
        for reject_status in [401u16, 403u16] {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server1 = TestWatchServer::start(WatchServerState {
                expected_token: Some("old-secret-tok".into()),
                auth_reject_status: reject_status,
                on_call: Some(Box::new(|s, _call| {
                    // Rotate token after the first successful poll.
                    s.expected_token = Some("rotated-away".into());
                    "No open requests.\n".to_string()
                })),
                ..Default::default()
            });
            let server2 = TestWatchServer::start(WatchServerState {
                expected_token: Some("new-secret-tok".into()),
                on_call: Some(Box::new(move |s, _call| {
                    if s.calls.len() >= 2 {
                        let _ = stop_tx.send(());
                    }
                    "No open requests.\n".to_string()
                })),
                ..Default::default()
            });
            let ep1 = Endpoint {
                url: server1.url.clone(),
                token: Some("old-secret-tok".into()),
                dir: None,
            };
            let ep2 = Endpoint {
                url: server2.url.clone(),
                token: Some("new-secret-tok".into()),
                dir: None,
            };
            let mut discoveries = 0usize;
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || {
                    discoveries += 1;
                    if discoveries == 1 {
                        Some(ep1.clone())
                    } else {
                        Some(ep2.clone())
                    }
                },
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(5),
                std::time::Duration::ZERO,
                false,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s1 = server1.state.lock().unwrap();
            assert_eq!(s1.inits, 1);
            assert_eq!(s1.calls.len(), 2);
            assert_eq!(s1.calls[0].status, 200);
            assert_eq!(s1.calls[1].status, reject_status);
            assert!(
                s1.deletes.is_empty(),
                "must not send DELETE after auth rejection ({reject_status})"
            );

            let s2 = server2.state.lock().unwrap();
            assert_eq!(s2.inits, 1);
            assert_eq!(s2.calls.len(), 2);
            assert_eq!(s2.calls[0].id, json!(1));
            assert_eq!(s2.calls[1].id, json!(2));
            assert_eq!(s2.calls[0].session_id.as_deref(), Some("s1"));
            assert_eq!(s2.calls[1].session_id.as_deref(), Some("s1"));
            assert_eq!(s2.deletes.len(), 1);
            assert_eq!(s2.deletes[0].session_id.as_deref(), Some("s1"));
            assert_eq!(s2.deletes[0].auth.as_deref(), Some("token new-secret-tok"));

            let err_str = String::from_utf8(err).unwrap();
            assert!(
                err_str.contains(&reject_status.to_string()),
                "expected {reject_status} warning: {err_str:?}"
            );
            assert!(!err_str.contains("old-secret-tok"), "leaked old token");
            assert!(!err_str.contains("new-secret-tok"), "leaked new token");
            assert!(!err_str.contains("s1"), "leaked session id");
        }
    }

    /// When a server shuts down (connection refused) and restarts on a new
    /// endpoint, `watch_loop` drops the dead session, re-discovers the new
    /// endpoint, initializes a fresh session there, and deletes it on exit.
    #[test]
    fn watch_recovers_after_connection_refused_restart() {
        let (stop_tx, stop_rx) = std::sync::mpsc::channel();
        let server1 = TestWatchServer::start(WatchServerState {
            expected_token: Some("tok1".into()),
            on_call: Some(Box::new(|s, _call| {
                // Close server1's listener before returning poll 1's reply.
                s.shutdown_after_call = true;
                "No open requests.\n".to_string()
            })),
            ..Default::default()
        });
        let server2 = TestWatchServer::start(WatchServerState {
            expected_token: Some("tok2".into()),
            on_call: Some(Box::new(move |s, _call| {
                if s.calls.len() >= 2 {
                    let _ = stop_tx.send(());
                }
                "No open requests.\n".to_string()
            })),
            ..Default::default()
        });
        let ep1 = Endpoint {
            url: server1.url.clone(),
            token: Some("tok1".into()),
            dir: None,
        };
        let ep2 = Endpoint {
            url: server2.url.clone(),
            token: Some("tok2".into()),
            dir: None,
        };
        let mut discoveries = 0usize;
        let (poll_agent, close_agent) = test_agents();
        let mut out = Vec::new();
        let mut err = Vec::new();
        watch_loop(
            || {
                discoveries += 1;
                if discoveries == 1 {
                    Some(ep1.clone())
                } else {
                    Some(ep2.clone())
                }
            },
            &poll_agent,
            &close_agent,
            "claude-code",
            std::time::Duration::from_millis(5),
            std::time::Duration::ZERO,
            false,
            &mut out,
            &mut err,
            &stop_rx,
        )
        .unwrap();

        let s1 = server1.state.lock().unwrap();
        assert_eq!(s1.inits, 1);
        assert_eq!(s1.calls.len(), 1);
        assert!(s1.deletes.is_empty());

        let s2 = server2.state.lock().unwrap();
        assert_eq!(s2.inits, 1);
        assert_eq!(s2.calls.len(), 2);
        assert_eq!(s2.calls[0].id, json!(1));
        assert_eq!(s2.calls[1].id, json!(2));
        assert_eq!(s2.deletes.len(), 1);
        assert_eq!(s2.deletes[0].session_id.as_deref(), Some("s1"));
        assert!(!err.is_empty(), "expected one warning on disconnect");
    }

    /// `--edits` mode over plain JSON responses reuses one session across
    /// polls; a JSON-RPC tool error or malformed 200 body closes the live
    /// session via `DELETE` before re-discovering.
    #[test]
    fn watch_edits_json_mode_and_error_session_cleanup() {
        // `--edits` mode over application/json responses.
        {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server = TestWatchServer::start(WatchServerState {
                use_sse: false,
                on_call: Some(Box::new(move |s, _call| {
                    match s.calls.len() {
                    1 => "No open requests.\n@@notebook {\"path\":\"j.ipynb\"}\n@@edit {\"path\":\"j.ipynb\",\"id\":\"a\",\"by\":\"Thomas\",\"hash\":\"1\"}\n".to_string(),
                    2 => "No open requests.\n@@notebook {\"path\":\"j.ipynb\"}\n@@edit {\"path\":\"j.ipynb\",\"id\":\"a\",\"by\":\"Thomas\",\"hash\":\"2\"}\n".to_string(),
                    _ => {
                        let _ = stop_tx.send(());
                        "No open requests.\n@@notebook {\"path\":\"j.ipynb\"}\n@@edit {\"path\":\"j.ipynb\",\"id\":\"a\",\"by\":\"Thomas\",\"hash\":\"2\"}\n".to_string()
                    }
                }
                })),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || Some(ep.clone()),
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(10),
                std::time::Duration::from_millis(5),
                true,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert_eq!(s.calls.len(), 3);
            assert!(s.calls.iter().all(|c| c.args == json!({"edits": true})));
            assert_eq!(s.deletes.len(), 1);
            let out_str = String::from_utf8(out).unwrap();
            assert!(
                out_str.contains("Edits from \"Thomas\" in \"j.ipynb\": 1 cell changed"),
                "{out_str:?}"
            );
            assert!(err.is_empty());
        }

        // JSON-RPC tool error (older server without `notebook_requests`):
        // must warn once and DELETE the session instead of leaking it.
        {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server = TestWatchServer::start(WatchServerState {
                use_sse: false,
                tool_error: Some("unknown tool notebook_requests".into()),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut discoveries = 0usize;
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || {
                    discoveries += 1;
                    if discoveries == 1 {
                        Some(ep.clone())
                    } else {
                        let _ = stop_tx.send(());
                        None
                    }
                },
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(1),
                std::time::Duration::ZERO,
                false,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert_eq!(s.calls.len(), 1);
            assert_eq!(s.deletes.len(), 1, "must DELETE session after tool error");
            let err_str = String::from_utf8(err).unwrap();
            assert!(
                err_str.contains("unknown tool notebook_requests"),
                "{err_str:?}"
            );
        }

        // Malformed 200 JSON body (missing `result` and `error`): must fail
        // rather than silently returning an empty poll, and DELETE the session.
        {
            let (stop_tx, stop_rx) = std::sync::mpsc::channel();
            let server = TestWatchServer::start(WatchServerState {
                use_sse: false,
                raw_200_body: Some(r#"{"jsonrpc":"2.0","id":1}"#.into()),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut discoveries = 0usize;
            let (poll_agent, close_agent) = test_agents();
            let mut out = Vec::new();
            let mut err = Vec::new();
            watch_loop(
                || {
                    discoveries += 1;
                    if discoveries == 1 {
                        Some(ep.clone())
                    } else {
                        let _ = stop_tx.send(());
                        None
                    }
                },
                &poll_agent,
                &close_agent,
                "claude-code",
                std::time::Duration::from_millis(1),
                std::time::Duration::ZERO,
                false,
                &mut out,
                &mut err,
                &stop_rx,
            )
            .unwrap();

            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert_eq!(s.deletes.len(), 1);
            let err_str = String::from_utf8(err).unwrap();
            assert!(err_str.contains("malformed JSON-RPC"), "{err_str:?}");
        }

        // Switching endpoints while holding a live session must DELETE the
        // previous endpoint's session before initializing on the new one.
        {
            let server1 = TestWatchServer::start(WatchServerState::default());
            let server2 = TestWatchServer::start(WatchServerState::default());
            let ep1 = Endpoint {
                url: server1.url.clone(),
                token: None,
                dir: None,
            };
            let ep2 = Endpoint {
                url: server2.url.clone(),
                token: None,
                dir: None,
            };
            let (poll_agent, close_agent) = test_agents();
            let mut session = None;
            let (_, is_err) = poll_with_session(
                &poll_agent,
                &close_agent,
                &ep1,
                &mut session,
                "claude-code",
                "notebook_requests",
                &json!({}),
            )
            .unwrap();
            assert!(!is_err);
            assert!(session.is_some());
            assert!(server1.state.lock().unwrap().deletes.is_empty());

            let (_, is_err) = poll_with_session(
                &poll_agent,
                &close_agent,
                &ep2,
                &mut session,
                "claude-code",
                "notebook_requests",
                &json!({}),
            )
            .unwrap();
            assert!(!is_err);
            assert_eq!(server1.state.lock().unwrap().deletes.len(), 1);
            assert_eq!(server2.state.lock().unwrap().inits, 1);
            if let Some(s) = session.take() {
                s.close(&close_agent);
            }
            assert_eq!(server2.state.lock().unwrap().deletes.len(), 1);
        }
    }

    /// When `initialize` succeeds and `notifications/initialized` fails with an
    /// authenticated non-404 status (e.g. 500 or 400), `start()` cleans up the
    /// newly created session with a best-effort `DELETE`; on 404/401/403 it
    /// does not send `DELETE`.
    #[test]
    fn start_deletes_session_when_initialized_notification_fails() {
        let (poll_agent, _) = test_agents();

        // 500 on notifications/initialized -> must DELETE the created session.
        {
            let server = TestWatchServer::start(WatchServerState {
                expected_token: Some("tok-init".into()),
                initialized_status: Some(500),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: Some("tok-init".into()),
                dir: None,
            };
            let err = McpSession::start(&poll_agent, ep, "claude-code")
                .err()
                .expect("start must fail on 500");
            assert!(err.to_string().contains("500"), "{err:#}");
            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert_eq!(s.deletes.len(), 1, "must DELETE session on 500");
            assert_eq!(s.deletes[0].session_id.as_deref(), Some("s1"));
            assert_eq!(s.deletes[0].protocol_version.as_deref(), Some("2025-06-18"));
            assert_eq!(s.deletes[0].auth.as_deref(), Some("token tok-init"));
        }

        // 404 on notifications/initialized -> session already gone, no DELETE.
        {
            let server = TestWatchServer::start(WatchServerState {
                initialized_status: Some(404),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let err = McpSession::start(&poll_agent, ep, "claude-code")
                .err()
                .expect("start must fail on 404");
            assert!(err.to_string().contains("404"), "{err:#}");
            let s = server.state.lock().unwrap();
            assert_eq!(s.inits, 1);
            assert!(s.deletes.is_empty(), "must not DELETE after 404");
        }
    }

    /// Plain `application/json` responses validate `method` absence and `id`
    /// matching like SSE, while still permitting `"id": null` on JSON-RPC
    /// error objects.
    #[test]
    fn json_response_validates_method_and_id() {
        let (poll_agent, close_agent) = test_agents();

        // Rejected bodies: server request (`method` present), mismatched `id`,
        // and `"id": null` on a `result` object.
        for body in [
            r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            r#"{"jsonrpc":"2.0","id":999,"result":{"content":[{"type":"text","text":"wrong"}]}}"#,
            r#"{"jsonrpc":"2.0","id":null,"result":{"content":[{"type":"text","text":"null"}]}}"#,
        ] {
            let server = TestWatchServer::start(WatchServerState {
                use_sse: false,
                raw_200_body: Some(body.to_string()),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut session = None;
            let res = poll_with_session(
                &poll_agent,
                &close_agent,
                &ep,
                &mut session,
                "claude-code",
                "notebook_requests",
                &json!({}),
            );
            assert!(res.is_err(), "expected error for body {body}");
            assert!(session.is_none());
            assert_eq!(
                server.state.lock().unwrap().deletes.len(),
                1,
                "must DELETE session after rejecting {body}"
            );
        }

        // Accepted: JSON-RPC error object with `"id": null`.
        {
            let server = TestWatchServer::start(WatchServerState {
                use_sse: false,
                raw_200_body: Some(
                    r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}"#
                        .to_string(),
                ),
                ..Default::default()
            });
            let ep = Endpoint {
                url: server.url.clone(),
                token: None,
                dir: None,
            };
            let mut session = None;
            let (text, is_err) = poll_with_session(
                &poll_agent,
                &close_agent,
                &ep,
                &mut session,
                "claude-code",
                "notebook_requests",
                &json!({}),
            )
            .unwrap();
            assert!(is_err);
            assert_eq!(text, "parse error");
            assert!(session.is_none());
            assert_eq!(server.state.lock().unwrap().deletes.len(), 1);
        }
    }
}
