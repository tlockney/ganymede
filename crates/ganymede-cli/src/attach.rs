//! Discovering and attaching to a running Ganymede server (#1005).
//!
//! `ganymede serve`, `ganymede ui`, and `ganymede mcp` scan the Jupyter
//! runtime directory's `jpserver-<pid>.json` files for a live Ganymede server
//! whose `root_dir` contains the target folder and whose `ganymede_version`
//! matches this CLI (`env!("CARGO_PKG_VERSION")`).
//!
//! Security checks applied to every candidate file:
//! - Must be a regular file (never a symlink) owned by the current user with
//!   owner-only permissions (`0600` or stricter on Unix).
//! - Must carry a loopback `http://` or `https://` URL with an explicit
//!   non-zero port and no userinfo, query, or fragment.
//! - Must name a live PID (dead PIDs are skipped before any network request).
//! - Must answer over loopback HTTP without following redirects.
//! - Tokens are never written to stdout, stderr, or logs.

use serde_json::Value;
use std::io::{Read, Write};
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Largest `jpserver-*.json` file we will read.
const MAX_INFO_BYTES: u64 = 64 << 10;

/// Timeout for local HTTP liveness and capability probes.
const PROBE_TIMEOUT: Duration = Duration::from_secs(2);

/// Probe reasons, shared by `probe_mcp` and `not_joined_note`.
const MCP_NOT_ENABLED: &str = "MCP is not enabled on that server";
const NO_MCP_TOKEN: &str = "no valid MCP token in server info";

/// What kind of attachment the caller needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// Full Jupyter REST API access (`ganymede serve`, `ganymede ui`).
    /// When `require_mcp` is true (`ganymede serve --mcp`), the server must
    /// also expose `/mcp`.
    Api { require_mcp: bool },
    /// MCP endpoint access (`ganymede mcp`, `mcp call`, `mcp watch`).
    Mcp,
}

/// A live, compatible Ganymede server covering the target folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunningServer {
    /// Normalized loopback base URL, always ending in `/`, with no token.
    pub url: String,
    /// The running server's process ID.
    pub pid: u32,
    /// The running server's canonicalized `root_dir`.
    pub root_dir: PathBuf,
    /// The running server's Ganymede version.
    pub version: String,
    /// The Jupyter API token from the `0600` info file, if non-empty.
    pub token: Option<String>,
    /// Dedicated `mcp_token` from the `0600` info file, if present and non-empty.
    pub mcp_token: Option<String>,
    /// Target folder relative to `root_dir` (forward-slash separated), or `None`
    /// when the target folder equals `root_dir`.
    pub dir: Option<String>,
}

impl RunningServer {
    /// The token to send to `/mcp`: `mcp_token` when present, else `token`.
    pub fn mcp_auth_token(&self) -> Option<&str> {
        self.mcp_token.as_deref().or(self.token.as_deref())
    }
}

/// Which Ganymede-managed server a server info file describes: the Mac app's
/// (`"ganymede_app": true`) or the background server (`"role": "background"`).
/// A server that is neither (a `ganymede serve` someone started) has none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManagedKind {
    App,
    Background,
}

impl ManagedKind {
    fn from_info(info: &serde_json::Value) -> Option<Self> {
        if info["ganymede_app"].as_bool() == Some(true) {
            Some(ManagedKind::App)
        } else if info["role"].as_str() == Some("background") {
            Some(ManagedKind::Background)
        } else {
            None
        }
    }
}

/// A live Ganymede server covering the target folder whose version differs
/// from this CLI's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VersionMismatch {
    pub url: String,
    pub pid: u32,
    pub root_dir: PathBuf,
    pub server_version: String,
    pub cli_version: String,
    /// The app's or the background server, if it is one.
    pub kind: Option<ManagedKind>,
}

/// A live, version-matching Ganymede server covering the target folder that
/// cannot serve MCP (either `/mcp` is disabled or no valid MCP token is in
/// the server info file).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpUnavailable {
    pub url: String,
    pub pid: u32,
    pub root_dir: PathBuf,
    pub reason: &'static str,
    /// The app's or the background server, if it is one.
    pub kind: Option<ManagedKind>,
}

/// Outcome of scanning the runtime directory for a running Ganymede server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiscoverOutcome {
    /// A compatible live server was found and verified.
    Attach(RunningServer),
    /// No compatible live server was found. Any live incompatible or
    /// MCP-unavailable servers covering the target folder are listed so the
    /// caller can report them clearly.
    None {
        mismatched: Vec<VersionMismatch>,
        mcp_unavailable: Vec<McpUnavailable>,
    },
}

/// Discover a running Ganymede server for `ganymede serve` or `ganymede ui`.
pub fn discover_api(target_dir: &Path, require_mcp: bool) -> DiscoverOutcome {
    let runtime_dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    discover_in(
        &runtime_dir,
        target_dir,
        env!("CARGO_PKG_VERSION"),
        Mode::Api { require_mcp },
    )
}

/// Discover a running Ganymede server for `ganymede mcp` / `mcp call` / `mcp watch`.
pub fn discover_mcp(target_dir: &Path) -> DiscoverOutcome {
    let runtime_dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    discover_in(
        &runtime_dir,
        target_dir,
        env!("CARGO_PKG_VERSION"),
        Mode::Mcp,
    )
}

/// Core discovery logic parameterized over `runtime_dir` and `cli_version`
/// for deterministic testing.
pub fn discover_in(
    runtime_dir: &Path,
    target_dir: &Path,
    cli_version: &str,
    mode: Mode,
) -> DiscoverOutcome {
    let Ok(target) = target_dir.canonicalize() else {
        return DiscoverOutcome::None {
            mismatched: Vec::new(),
            mcp_unavailable: Vec::new(),
        };
    };

    let Ok(entries) = std::fs::read_dir(runtime_dir) else {
        return DiscoverOutcome::None {
            mismatched: Vec::new(),
            mcp_unavailable: Vec::new(),
        };
    };

    struct Candidate {
        depth: usize,
        modified: SystemTime,
        url: String,
        pid: u32,
        root_dir: PathBuf,
        version: Option<String>,
        kind: Option<ManagedKind>,
        token: Option<String>,
        mcp_token: Option<String>,
        dir: Option<String>,
    }

    let mut candidates = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !(name.starts_with("jpserver-") && name.ends_with(".json")) {
            continue;
        }
        let path = entry.path();
        let Some((info, modified)) = read_private_info_file(&path) else {
            continue;
        };

        // Only consider Ganymede servers (plain jupyter_server files lack
        // `ganymede_version` and `ganymede_app`).
        let version = non_empty_str(&info["ganymede_version"]).map(str::to_string);
        let is_ganymede_app = info["ganymede_app"].as_bool() == Some(true);
        if version.is_none() && !is_ganymede_app {
            continue;
        }

        let Some(pid) = info["pid"].as_u64().and_then(|p| u32::try_from(p).ok()) else {
            continue;
        };
        if !pid_is_alive(pid) {
            tracing::debug!(
                "skipping stale server info {} (pid {pid} is not running)",
                path.display()
            );
            continue;
        }

        let Some(raw_url) = non_empty_str(&info["url"]) else {
            continue;
        };
        let Some(url) = validate_loopback_url(raw_url) else {
            tracing::debug!(
                "skipping server info {} with non-loopback or invalid url",
                path.display()
            );
            continue;
        };

        let Some((server_root, dir)) = match_server_root(&info, &target, mode) else {
            continue;
        };

        let token = non_empty_str(&info["token"]).map(str::to_string);
        let mcp_token = non_empty_str(&info["mcp_token"]).map(str::to_string);
        let depth = server_root.components().count();

        candidates.push(Candidate {
            depth,
            modified,
            url,
            pid,
            root_dir: server_root,
            version,
            kind: ManagedKind::from_info(&info),
            token,
            mcp_token,
            dir,
        });
    }

    // Prefer the deepest (most specific) root_dir, then the newest info file.
    candidates.sort_by(|a, b| {
        b.depth
            .cmp(&a.depth)
            .then_with(|| b.modified.cmp(&a.modified))
    });

    let agent = probe_agent();
    let mut mismatched = Vec::new();
    let mut mcp_unavailable = Vec::new();
    let cli_base = ganymede_server::update::base_version(cli_version);

    for c in candidates {
        // First verify the server actually responds over loopback HTTP.
        if !probe_api_alive(&agent, &c.url) {
            tracing::debug!("skipping unresponsive server at {} (pid {})", c.url, c.pid);
            continue;
        }

        // Check `ganymede_version` from the server info file.
        let reported_version = c.version.as_deref().unwrap_or("unknown");
        if ganymede_server::update::base_version(reported_version) != cli_base {
            mismatched.push(VersionMismatch {
                url: c.url,
                pid: c.pid,
                root_dir: c.root_dir,
                server_version: reported_version.to_string(),
                cli_version: cli_version.to_string(),
                kind: c.kind,
            });
            continue;
        }

        match mode {
            Mode::Api { require_mcp } => {
                if !probe_api_status(&agent, &c.url, c.token.as_deref()) {
                    continue;
                }
                if let Some(live_ver) = probe_live_version(&agent, &c.url, c.token.as_deref()) {
                    if ganymede_server::update::base_version(&live_ver) != cli_base {
                        mismatched.push(VersionMismatch {
                            url: c.url,
                            pid: c.pid,
                            root_dir: c.root_dir,
                            server_version: live_ver,
                            cli_version: cli_version.to_string(),
                            kind: c.kind,
                        });
                        continue;
                    }
                }
                if require_mcp {
                    let mcp_tok = c.mcp_token.as_deref().or(c.token.as_deref());
                    if let Err(reason) = probe_mcp(&agent, &c.url, mcp_tok) {
                        mcp_unavailable.push(McpUnavailable {
                            url: c.url,
                            pid: c.pid,
                            root_dir: c.root_dir,
                            reason,
                            kind: c.kind,
                        });
                        continue;
                    }
                }
                return DiscoverOutcome::Attach(RunningServer {
                    url: c.url,
                    pid: c.pid,
                    root_dir: c.root_dir,
                    version: reported_version.to_string(),
                    token: c.token,
                    mcp_token: c.mcp_token,
                    dir: c.dir,
                });
            }
            Mode::Mcp => {
                if let Some(live_ver) = probe_live_version(&agent, &c.url, c.token.as_deref()) {
                    if ganymede_server::update::base_version(&live_ver) != cli_base {
                        mismatched.push(VersionMismatch {
                            url: c.url,
                            pid: c.pid,
                            root_dir: c.root_dir,
                            server_version: live_ver,
                            cli_version: cli_version.to_string(),
                            kind: c.kind,
                        });
                        continue;
                    }
                }
                let mcp_tok = c.mcp_token.as_deref().or(c.token.as_deref());
                match probe_mcp(&agent, &c.url, mcp_tok) {
                    Ok(()) => {
                        return DiscoverOutcome::Attach(RunningServer {
                            url: c.url,
                            pid: c.pid,
                            root_dir: c.root_dir,
                            version: reported_version.to_string(),
                            token: c.token,
                            mcp_token: c.mcp_token,
                            dir: c.dir,
                        });
                    }
                    Err(reason) => {
                        mcp_unavailable.push(McpUnavailable {
                            url: c.url,
                            pid: c.pid,
                            root_dir: c.root_dir,
                            reason,
                            kind: c.kind,
                        });
                    }
                }
            }
        }
    }

    DiscoverOutcome::None {
        mismatched,
        mcp_unavailable,
    }
}

/// A running Ganymede server, as `ganymede restart` sees it.
#[derive(Clone, PartialEq, Eq)]
pub struct ListedServer {
    pub pid: u32,
    /// Normalized loopback base URL, ending in `/`, with no token.
    pub url: String,
    /// Its root directory, or its mounts' names.
    pub serves: String,
    pub token: Option<String>,
    /// Its info file says it can restart in place.
    pub restart_in_place: bool,
}

/// The Ganymede servers with an info file in `runtime_dir` that are
/// running and answer, by pid: the same checks as discovery makes of a
/// file, its URL and its process.
pub fn running_servers(runtime_dir: &Path) -> Vec<ListedServer> {
    let Ok(entries) = std::fs::read_dir(runtime_dir) else {
        return Vec::new();
    };
    let agent = probe_agent();
    let mut servers: Vec<ListedServer> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let name = name.to_str()?;
            if !(name.starts_with("jpserver-") && name.ends_with(".json")) {
                return None;
            }
            let (info, _) = read_private_info_file(&entry.path())?;
            non_empty_str(&info["ganymede_version"])?;
            let pid = u32::try_from(info["pid"].as_u64()?).ok()?;
            if !pid_is_alive(pid) {
                return None;
            }
            let url = validate_loopback_url(non_empty_str(&info["url"])?)?;
            if !probe_api_alive(&agent, &url) {
                return None;
            }
            let serves = match non_empty_str(&info["root_dir"]) {
                Some(root) => root.to_string(),
                None => info["mounts"]
                    .as_array()
                    .map(|m| {
                        let names: Vec<&str> =
                            m.iter().filter_map(|m| m["name"].as_str()).collect();
                        format!("mounts {}", names.join(", "))
                    })
                    .unwrap_or_default(),
            };
            Some(ListedServer {
                pid,
                url,
                serves,
                token: non_empty_str(&info["token"]).map(str::to_string),
                restart_in_place: info["restart_in_place"].as_bool() == Some(true),
            })
        })
        .collect();
    servers.sort_by_key(|s| s.pid);
    servers
}

/// What the info file of the server with `pid` says, for one that
/// [`running_servers`] leaves out because it listens beyond loopback. Only
/// the file is read: nothing is sent to the address in it.
pub struct OwnInfo {
    pub url: String,
    pub loopback: bool,
    /// `ganymede_started`, which each start of a server changes.
    pub started: Option<String>,
}

/// The info file of `pid` in `runtime_dir`, with the same private-file
/// checks as discovery makes.
pub fn own_info(runtime_dir: &Path, pid: u32) -> Option<OwnInfo> {
    let (info, _) = read_private_info_file(&runtime_dir.join(format!("jpserver-{pid}.json")))?;
    let url = non_empty_str(&info["url"])?.to_string();
    Some(OwnInfo {
        loopback: validate_loopback_url(&url).is_some(),
        url,
        started: non_empty_str(&info["ganymede_started"]).map(str::to_string),
    })
}

/// Human-readable message written to stderr when a CLI command attaches to an
/// existing running server. Never includes tokens.
pub fn attached_message(command: &str, server: &RunningServer) -> String {
    format!(
        "ganymede {command}: attached to running Ganymede {} at {} (pid {}, root {}); \
         pass --own-server to start a separate server",
        server.version,
        server.url,
        server.pid,
        server.root_dir.display()
    )
}

/// Write clear warnings to stderr when live covering servers were found but
/// could not be attached to (version mismatch or MCP disabled). Never
/// includes tokens.
pub fn warn_not_attached(
    command: &str,
    mismatched: &[VersionMismatch],
    mcp_unavailable: &[McpUnavailable],
) {
    for m in mismatched {
        eprintln!(
            "ganymede {command}: not attaching to running Ganymede {} at {} (pid {}, root {}): \
             version mismatch (CLI is {}); starting own server",
            m.server_version,
            m.url,
            m.pid,
            m.root_dir.display(),
            m.cli_version
        );
    }
    for u in mcp_unavailable {
        eprintln!(
            "ganymede {command}: not attaching to running Ganymede at {} (pid {}, root {}): \
             {}; starting own server",
            u.url,
            u.pid,
            u.root_dir.display(),
            u.reason
        );
    }
}

/// The line `ganymede mcp` gives its own server for agents when an app or
/// background server covers the folder but couldn't be joined: which server,
/// why, and what the person can do. `None` when no skipped server is one of
/// those (a plain `ganymede serve` isn't named), so replies stay as they are.
/// Never includes tokens.
pub fn not_joined_note(
    mismatched: &[VersionMismatch],
    mcp_unavailable: &[McpUnavailable],
) -> Option<String> {
    let name = |kind: ManagedKind| match kind {
        ManagedKind::App => "Ganymede.app's server",
        ManagedKind::Background => "the Ganymede background server",
    };
    let open = |kind: ManagedKind| match kind {
        ManagedKind::App => "Notebooks open in the app",
        ManagedKind::Background => "Notebooks open there",
    };
    if let Some((u, kind)) = mcp_unavailable.iter().find_map(|u| u.kind.map(|k| (u, k))) {
        let (why, fix) = match u.reason {
            MCP_NOT_ENABLED => (
                "MCP is off there: Settings › General › MCP".to_string(),
                "ask the person to turn MCP on and restart this session",
            ),
            NO_MCP_TOKEN => (
                "it refused this session's MCP token".to_string(),
                "ask the person to restart the app and this session",
            ),
            other => (
                other.to_string(),
                "ask the person to restart the app and this session",
            ),
        };
        return Some(format!(
            "Not using {} on this Mac ({why}). {} are read-only here; {fix}.",
            name(kind),
            open(kind)
        ));
    }
    let (m, kind) = mismatched.iter().find_map(|m| m.kind.map(|k| (m, k)))?;
    Some(format!(
        "Not using {} on this Mac (it runs Ganymede {}, this ganymede is {}). {} are read-only \
         here; use the app's ganymede command (Settings › General › Command Line Tool) and \
         restart this session.",
        name(kind),
        m.server_version,
        m.cli_version,
        open(kind)
    ))
}

/// Build the display URL (never containing a token) and the browser-open URL
/// (containing `?token=` when the server uses token auth) for `ganymede ui`.
pub fn ui_urls(server: &RunningServer) -> (String, String) {
    let display = match &server.dir {
        Some(dir) => format!("{}?dir={}", server.url, percent_encode_query(dir)),
        None => server.url.clone(),
    };
    let open = match (&server.dir, &server.token) {
        (Some(dir), Some(tok)) => format!(
            "{}?dir={}&token={}",
            server.url,
            percent_encode_query(dir),
            percent_encode_query(tok)
        ),
        (None, Some(tok)) => format!("{}?token={}", server.url, percent_encode_query(tok)),
        (_, None) => display.clone(),
    };
    (display, open)
}

/// Write a private `0600` HTML redirect file in the Jupyter runtime dir so
/// `ganymede ui` can open an authenticated URL without placing the token in
/// the browser opener's command-line arguments.
pub fn write_attach_redirect(pid: u32, open_url: &str) -> Option<PathBuf> {
    let dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    write_attach_redirect_in(&dir, pid, open_url)
}

/// [`write_attach_redirect`] into an explicit `runtime_dir` (testable).
pub fn write_attach_redirect_in(runtime_dir: &Path, pid: u32, open_url: &str) -> Option<PathBuf> {
    if !runtime_dir.is_dir() {
        return None;
    }
    let escaped = html_attr(open_url);
    let html = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    \
         <meta http-equiv=\"refresh\" content=\"1;url={escaped}\" />\n    \
         <title>Opening Ganymede</title>\n</head>\n<body>\n\n<p>\n    \
         This page should redirect you to Ganymede. If it doesn't,\n    \
         <a href=\"{escaped}\">click here to open Ganymede</a>.\n</p>\n\n</body>\n</html>\n"
    );
    let path = runtime_dir.join(format!("ganymede-attach-{pid}-open.html"));
    let mut tmp = tempfile::Builder::new()
        .prefix(".ganymede-attach-")
        .tempfile_in(runtime_dir)
        .ok()?;
    tmp.write_all(html.as_bytes()).ok()?;
    tmp.as_file().sync_all().ok()?;
    tmp.persist(&path).ok()?;
    Some(path)
}

/// Matches `target` (canonicalized) against a server info file's single
/// `root_dir`, or — in [`Mode::Mcp`] — against its `mounts` list. Returns
/// `(matched_canonical_root, dir_meta)` where `dir_meta` is relative to the
/// single root (or `<mount>` / `<mount>/<subpath>` for a multi-root server).
fn match_server_root(info: &Value, target: &Path, mode: Mode) -> Option<(PathBuf, Option<String>)> {
    if let Some(raw_root) = non_empty_str(&info["root_dir"]) {
        let server_root = Path::new(raw_root).canonicalize().ok()?;
        if target.starts_with(&server_root) {
            let dir = dir_under(target, &server_root);
            return Some((server_root, dir));
        }
        return None;
    }
    if !matches!(mode, Mode::Mcp) {
        return None;
    }
    let mounts = info["mounts"].as_array()?;
    let mut best: Option<(usize, PathBuf, String)> = None;
    for entry in mounts {
        let Some(name) = non_empty_str(&entry["name"]) else {
            continue;
        };
        if name.starts_with('.') || name.contains(['/', '\\', '\0']) {
            continue;
        }
        let Some(raw_path) = non_empty_str(&entry["path"]) else {
            continue;
        };
        let Ok(mount_root) = Path::new(raw_path).canonicalize() else {
            continue;
        };
        if !target.starts_with(&mount_root) {
            continue;
        }
        let dir = match dir_under(target, &mount_root) {
            Some(sub) => format!("{name}/{sub}"),
            None => name.to_string(),
        };
        let depth = mount_root.components().count();
        if best.as_ref().is_none_or(|(d, _, _)| depth > *d) {
            best = Some((depth, mount_root, dir));
        }
    }
    best.map(|(_, root, dir)| (root, Some(dir)))
}

/// `target` relative to `server_root` (which contains it), as a forward-slash
/// API path; `None` when they are the same directory.
pub fn dir_under(target: &Path, server_root: &Path) -> Option<String> {
    let rest = target.strip_prefix(server_root).ok()?;
    let dir = rest
        .components()
        .map(|c| c.as_os_str().to_string_lossy())
        .collect::<Vec<_>>()
        .join("/");
    (!dir.is_empty()).then_some(dir)
}

/// Validate that `raw` is a loopback `http://` or `https://` base URL with
/// an explicit non-zero port and no userinfo, query, or fragment. Returns
/// the normalized base URL ending with `/`.
pub fn validate_loopback_url(raw: &str) -> Option<String> {
    let uri: ureq::http::Uri = raw.parse().ok()?;
    let scheme = uri.scheme_str()?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return None;
    }
    if uri.query().is_some() || raw.contains('#') {
        return None;
    }
    let authority = uri.authority()?;
    if authority.as_str().contains('@') {
        return None;
    }
    let port = authority.port_u16()?;
    if port == 0 {
        return None;
    }
    let host = authority.host();
    if !is_loopback_host(host) {
        return None;
    }
    let path = uri.path();
    let trimmed = path.trim_end_matches('/');
    let normalized_path = if trimmed.is_empty() {
        "/".to_string()
    } else {
        format!("{trimmed}/")
    };
    Some(format!(
        "{}://{}{}",
        scheme.to_ascii_lowercase(),
        authority.as_str(),
        normalized_path
    ))
}

fn is_loopback_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    let bare = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    bare.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

/// Read and parse a `jpserver-*.json` file only if it is a regular file
/// (not a symlink) owned by this user with owner-only (`0600` or stricter)
/// permissions on Unix.
fn read_private_info_file(path: &Path) -> Option<(Value, SystemTime)> {
    let sym = std::fs::symlink_metadata(path).ok()?;
    if !sym.file_type().is_file() {
        tracing::debug!("skipping non-regular server info {}", path.display());
        return None;
    }
    #[cfg(unix)]
    if !is_private_owned_file(&sym) {
        tracing::debug!(
            "skipping server info {} with unsafe ownership or permissions",
            path.display()
        );
        return None;
    }

    let file = std::fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file() {
        return None;
    }
    #[cfg(unix)]
    if !is_private_owned_file(&meta) {
        tracing::debug!(
            "skipping server info {} with unsafe ownership or permissions",
            path.display()
        );
        return None;
    }

    let modified = meta.modified().unwrap_or(UNIX_EPOCH);
    let mut text = String::new();
    let n = file
        .take(MAX_INFO_BYTES + 1)
        .read_to_string(&mut text)
        .ok()?;
    if n as u64 > MAX_INFO_BYTES {
        return None;
    }
    let info: Value = serde_json::from_str(&text).ok()?;
    info.is_object().then_some((info, modified))
}

#[cfg(unix)]
fn is_private_owned_file(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    meta.uid() == current_uid() && (meta.mode() & 0o077) == 0
}

#[cfg(unix)]
fn current_uid() -> u32 {
    extern "C" {
        fn getuid() -> u32;
    }
    // SAFETY: POSIX `getuid` has no preconditions and cannot fail.
    unsafe { getuid() }
}

/// Whether a process with `pid` currently exists.
pub fn pid_is_alive(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else {
        return false;
    };
    if pid <= 0 {
        return false;
    }
    #[cfg(unix)]
    {
        extern "C" {
            fn kill(pid: i32, sig: i32) -> i32;
        }
        // SAFETY: `pid > 0` is verified above, and signal 0 performs only an
        // existence/permission check without sending any signal.
        let rc = unsafe { kill(pid, 0) };
        rc == 0 || std::io::Error::last_os_error().kind() == std::io::ErrorKind::PermissionDenied
    }
    #[cfg(not(unix))]
    {
        // On non-Unix platforms, liveness is verified by the loopback HTTP probe.
        true
    }
}

fn non_empty_str(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| !s.is_empty())
}

fn probe_agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .http_status_as_error(false)
        .proxy(None)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_global(Some(PROBE_TIMEOUT))
        .build()
        .into()
}

/// Unauthenticated liveness probe against `GET {base}api`.
fn probe_api_alive(agent: &ureq::Agent, base: &str) -> bool {
    let url = format!("{base}api");
    let Ok(mut resp) = agent.get(&url).call() else {
        return false;
    };
    if resp.status().as_u16() != 200 {
        return false;
    }
    let mut body = String::new();
    if resp
        .body_mut()
        .as_reader()
        .take(MAX_INFO_BYTES)
        .read_to_string(&mut body)
        .is_err()
    {
        return false;
    }
    serde_json::from_str::<Value>(&body)
        .ok()
        .is_some_and(|v| v.is_object())
}

/// Authenticated probe against `GET {base}api/status` verifying that `token`
/// (or no token when auth is disabled) grants Jupyter REST API access.
fn probe_api_status(agent: &ureq::Agent, base: &str, token: Option<&str>) -> bool {
    let url = format!("{base}api/status");
    let mut req = agent.get(&url);
    if let Some(t) = token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    match req.call() {
        Ok(resp) => resp.status().as_u16() == 200,
        Err(_) => false,
    }
}

/// Optional live version check via `GET {base}api/update`. Returns `Some(ver)`
/// when the endpoint responds with a JSON object containing a non-empty
/// `"running"` string; `None` if unavailable.
fn probe_live_version(agent: &ureq::Agent, base: &str, token: Option<&str>) -> Option<String> {
    let url = format!("{base}api/update");
    let mut req = agent.get(&url);
    if let Some(t) = token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    let mut resp = req.call().ok()?;
    if resp.status().as_u16() != 200 {
        return None;
    }
    let mut body = String::new();
    resp.body_mut()
        .as_reader()
        .take(MAX_INFO_BYTES)
        .read_to_string(&mut body)
        .ok()?;
    let v: Value = serde_json::from_str(&body).ok()?;
    non_empty_str(&v["running"]).map(str::to_string)
}

/// Probe `GET {base}mcp`: a bare GET without a session is refused by rmcp
/// (e.g. 405/406/400), whereas a server without MCP returns 404 and an
/// unauthorized request returns 401/403.
fn probe_mcp(agent: &ureq::Agent, base: &str, token: Option<&str>) -> Result<(), &'static str> {
    let url = format!("{base}mcp");
    let mut req = agent.get(&url).header("Accept", "text/event-stream");
    if let Some(t) = token {
        req = req.header("Authorization", &format!("token {t}"));
    }
    match req.call() {
        Ok(resp) => match resp.status().as_u16() {
            404 => Err(MCP_NOT_ENABLED),
            401 | 403 => Err(NO_MCP_TOKEN),
            _ => Ok(()),
        },
        Err(_) => Err("server did not respond on /mcp"),
    }
}

/// Percent-encode a single query parameter value (RFC 3986 unreserved bytes
/// left literal, all others `%XX`).
fn percent_encode_query(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                out.push(b as char);
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn html_attr(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::{BufRead, BufReader};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    /// Minimal loopback HTTP mock server for unit tests.
    struct MockServer {
        port: u16,
        stop: Arc<AtomicBool>,
        handle: Option<std::thread::JoinHandle<()>>,
    }

    impl MockServer {
        fn start<F>(handler: F) -> Self
        where
            F: Fn(&str, &str, Option<&str>) -> (u16, &'static str, String) + Send + Sync + 'static,
        {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            listener.set_nonblocking(true).unwrap();
            let stop = Arc::new(AtomicBool::new(false));
            let stop_flag = stop.clone();
            let handler = Arc::new(handler);
            let handle = std::thread::spawn(move || {
                while !stop_flag.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            let _ = stream.set_nonblocking(false);
                            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                            let mut reader = BufReader::new(stream.try_clone().unwrap());
                            let mut req_line = String::new();
                            if reader.read_line(&mut req_line).is_err() {
                                continue;
                            }
                            let mut parts = req_line.split_whitespace();
                            let method = parts.next().unwrap_or("");
                            let path = parts.next().unwrap_or("/");
                            let mut auth = None;
                            loop {
                                let mut line = String::new();
                                if reader.read_line(&mut line).unwrap_or(0) == 0
                                    || line == "\r\n"
                                    || line == "\n"
                                {
                                    break;
                                }
                                if let Some((k, v)) = line.split_once(':') {
                                    if k.eq_ignore_ascii_case("authorization") {
                                        auth = Some(v.trim().to_string());
                                    }
                                }
                            }
                            let (status, ctype, body) = handler(method, path, auth.as_deref());
                            let resp = format!(
                                "HTTP/1.1 {status} OK\r\nContent-Type: {ctype}\r\n\
                                 Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                                body.len()
                            );
                            let _ = stream.write_all(resp.as_bytes());
                            let _ = stream.flush();
                        }
                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        Err(_) => break,
                    }
                }
            });
            Self {
                port,
                stop,
                handle: Some(handle),
            }
        }

        fn url(&self) -> String {
            format!("http://127.0.0.1:{}/", self.port)
        }
    }

    impl Drop for MockServer {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Relaxed);
            let _ = std::net::TcpStream::connect(("127.0.0.1", self.port));
            if let Some(h) = self.handle.take() {
                let _ = h.join();
            }
        }
    }

    fn write_info_0600(runtime: &Path, name: &str, value: &Value) -> PathBuf {
        let path = runtime.join(name);
        std::fs::write(&path, serde_json::to_vec_pretty(value).unwrap()).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        path
    }

    fn standard_mock(
        token: &'static str,
        mcp_token: Option<&'static str>,
        mcp_enabled: bool,
        running_version: &'static str,
    ) -> MockServer {
        MockServer::start(move |_method, path, auth| {
            let api_ok = token.is_empty() || auth == Some(&format!("token {token}"));
            let mcp_ok = api_ok || mcp_token.is_some_and(|t| auth == Some(&format!("token {t}")));
            match path {
                "/api" => (200, "application/json", r#"{"version":"2.21.1"}"#.into()),
                "/api/status" => {
                    if api_ok {
                        (200, "application/json", r#"{"kernels":0}"#.into())
                    } else {
                        (403, "application/json", r#"{"message":"Forbidden"}"#.into())
                    }
                }
                "/api/update" => {
                    if api_ok {
                        (
                            200,
                            "application/json",
                            json!({"enabled": false, "running": running_version}).to_string(),
                        )
                    } else {
                        (403, "application/json", r#"{"message":"Forbidden"}"#.into())
                    }
                }
                "/mcp" => {
                    if !mcp_enabled {
                        (404, "text/plain", "not found".into())
                    } else if !mcp_ok {
                        (403, "application/json", r#"{"message":"Forbidden"}"#.into())
                    } else {
                        (405, "text/plain", "method not allowed".into())
                    }
                }
                _ => (404, "text/plain", "not found".into()),
            }
        })
    }

    #[test]
    fn validates_only_loopback_urls() {
        assert_eq!(
            validate_loopback_url("http://127.0.0.1:8888/"),
            Some("http://127.0.0.1:8888/".into())
        );
        assert_eq!(
            validate_loopback_url("http://127.0.0.1:8888/jupyter"),
            Some("http://127.0.0.1:8888/jupyter/".into())
        );
        assert_eq!(
            validate_loopback_url("http://[::1]:8888/"),
            Some("http://[::1]:8888/".into())
        );
        assert_eq!(
            validate_loopback_url("http://localhost:8888/"),
            Some("http://localhost:8888/".into())
        );
        for bad in [
            "http://0.0.0.0:8888/",
            "http://[::]:8888/",
            "http://192.168.1.10:8888/",
            "http://evil.example:8888/",
            "http://127.0.0.1.evil.example:8888/",
            "http://user@127.0.0.1:8888/",
            "http://127.0.0.1:8888/?token=abc",
            "http://127.0.0.1:8888/#frag",
            "http://127.0.0.1/",
            "http://127.0.0.1:0/",
            "ftp://127.0.0.1:8888/",
        ] {
            assert_eq!(validate_loopback_url(bad), None, "{bad}");
        }
    }

    #[test]
    fn ui_urls_keep_token_out_of_display_url() {
        let server = RunningServer {
            url: "http://127.0.0.1:8888/".into(),
            pid: 42,
            root_dir: PathBuf::from("/tmp/root"),
            version: "0.18.0".into(),
            token: Some("s3cr3t&tok".into()),
            mcp_token: None,
            dir: Some("my folder/sub".into()),
        };
        let (display, open) = ui_urls(&server);
        assert_eq!(display, "http://127.0.0.1:8888/?dir=my%20folder%2Fsub");
        assert!(!display.contains("s3cr3t"), "{display}");
        assert_eq!(
            open,
            "http://127.0.0.1:8888/?dir=my%20folder%2Fsub&token=s3cr3t%26tok"
        );
    }

    #[test]
    fn discovers_matching_server_for_root_subdir_and_symlink() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("workspace");
        let sub = root.join("nested/proj");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&sub).unwrap();

        let mock = standard_mock("secret", None, true, "0.18.0");
        write_info_0600(
            &runtime,
            "jpserver-live.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "ganymede_version": "0.18.0",
                "version": "2.21.1"
            }),
        );

        // Exact root match.
        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        let DiscoverOutcome::Attach(s) = out else {
            panic!("expected attach: {out:?}");
        };
        assert_eq!(s.url, mock.url());
        assert_eq!(s.dir, None);

        // Subdirectory match.
        let out = discover_in(&runtime, &sub, "0.18.0", Mode::Api { require_mcp: false });
        let DiscoverOutcome::Attach(s) = out else {
            panic!("expected attach: {out:?}");
        };
        assert_eq!(s.dir.as_deref(), Some("nested/proj"));

        // Symlink pointing into the server's root.
        #[cfg(unix)]
        {
            let link = tmp.path().join("link-to-proj");
            std::os::unix::fs::symlink(&sub, &link).unwrap();
            let out = discover_in(&runtime, &link, "0.18.0", Mode::Api { require_mcp: false });
            let DiscoverOutcome::Attach(s) = out else {
                panic!("expected attach through symlink: {out:?}");
            };
            assert_eq!(s.dir.as_deref(), Some("nested/proj"));
        }

        // Outside root_dir (including sibling prefix).
        let outside = tmp.path().join("workspace-other");
        std::fs::create_dir_all(&outside).unwrap();
        let out = discover_in(
            &runtime,
            &outside,
            "0.18.0",
            Mode::Api { require_mcp: false },
        );
        assert_eq!(
            out,
            DiscoverOutcome::None {
                mismatched: Vec::new(),
                mcp_unavailable: Vec::new(),
            }
        );
    }

    #[test]
    fn skips_stale_dead_pid_and_unresponsive_and_non_ganymede() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();

        // Even pointing at a live mock server, a dead PID is skipped on Unix
        // before any HTTP probe.
        let mock = standard_mock("secret", None, true, "0.18.0");
        #[cfg(unix)]
        {
            let mut child = std::process::Command::new("true").spawn().unwrap();
            let dead_pid = child.id();
            let _ = child.wait();
            write_info_0600(
                &runtime,
                &format!("jpserver-{dead_pid}.json"),
                &json!({
                    "url": mock.url(),
                    "pid": dead_pid,
                    "root_dir": root,
                    "token": "secret",
                    "ganymede_version": "0.18.0",
                }),
            );
        }

        // A live PID pointing at an unreachable port is skipped.
        let closed_port = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        write_info_0600(
            &runtime,
            "jpserver-unresponsive.json",
            &json!({
                "url": format!("http://127.0.0.1:{closed_port}/"),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "ganymede_version": "0.18.0",
            }),
        );

        // Plain jupyter_server (no ganymede_version) must also be skipped.
        write_info_0600(
            &runtime,
            "jpserver-jupyter.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "version": "2.21.1",
            }),
        );

        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        assert_eq!(
            out,
            DiscoverOutcome::None {
                mismatched: Vec::new(),
                mcp_unavailable: Vec::new(),
            }
        );
    }

    #[test]
    fn refuses_version_mismatch_with_details() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();

        let mock = standard_mock("secret", None, true, "0.17.0");
        write_info_0600(
            &runtime,
            "jpserver-old.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "ganymede_version": "0.17.0",
            }),
        );

        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        let DiscoverOutcome::None { mismatched, .. } = out else {
            panic!("expected mismatch: {out:?}");
        };
        assert_eq!(mismatched.len(), 1);
        assert_eq!(mismatched[0].server_version, "0.17.0");
        assert_eq!(mismatched[0].cli_version, "0.18.0");
    }

    #[test]
    fn refuses_live_api_version_mismatch() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();

        // Server info claims 0.18.0, but /api/update reports 0.16.0.
        let mock = standard_mock("secret", None, true, "0.16.0");
        write_info_0600(
            &runtime,
            "jpserver-live.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "ganymede_version": "0.18.0",
            }),
        );

        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        let DiscoverOutcome::None { mismatched, .. } = out else {
            panic!("expected mismatch: {out:?}");
        };
        assert_eq!(mismatched.len(), 1);
        assert_eq!(mismatched[0].server_version, "0.16.0");
    }

    #[cfg(unix)]
    #[test]
    fn rejects_world_readable_and_symlinked_server_info() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();

        let mock = standard_mock("secret", None, true, "0.18.0");
        let info = json!({
            "url": mock.url(),
            "pid": std::process::id(),
            "root_dir": root,
            "token": "secret",
            "ganymede_version": "0.18.0",
        });

        let open_file = write_info_0600(&runtime, "jpserver-wide.json", &info);
        std::fs::set_permissions(&open_file, std::fs::Permissions::from_mode(0o644)).unwrap();

        let real = write_info_0600(tmp.path(), "real.json", &info);
        std::os::unix::fs::symlink(&real, runtime.join("jpserver-link.json")).unwrap();

        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        assert_eq!(
            out,
            DiscoverOutcome::None {
                mismatched: Vec::new(),
                mcp_unavailable: Vec::new(),
            }
        );
    }

    #[test]
    fn mcp_uses_mcp_token_and_reports_disabled_mcp() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();

        // Server info with MCP-only token: MCP attaches, API does not.
        let mock = standard_mock("full-secret", Some("mcp-only"), true, "0.18.0");
        write_info_0600(
            &runtime,
            "jpserver-mcp.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "mcp-only",
                "ganymede_version": "0.18.0",
            }),
        );

        let out = discover_in(&runtime, &root, "0.18.0", Mode::Mcp);
        let DiscoverOutcome::Attach(s) = out else {
            panic!("expected MCP attach: {out:?}");
        };
        assert_eq!(s.mcp_auth_token(), Some("mcp-only"));

        // API mode refuses because `mcp-only` gets 403 on `/api/status`.
        let out = discover_in(&runtime, &root, "0.18.0", Mode::Api { require_mcp: false });
        assert!(matches!(out, DiscoverOutcome::None { .. }), "{out:?}");

        // Server with MCP disabled: MCP reports mcp_unavailable.
        let runtime2 = tmp.path().join("runtime2");
        std::fs::create_dir_all(&runtime2).unwrap();
        let mock_no_mcp = standard_mock("secret", None, false, "0.18.0");
        write_info_0600(
            &runtime2,
            "jpserver-nomcp.json",
            &json!({
                "url": mock_no_mcp.url(),
                "pid": std::process::id(),
                "root_dir": root,
                "token": "secret",
                "ganymede_version": "0.18.0",
            }),
        );
        let out = discover_in(&runtime2, &root, "0.18.0", Mode::Mcp);
        let DiscoverOutcome::None {
            mismatched,
            mcp_unavailable,
        } = out
        else {
            panic!("expected mcp_unavailable: {out:?}");
        };
        assert!(mismatched.is_empty());
        assert_eq!(mcp_unavailable.len(), 1);
        assert!(mcp_unavailable[0].reason.contains("not enabled"));
    }

    /// Run `discover_in` in MCP mode against one fake server info file
    /// (`extra` merged in) whose mock reports `server_version` and has MCP
    /// on or off.
    fn skipped_server(
        extra: serde_json::Value,
        mcp: bool,
        server_version: &'static str,
    ) -> DiscoverOutcome {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let root = tmp.path().join("root");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        let mock = standard_mock("secret", None, mcp, server_version);
        let mut info = json!({
            "url": mock.url(),
            "pid": std::process::id(),
            "root_dir": root,
            "token": "secret",
            "ganymede_version": server_version,
        });
        for (k, v) in extra.as_object().unwrap() {
            info[k] = v.clone();
        }
        write_info_0600(&runtime, "jpserver-x.json", &info);
        discover_in(&runtime, &root, "0.18.0", Mode::Mcp)
    }

    #[test]
    fn skipped_servers_carry_whether_they_are_the_app_or_background() {
        for (extra, want) in [
            (json!({"ganymede_app": true}), Some(ManagedKind::App)),
            (json!({"role": "background"}), Some(ManagedKind::Background)),
            (json!({}), None),
        ] {
            // MCP off.
            let DiscoverOutcome::None {
                mcp_unavailable, ..
            } = skipped_server(extra.clone(), false, "0.18.0")
            else {
                panic!("expected mcp_unavailable");
            };
            assert_eq!(mcp_unavailable.len(), 1);
            assert_eq!(mcp_unavailable[0].kind, want, "{extra}");
            // Version mismatch.
            let DiscoverOutcome::None { mismatched, .. } =
                skipped_server(extra.clone(), true, "0.17.0")
            else {
                panic!("expected mismatch");
            };
            assert_eq!(mismatched.len(), 1);
            assert_eq!(mismatched[0].kind, want, "{extra}");
        }
    }

    fn unavailable(reason: &'static str, kind: Option<ManagedKind>) -> McpUnavailable {
        McpUnavailable {
            url: "http://127.0.0.1:1/".into(),
            pid: 1,
            root_dir: PathBuf::from("/r"),
            reason,
            kind,
        }
    }

    fn mismatch(kind: Option<ManagedKind>) -> VersionMismatch {
        VersionMismatch {
            url: "http://127.0.0.1:1/".into(),
            pid: 1,
            root_dir: PathBuf::from("/r"),
            server_version: "0.17.0".into(),
            cli_version: "0.18.0".into(),
            kind,
        }
    }

    #[test]
    fn not_joined_note_names_the_server_and_reason() {
        let off = "MCP is not enabled on that server";
        assert_eq!(
            not_joined_note(&[], &[unavailable(off, Some(ManagedKind::App))]).unwrap(),
            "Not using Ganymede.app's server on this Mac (MCP is off there: Settings › General › MCP). \
             Notebooks open in the app are read-only here; ask the person to turn MCP on and restart this session."
        );
        assert_eq!(
            not_joined_note(&[], &[unavailable(off, Some(ManagedKind::Background))]).unwrap(),
            "Not using the Ganymede background server on this Mac (MCP is off there: Settings › General › MCP). \
             Notebooks open there are read-only here; ask the person to turn MCP on and restart this session."
        );
        assert_eq!(
            not_joined_note(&[mismatch(Some(ManagedKind::App))], &[]).unwrap(),
            "Not using Ganymede.app's server on this Mac (it runs Ganymede 0.17.0, this ganymede is 0.18.0). \
             Notebooks open in the app are read-only here; use the app's ganymede command \
             (Settings › General › Command Line Tool) and restart this session."
        );
        let token = not_joined_note(
            &[],
            &[unavailable(
                "no valid MCP token in server info",
                Some(ManagedKind::App),
            )],
        )
        .unwrap();
        assert!(
            token.contains("refused this session's MCP token"),
            "{token}"
        );
        let other = not_joined_note(
            &[],
            &[unavailable(
                "server did not respond on /mcp",
                Some(ManagedKind::App),
            )],
        )
        .unwrap();
        assert!(
            other.contains("(server did not respond on /mcp)"),
            "{other}"
        );
    }

    #[test]
    fn not_joined_note_is_none_without_an_app_or_background_server() {
        assert_eq!(not_joined_note(&[], &[]), None);
        assert_eq!(
            not_joined_note(
                &[mismatch(None)],
                &[unavailable("MCP is not enabled on that server", None)]
            ),
            None
        );
    }

    #[test]
    fn deepest_root_wins_when_multiple_servers_match() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let parent = tmp.path().join("parent");
        let child = parent.join("child");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&child).unwrap();

        let mock_parent = standard_mock("p", None, true, "0.18.0");
        let mock_child = standard_mock("c", None, true, "0.18.0");
        write_info_0600(
            &runtime,
            "jpserver-1.json",
            &json!({
                "url": mock_parent.url(),
                "pid": std::process::id(),
                "root_dir": parent,
                "token": "p",
                "ganymede_version": "0.18.0",
            }),
        );
        write_info_0600(
            &runtime,
            "jpserver-2.json",
            &json!({
                "url": mock_child.url(),
                "pid": std::process::id(),
                "root_dir": child,
                "token": "c",
                "ganymede_version": "0.18.0",
            }),
        );

        let out = discover_in(&runtime, &child, "0.18.0", Mode::Api { require_mcp: false });
        let DiscoverOutcome::Attach(s) = out else {
            panic!("expected attach: {out:?}");
        };
        assert_eq!(s.url, mock_child.url());
        assert_eq!(s.dir, None);
    }

    #[test]
    fn attach_redirect_file_is_private_and_escapes_html() {
        let dir = tempfile::tempdir().unwrap();
        let path = write_attach_redirect_in(
            dir.path(),
            1234,
            "http://127.0.0.1:8888/?dir=a&token=s3cr3t",
        )
        .expect("redirect file");
        let html = std::fs::read_to_string(&path).unwrap();
        assert!(
            html.contains("url=http://127.0.0.1:8888/?dir=a&amp;token=s3cr3t\""),
            "{html}"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[test]
    fn mcp_discovery_matches_multi_root_mounts_and_sets_dir_meta() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime = tmp.path().join("runtime");
        let work = tmp.path().join("work");
        let work_sub = work.join("sub/deep");
        let docs = tmp.path().join("docs");
        let other = tmp.path().join("unmounted");
        std::fs::create_dir_all(&runtime).unwrap();
        std::fs::create_dir_all(&work_sub).unwrap();
        std::fs::create_dir_all(&docs).unwrap();
        std::fs::create_dir_all(&other).unwrap();

        let mock = standard_mock("tok", None, true, "0.18.0");
        write_info_0600(
            &runtime,
            "jpserver-99.json",
            &json!({
                "url": mock.url(),
                "pid": std::process::id(),
                "token": "tok",
                "ganymede_version": "0.18.0",
                "mounts": [
                    { "name": "Work", "path": work.canonicalize().unwrap() },
                    { "name": "Docs", "path": docs.canonicalize().unwrap() }
                ]
            }),
        );

        // Inside mount root -> dir = "Work"
        let DiscoverOutcome::Attach(s) = discover_in(&runtime, &work, "0.18.0", Mode::Mcp) else {
            panic!("expected attach for mount root");
        };
        assert_eq!(s.url, mock.url());
        assert_eq!(s.dir.as_deref(), Some("Work"));

        // Inside nested subfolder -> dir = "Work/sub/deep"
        let DiscoverOutcome::Attach(s) = discover_in(&runtime, &work_sub, "0.18.0", Mode::Mcp)
        else {
            panic!("expected attach for mount subfolder");
        };
        assert_eq!(s.dir.as_deref(), Some("Work/sub/deep"));

        // Inside second mount -> dir = "Docs"
        let DiscoverOutcome::Attach(s) = discover_in(&runtime, &docs, "0.18.0", Mode::Mcp) else {
            panic!("expected attach for second mount");
        };
        assert_eq!(s.dir.as_deref(), Some("Docs"));

        // Unmounted folder -> None
        assert!(matches!(
            discover_in(&runtime, &other, "0.18.0", Mode::Mcp),
            DiscoverOutcome::None { .. }
        ));

        // API mode (ganymede serve/ui) does not attach to a multi-root info file without root_dir.
        assert!(matches!(
            discover_in(&runtime, &work, "0.18.0", Mode::Api { require_mcp: false }),
            DiscoverOutcome::None { .. }
        ));
    }
}
