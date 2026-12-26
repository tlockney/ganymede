//! `ganymede mcp`: notebooks for agents, over the Model Context Protocol
//! (#245).
//!
//! The tools work on document rooms ([`crate::collab`]) and the server's
//! kernels, so an agent's edits and outputs show up live in JupyterLab
//! (with the collaboration extensions) and are saved like anyone else's.
//! They are shaped around journaling an analysis as it happens: open a
//! notebook, run code that is recorded as cells, add Markdown narration,
//! read back a compact view. Cells are named by their stable ids.
//!
//! Served two ways: `/mcp` on `ganymede serve --mcp` (streamable HTTP,
//! behind the token and the `Host` check), and `ganymede mcp` over stdio,
//! which uses a running server's `/mcp` or runs one in-process.
//!
//! What goes back to the model follows nb-cli's format: an `@@cell` line
//! with the cell's index, id and type, its source, and an `@@output` line
//! per output with plain text after it. HTML is stripped, ANSI colours
//! are removed, tracebacks keep the last frames, and an output longer than
//! 4,000 characters is written to a file named by its sha256, whose path
//! is given instead. Images are sent as image content only with
//! `--images`.
//!
//! Notebooks created with `notebook_open` carry `metadata.ganymede.journal =
//! true`. Cells an agent writes carry `metadata.ganymede.agent = {"by", "mode",
//! "at"}`: `by` is the client's name, `mode` is `executed` (ran in the
//! kernel), `recorded` (a step that ran elsewhere) or `note`. Scratch runs
//! (`cell_run` with `record: false`) run in the kernel, sharing its state,
//! and leave nothing in the notebook. `cell_edit` keeps the source it
//! replaces in `history` (the last [`HISTORY_LIMIT`] of them).
//!
//! `notebook_read` and `notebook_open` end with a read mark, which
//! `notebook_read(since)` takes to list only what others changed since
//! (see the `marks` module).

mod marks;
#[cfg(test)]
mod reference;
pub(crate) mod search;
mod skills;
mod snapshot;

use crate::collab::{hold_notebook, notebook_room_id, with_notebook, DeleteIf, Hold, Listing};
use crate::folder;
use crate::room_ops;
use crate::AppState;
use base64::Engine as _;
use ganymede_api::sessions::KernelRef;
use ganymede_api::SessionCreate;
use ganymede_contents::{ContentType, GetOptions, SaveRequest};
use ganymede_documents::schema::{self, Roots};
use ganymede_documents::yrs::{Array, Map, MapRef, Out, ReadTxn, TransactionMut};
use ganymede_documents::{Effects, Room};
use ganymede_nbformat::{Cell, Notebook, Output};
use rmcp::handler::server::router::prompt::PromptRouter;
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::*;
use rmcp::service::RequestContext;
use rmcp::{prompt, prompt_handler, prompt_router, schemars, tool, tool_handler, tool_router};
use rmcp::{ErrorData as McpError, RoleServer, ServerHandler};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::Digest;
use std::borrow::Cow;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Outputs longer than this go to a file.
const INLINE_LIMIT: usize = 4000;
/// Traceback frames kept, from the end.
const TRACEBACK_FRAMES: usize = 5;
/// How long `cell_run` waits by default.
const DEFAULT_TIMEOUT_SECS: u64 = 600;

/// How `ganymede mcp` and `/mcp` behave.
#[derive(Debug, Clone, Default)]
pub struct McpOptions {
    /// No notebook edits, no execution.
    pub read_only: bool,
    /// Edits, but no execution.
    pub no_execute: bool,
    /// Send images to the model as image content.
    pub images: bool,
    /// Where long outputs and snapshot images go; `ganymede-mcp-outputs`
    /// in the Jupyter runtime dir when `None`.
    pub outputs_dir: Option<PathBuf>,
    /// Why `ganymede mcp` didn't join the Mac app's or the background
    /// server on this machine: one line, added to `notebook_open` and to
    /// the refusal of an edit or run on a notebook the other server owns.
    pub not_joined: Option<String>,
}

/// A server's `/mcp`: its options, read marks, and per-client state for
/// sessionless (`2026-07-28`) HTTP clients.
pub struct McpState {
    opts: Arc<McpOptions>,
    marks: Arc<Mutex<marks::Marks>>,
    clients: Arc<Mutex<Clients>>,
    reaper: AtomicBool,
    /// `mcp_token`: accepted here and by no other route.
    token: Option<Arc<str>>,
}

impl McpState {
    pub fn new(opts: McpOptions) -> Self {
        McpState {
            opts: Arc::new(opts),
            marks: Arc::default(),
            clients: Arc::new(Mutex::new(Clients::new(CLIENTS_LIMIT, SESSION_IDLE))),
            reaper: AtomicBool::new(false),
            token: None,
        }
    }

    /// Accept `token` on `/mcp` beside the server's, and nowhere else
    /// (#766). `None` or empty: no such token.
    pub fn with_token(mut self, token: Option<String>) -> Self {
        self.token = token.filter(|t| !t.is_empty()).map(Into::into);
        self
    }

    /// Non-secret live MCP mode reported by `GET /api/status` (#1059):
    /// `"read_only"`, `"edit_only"`, or `"full"`.
    pub fn mode_str(&self) -> &'static str {
        if self.opts.read_only {
            "read_only"
        } else if self.opts.no_execute {
            "edit_only"
        } else {
            "full"
        }
    }

    /// Override the capacity and idle lifetime of sessionless (`2026-07-28`)
    /// client state; for tests.
    #[doc(hidden)]
    pub fn with_client_limits(self, limit: usize, idle: Duration) -> Self {
        *self.clients.lock().expect("clients") = Clients::new(limit, idle);
        self
    }

    /// `mcp_token`, for published pages to replace.
    pub(crate) fn token(&self) -> Option<&str> {
        self.token.as_deref()
    }
}

/// How long an MCP session or sessionless HTTP client may go without a
/// request before its state (and room holds) is dropped. `ganymede mcp`
/// starts a new session when the server has ended its own.
const SESSION_IDLE: Duration = Duration::from_secs(60 * 60);

/// How many sessionless (`2026-07-28`) HTTP clients a server keeps state
/// for at once; expired and inactive entries go first, then the least
/// recently used.
const CLIENTS_LIMIT: usize = 256;

/// `/mcp`, streamable HTTP, behind the API's auth or `mcp_token`
/// (`auth` below). The `Host` check is the server's own
/// (`allow_remote_access`), so rmcp's is off.
pub fn router(state: AppState, mcp: &McpState) -> axum::Router {
    use rmcp::transport::streamable_http_server::{
        session::local::LocalSessionManager, StreamableHttpServerConfig, StreamableHttpService,
    };
    ensure_reaper(mcp);
    let opts = mcp.opts.clone();
    let marks = mcp.marks.clone();
    let clients = mcp.clients.clone();
    let app_state = state.clone();
    // rmcp ends a session after 5 idle minutes; an agent often waits
    // longer on its user. A session holds its notebooks' rooms open, so
    // the limit stays, for clients that never end theirs.
    let mut sessions = LocalSessionManager::default();
    sessions.session_config.keep_alive = Some(SESSION_IDLE);
    let config = StreamableHttpServerConfig::default().disable_allowed_hosts();
    let service: StreamableHttpService<Notebooks, LocalSessionManager> = StreamableHttpService::new(
        move || {
            Ok(Notebooks::with_clients(
                app_state.clone(),
                opts.clone(),
                marks.clone(),
                clients.clone(),
            ))
        },
        Arc::new(sessions),
        config,
    );
    axum::Router::new()
        .route_service("/mcp", service)
        .route_layer(axum::middleware::from_fn_with_state(
            (state, mcp.token.clone()),
            auth,
        ))
}

/// Spawns at most one background reaper per [`McpState`] to drop idle
/// sessionless (`2026-07-28`) client states and release their room holds
/// even when no further `/mcp` requests arrive. Holds only a `Weak`
/// reference so the task exits once the server stops.
fn ensure_reaper(mcp: &McpState) {
    if mcp.reaper.swap(true, Ordering::AcqRel) {
        return;
    }
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        mcp.reaper.store(false, Ordering::Release);
        return;
    };
    let idle_ttl = mcp.clients.lock().expect("clients").idle_ttl;
    let period = idle_ttl.clamp(Duration::from_millis(25), Duration::from_secs(60));
    let weak = Arc::downgrade(&mcp.clients);
    handle.spawn(async move {
        let mut tick = tokio::time::interval(period);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        tick.tick().await;
        loop {
            tick.tick().await;
            let Some(clients) = weak.upgrade() else {
                break;
            };
            let expired = clients
                .lock()
                .expect("clients")
                .sweep_expired(tokio::time::Instant::now());
            drop(expired);
        }
    });
}

/// Which authentication principal `/mcp`'s `auth` middleware admitted,
/// carried in HTTP request extensions so sessionless `2026-07-28` clients
/// using different credentials never share state.
#[derive(Clone, Debug, PartialEq, Eq)]
enum AuthPrincipal {
    McpToken,
    ServerToken,
    Cookie([u8; 32]),
    Anonymous,
}

/// `/mcp`'s auth: `mcp_token` passes here, with no login cookie set, so
/// it reaches no other route; anything else goes through the API's auth,
/// except a tailnet login (`[tailscale] allow`), which `/mcp` refuses.
async fn auth(
    axum::extract::State((state, token)): axum::extract::State<(AppState, Option<Arc<str>>)>,
    mut req: axum::http::Request<axum::body::Body>,
    next: axum::middleware::Next,
) -> axum::response::Response {
    if state.token.is_some()
        && token
            .as_deref()
            .is_some_and(|t| crate::auth::sends_token(t, req.headers(), req.uri().query()))
    {
        req.extensions_mut().insert(AuthPrincipal::McpToken);
        return next.run(req).await;
    }
    let principal = if state.token.is_none() {
        AuthPrincipal::Anonymous
    } else if crate::auth::identify(&state, req.headers(), req.uri().query(), None)
        == Some(crate::auth::Via::Token)
    {
        AuthPrincipal::ServerToken
    } else {
        let name = crate::auth::login_cookie_name(req.headers());
        let cookie = crate::auth::request_cookie(req.headers(), &name).unwrap_or_default();
        AuthPrincipal::Cookie(sha2::Sha256::digest(cookie.as_bytes()).into())
    };
    req.extensions_mut().insert(principal);
    crate::auth::api_with(state, req, next, false).await
}

/// Opaque fixed-size key for a sessionless (`2026-07-28`) HTTP client's
/// state, derived by hashing its auth principal and client identity.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct ClientKey([u8; 32]);

impl ClientKey {
    fn derive(
        principal: &AuthPrincipal,
        explicit_id: Option<&str>,
        client_info: Option<&Implementation>,
    ) -> Self {
        let mut h = sha2::Sha256::new();
        let feed = |h: &mut sha2::Sha256, tag: &[u8], bytes: &[u8]| {
            h.update((tag.len() as u64).to_le_bytes());
            h.update(tag);
            h.update((bytes.len() as u64).to_le_bytes());
            h.update(bytes);
        };
        match principal {
            AuthPrincipal::McpToken => feed(&mut h, b"auth", b"mcp-token"),
            AuthPrincipal::ServerToken => feed(&mut h, b"auth", b"server-token"),
            AuthPrincipal::Cookie(hash) => feed(&mut h, b"auth-cookie", hash),
            AuthPrincipal::Anonymous => feed(&mut h, b"auth", b"anonymous"),
        }
        if let Some(id) = explicit_id {
            feed(&mut h, b"explicit", id.as_bytes());
        } else if let Some(info) = client_info.filter(|i| !i.name.trim().is_empty()) {
            feed(&mut h, b"client-name", info.name.as_bytes());
            feed(&mut h, b"client-version", info.version.as_bytes());
        } else {
            feed(&mut h, b"default", b"");
        }
        ClientKey(h.finalize().into())
    }
}

/// Per-client MCP state: owned by a legacy session for its lifetime, or
/// stored in [`Clients`] for a sessionless (`2026-07-28`) HTTP client.
struct ClientState {
    /// The notebook this connection last opened, for tools called
    /// without `path`. Per client, so agents sharing a server don't
    /// redirect each other.
    current: Mutex<Option<String>>,
    /// The rooms of notebooks this connection used, by room id, kept open
    /// while it lasts so cell ids stay the same: a notebook without ids
    /// (nbformat 4.4 and older) gets new ones each time its room opens.
    holds: Mutex<HashMap<String, Hold>>,
    /// This connection's read mark token for each notebook it read. Held
    /// in its own `Arc` so late-run callbacks can read the latest token
    /// even after `ClientState` (and its room `holds`) has been dropped.
    tokens: Arc<Mutex<HashMap<String, String>>>,
    /// The name the MCP client gave when it connected or in request `_meta`,
    /// for crediting its edits in the room and recognising requests to it.
    client: Mutex<String>,
    /// The directory, under the root, that this connection's relative
    /// paths start from: the agent's own folder (`DIR_META` / `DIR_HEADER`).
    /// `None` resolves paths against the root, as before.
    dir: Mutex<Option<String>>,
}

impl Default for ClientState {
    fn default() -> Self {
        ClientState {
            current: Mutex::default(),
            holds: Mutex::default(),
            tokens: Arc::default(),
            client: Mutex::new("agent".into()),
            dir: Mutex::default(),
        }
    }
}

impl ClientState {
    /// Whether this client holds no open notebook, room hold, or read mark.
    fn is_idle_empty(&self) -> bool {
        self.current.lock().expect("current").is_none()
            && self.holds.lock().expect("holds").is_empty()
            && self.tokens.lock().expect("tokens").is_empty()
    }
}

struct ClientEntry {
    state: Arc<ClientState>,
    last_used: tokio::time::Instant,
    used: u64,
}

/// Bounded, TTL-expiring per-client state store for sessionless
/// (`2026-07-28`) HTTP clients on `/mcp`.
struct Clients {
    entries: HashMap<ClientKey, ClientEntry>,
    clock: u64,
    limit: usize,
    idle_ttl: Duration,
}

impl Clients {
    fn new(limit: usize, idle_ttl: Duration) -> Self {
        Clients {
            entries: HashMap::new(),
            clock: 0,
            limit: limit.max(1),
            idle_ttl,
        }
    }

    /// Removes entries idle for at least `idle_ttl` and returns them so the
    /// caller can drop them (and release their room holds) outside the lock.
    fn sweep_expired(&mut self, now: tokio::time::Instant) -> Vec<Arc<ClientState>> {
        let ttl = self.idle_ttl;
        let expired: Vec<ClientKey> = self
            .entries
            .iter()
            .filter(|(_, e)| now.saturating_duration_since(e.last_used) >= ttl)
            .map(|(k, _)| *k)
            .collect();
        expired
            .into_iter()
            .filter_map(|k| self.entries.remove(&k).map(|e| e.state))
            .collect()
    }

    /// Returns the live state for `key` (creating a fresh one when absent
    /// or expired) along with any evicted entries to drop outside the lock.
    fn get_or_create(
        &mut self,
        key: ClientKey,
        now: tokio::time::Instant,
    ) -> (Arc<ClientState>, Vec<Arc<ClientState>>) {
        let mut evicted = Vec::new();
        self.clock += 1;
        let clock = self.clock;
        if let Some(entry) = self.entries.get_mut(&key) {
            if now.saturating_duration_since(entry.last_used) < self.idle_ttl {
                entry.last_used = now;
                entry.used = clock;
                return (entry.state.clone(), evicted);
            }
            if let Some(old) = self.entries.remove(&key) {
                evicted.push(old.state);
            }
        }
        if self.entries.len() >= self.limit {
            evicted.extend(self.sweep_expired(now));
        }
        while self.entries.len() >= self.limit {
            // Prefer evicting an entry without active notebook state before
            // evicting one holding open notebooks, room holds, or read marks.
            let victim = self
                .entries
                .iter()
                .filter(|(_, e)| e.state.is_idle_empty())
                .min_by_key(|(_, e)| e.used)
                .or_else(|| self.entries.iter().min_by_key(|(_, e)| e.used))
                .map(|(k, _)| *k);
            let Some(victim) = victim else {
                break;
            };
            if let Some(old) = self.entries.remove(&victim) {
                evicted.push(old.state);
            }
        }
        let state = Arc::new(ClientState::default());
        self.entries.insert(
            key,
            ClientEntry {
                state: state.clone(),
                last_used: now,
                used: clock,
            },
        );
        (state, evicted)
    }

    /// Refreshes `last_used` if `key` exists and is not expired, returning
    /// its live state and any expired entry to drop outside the lock.
    fn touch_existing(
        &mut self,
        key: ClientKey,
        now: tokio::time::Instant,
    ) -> (Option<Arc<ClientState>>, Option<Arc<ClientState>>) {
        self.clock += 1;
        let clock = self.clock;
        if let Some(entry) = self.entries.get_mut(&key) {
            if now.saturating_duration_since(entry.last_used) < self.idle_ttl {
                entry.last_used = now;
                entry.used = clock;
                return (Some(entry.state.clone()), None);
            }
            return (None, self.entries.remove(&key).map(|e| e.state));
        }
        (None, None)
    }
}

/// The MCP server: one per legacy MCP session, or one per HTTP request on
/// protocol `2026-07-28` (binding its `conn` to the client's shared entry
/// in `clients`).
#[derive(Clone)]
pub struct Notebooks {
    state: AppState,
    opts: Arc<McpOptions>,
    /// Per-client state: owned by a legacy session, or bound per request
    /// from `clients` on sessionless `2026-07-28` HTTP requests.
    conn: Arc<ClientState>,
    /// Shared per-client state table for sessionless (`2026-07-28`) HTTP
    /// clients on `/mcp`.
    clients: Option<Arc<Mutex<Clients>>>,
    /// Every connection's read marks, shared across the server.
    marks: Arc<Mutex<marks::Marks>>,
    /// True once `initialize` has run on this handler (legacy session).
    session: Arc<AtomicBool>,
    tool_router: ToolRouter<Self>,
    prompt_router: PromptRouter<Self>,
}

/// The `_meta` key on `initialize` (or `2026-07-28` requests) that sets a
/// connection's directory: the agent's folder relative to the server root,
/// such as `Users/me/analysis` on a server rooted at `/`. Paths without a
/// leading `/` then start from it, and paths in answers are shown from it,
/// so an agent's `a.ipynb` is the file in its own folder.
pub const DIR_META: &str = "ganymede/dir";

/// The HTTP header equivalent of [`DIR_META`] for direct HTTP clients.
pub const DIR_HEADER: &str = "x-ganymede-dir";

/// The `_meta` key that distinguishes multiple `2026-07-28` HTTP clients
/// sharing the same credential and `clientInfo`.
pub const CLIENT_META: &str = "ganymede/client";

/// The HTTP header equivalent of [`CLIENT_META`] for direct HTTP clients.
pub const CLIENT_HEADER: &str = "x-ganymede-client";

/// The local date for a byline: the day without padding and the full
/// English month, as in `2 January 2026`.
fn local_date(now: &jiff::ZonedDateTime) -> String {
    now.strftime("%-d %B %Y").to_string()
}

/// Whether `dir` can be a connection's directory: no `..` segment and no
/// backslash, so it stays under the root.
fn valid_dir(dir: &str) -> bool {
    !dir.contains('\\') && dir.split('/').all(|part| part != "..")
}

/// `path` (an API path from the root) as a connection whose directory is
/// `dir` sees it: relative to `dir` when below it, otherwise (`dir`
/// itself too) from the root with a leading `/`.
fn show_from(dir: Option<&str>, path: &str) -> String {
    let Some(dir) = dir.filter(|d| !d.is_empty()) else {
        return path.to_string();
    };
    match ganymede_contents::path_under(path, dir) {
        Some(rest) if !rest.is_empty() => rest.trim_start_matches('/').to_string(),
        _ => format!("/{path}"),
    }
}

/// `path` from a connection whose directory is `dir`, as an API path
/// from the root: a leading `/` starts at the root, anything else at
/// `dir`.
fn resolve_from(dir: Option<&str>, path: &str) -> String {
    match dir {
        Some(d) if !path.starts_with('/') => {
            ganymede_contents::normalize_api_path(&format!("{d}/{path}"))
        }
        _ => ganymede_contents::normalize_api_path(path),
    }
}

/// Why [`Notebooks::own_edit`] made no edit.
enum Refused {
    /// Another server owns the notebook.
    ReadOnly,
    /// Cell id changed since the read mark named by the token; the cell,
    /// with its index, as it is now.
    Unseen(String, String, Option<Box<(usize, Cell)>>),
}

/// The kernel session of a failed `notebook_open`: none, one the call
/// started (its id), or one that was running when it asked (it joined).
enum Session {
    None,
    Started(String),
    Joined,
}

/// A notebook `notebook_open` created: the file's stamp right after, if it
/// could be read, and whether the call made folders for it.
struct Created {
    stamp: Option<String>,
    made_dirs: bool,
}

fn err(msg: impl Into<String>) -> McpError {
    McpError::invalid_params(msg.into(), None)
}

fn text(s: impl Into<String>) -> Result<CallToolResult, McpError> {
    Ok(CallToolResult::success(vec![ContentBlock::text(s)]))
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct OpenArgs {
    /// Notebook path, such as `analysis/run.ipynb`, relative to this
    /// connection's directory (`notebook_open` names it); a leading `/`
    /// starts at the server root.
    pub path: String,
    /// Kernelspec name for a new notebook or a new kernel (default: the
    /// notebook's own, else its folder's default from `.ganymede.toml`,
    /// else the server's default).
    pub kernel: Option<String>,
    /// For a new notebook: a title, written as a first Markdown cell.
    pub title: Option<String>,
}

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct KernelspecsArgs {
    /// The folder to report a default for, relative to this connection's
    /// directory (default: that directory).
    pub dir: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct ReadArgs {
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
    /// A read mark from an earlier read's `@@read` line: return only the
    /// cells others added, edited, deleted, moved or ran since that read.
    /// Without `path`, the mark's notebook. The mark becomes this
    /// connection's for that notebook, so its own edits move it.
    pub since: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct RunArgs {
    /// Code to run.
    pub source: String,
    /// Insert after this cell id (default: at the end).
    pub after: Option<String>,
    /// Record the run as a cell (default true). `false` is a scratch run:
    /// it runs in the kernel and leaves nothing in the notebook, but its
    /// variables stay defined in the kernel.
    pub record: Option<bool>,
    /// Seconds to wait for the result (default 600). A recorded cell
    /// keeps running after a timeout; a scratch run is interrupted.
    pub timeout: Option<u64>,
    /// Keep the outputs in the notebook (default true). `false` records
    /// the code but leaves its outputs out of the notebook, now and when
    /// it runs again: for output too large or too private to keep. You
    /// still get the outputs back.
    pub keep_outputs: Option<bool>,
    /// Save the cell with its code collapsed (default false), as
    /// JupyterLab's collapser does (`metadata.jupyter.source_hidden`):
    /// for helper code (types, utility functions) a reader can skip.
    /// A person can expand it.
    pub collapse: Option<bool>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CellKind {
    Markdown,
    Code,
    Raw,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum AddMode {
    /// Narration.
    Note,
    /// A step that ran outside the kernel (a shell command, a file the
    /// agent wrote), recorded so the notebook tells the whole story. Put
    /// its commands and output in fenced code blocks (`sh` for commands,
    /// `text` for output); a Markdown source with no fenced block is saved
    /// inside a `text` fence, so a `# comment` line can't render as a
    /// heading.
    Recorded,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct AddArgs {
    /// The cell's source: Markdown, or the command or step it records
    /// (commands and output in fenced code blocks).
    pub source: String,
    /// Default markdown.
    pub cell_type: Option<CellKind>,
    /// Default note.
    pub mode: Option<AddMode>,
    /// Insert after this cell id (default: at the end).
    pub after: Option<String>,
    /// Code cells only: save the cell with its code collapsed (default false), as
    /// JupyterLab's collapser does (`metadata.jupyter.source_hidden`):
    /// for helper code (types, utility functions) a reader can skip.
    /// A person can expand it.
    pub collapse: Option<bool>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
    /// A read mark (from an `@@read` line) to move past the new cell, as
    /// if its reader had added it: for a hook adding a cell on an agent's
    /// behalf, so the agent isn't told of it as someone else's.
    pub mark: Option<String>,
    /// The id of a request cell this cell answers: the cell goes after it
    /// (unless `after` says otherwise), and the request is marked done, so
    /// it is no longer reported as a request.
    pub answers: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct RequestsArgs {
    /// Notebook path; every notebook open in the server under this
    /// connection's folder when left out.
    pub path: Option<String>,
    /// Also list each notebook read, as an `@@notebook` line, and every
    /// other cell a person last changed, as an `@@edit` line with a hash of its kind and source (a spike, for
    /// `ganymede mcp watch --edits`).
    pub edits: Option<bool>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct EditArgs {
    /// The cell's id.
    pub id: String,
    /// The new source, in place of the whole cell's.
    pub source: String,
    /// Run the cell after editing it (code cells).
    pub run: Option<bool>,
    /// With `run`: seconds to wait for the result (default 600). The cell
    /// keeps running after a timeout.
    pub timeout: Option<u64>,
    /// With `run`: keep the outputs in the notebook (default: as the cell
    /// had it). `false` leaves them out, as `cell_run`'s `keep_outputs`.
    pub keep_outputs: Option<bool>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct ClearOutputsArgs {
    /// The code cell's id.
    pub id: String,
    /// `true` keeps the cell's outputs again from its next run.
    pub keep: Option<bool>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct IdArgs {
    /// The cell's id.
    pub id: String,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct MoveArgs {
    /// The id of the cell to move.
    pub id: String,
    /// Put the cell after this one; at the top when left out.
    pub after: Option<String>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum KernelAction {
    Interrupt,
    Restart,
    Shutdown,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct KernelArgs {
    /// What to do to the notebook's kernel.
    pub action: KernelAction,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct RunAllArgs {
    /// Restart the kernel first (default true).
    pub restart: Option<bool>,
    /// Seconds to wait for every cell to finish (default 600). Cells keep
    /// running after a timeout.
    pub timeout: Option<u64>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct SnapshotArgs {
    /// Cell ids, in the order to show them.
    pub ids: Vec<String>,
    /// Save images in this directory, relative to this connection's
    /// directory, such as `journal/snapshots`, for a report next to the
    /// notebook. By default they go to a directory outside the server
    /// root that only you can read.
    pub dir: Option<String>,
    /// Include each code cell's source (default true).
    pub code: Option<bool>,
    /// Rows to keep of a table (default 20).
    pub max_rows: Option<usize>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct PublishArgs {
    /// Where to save the page, relative to this connection's directory,
    /// ending in `.html`. Default: `published/<name>.html` beside the
    /// notebook.
    pub out: Option<String>,
    /// How code shows: `folded` under each result (default), `shown`,
    /// or `hidden`.
    pub code: Option<String>,
    /// A line under the title. Default: today's date.
    pub byline: Option<String>,
    /// Replace `out` even when it isn't an earlier published page.
    pub overwrite: Option<bool>,
    /// Put a copy of the notebook in the page, with a Download notebook
    /// button: redacted as the page is, without metadata or recorded
    /// parameters. Default: on, unless `code` is `hidden`.
    pub download: Option<bool>,
    /// Notebook path; the one last opened when left out.
    pub path: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct ListArgs {
    /// Directory relative to this connection's directory (default: that
    /// directory); a leading `/` starts at the server root.
    pub dir: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub struct SearchArgs {
    /// Words to find, all of them, in any case and order.
    pub query: String,
    /// Directory to search, with its subdirectories, relative to this
    /// connection's directory (default: that directory); a leading `/`
    /// starts at the server root.
    pub dir: Option<String>,
    /// Search text outputs too, not only sources (default false).
    pub outputs: Option<bool>,
    /// Only cells of this type: `code`, `markdown` or `raw`.
    pub cell_type: Option<String>,
    /// Most matching cells to return (default 20, at most 200).
    pub limit: Option<usize>,
}

/// Notebooks `notebooks_search` reads at most, so a large tree can't
/// stall the server.
const SEARCH_MAX_NOTEBOOKS: usize = 2000;
/// Directories it lists at most, for contents that aren't a local
/// directory, where links can't be told apart.
const SEARCH_MAX_DIRS: usize = 10_000;

#[tool_router]
impl Notebooks {
    pub fn new(state: AppState, opts: Arc<McpOptions>, marks: Arc<Mutex<marks::Marks>>) -> Self {
        Self::new_inner(state, opts, marks, None)
    }

    fn with_clients(
        state: AppState,
        opts: Arc<McpOptions>,
        marks: Arc<Mutex<marks::Marks>>,
        clients: Arc<Mutex<Clients>>,
    ) -> Self {
        Self::new_inner(state, opts, marks, Some(clients))
    }

    fn new_inner(
        state: AppState,
        opts: Arc<McpOptions>,
        marks: Arc<Mutex<marks::Marks>>,
        clients: Option<Arc<Mutex<Clients>>>,
    ) -> Self {
        Notebooks {
            state,
            opts,
            conn: Arc::default(),
            clients,
            marks,
            session: Arc::new(AtomicBool::new(false)),
            tool_router: Self::tool_router(),
            prompt_router: Self::prompt_router(),
        }
    }

    #[tool(
        description = "Open a notebook, creating it if it doesn't exist, and start or join its kernel. Later calls may leave out `path`. Paths are relative to the directory the reply names: the server's root, or your own folder when `ganymede mcp` forwards to a server rooted above it, where a leading / starts at the root. Returns a compact view of the notebook. When the server can name an address the person's Ganymede app can reach (you called it over the network, or `ganymede mcp --server` points at it), the reply has an `Open in the Ganymede app:` line with a `ganymede://open?server=...&notebook=...` link, which you can give the person to watch the notebook in an app connected to that server. On macOS, when you run on the same machine as the server and it knows the notebook's path on disk, the link is `ganymede://open?path=...` for the Mac app there. With neither, there is no line. A failed open leaves no notebook current."
    )]
    async fn notebook_open(
        &self,
        Parameters(a): Parameters<OpenArgs>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, McpError> {
        let path = self.resolve(&a.path);
        let caller = self.caller_url(&context);
        let opened = self.open_checked(&path, &a, &caller).await;
        if opened.is_err() {
            // A failed open leaves no notebook current, not the one
            // before it: the agent's next path-less call would land there.
            *self.conn.current.lock().expect("current") = None;
        }
        opened
    }

    /// [`Self::notebook_open`] without clearing the current notebook on
    /// failure. Sets the current notebook only when it succeeds.
    async fn open_checked(
        &self,
        path: &str,
        a: &OpenArgs,
        caller: &Reach,
    ) -> Result<CallToolResult, McpError> {
        if !path.ends_with(".ipynb") {
            return Err(err("path must end in .ipynb"));
        }
        let path = path.to_string();
        // Create only what isn't there; another error (permissions, I/O)
        // must not lead to writing over the file.
        let exists = match self.state.contents.get(&path, GetOptions::default()).await {
            Ok(_) => true,
            Err(ganymede_contents::Error::NotFound(_)) => false,
            Err(e) => {
                return Err(err(format!(
                    "cannot open {path}: {e}",
                    path = self.show(&path)
                )))
            }
        };
        let mut folder_default = None;
        // Set when this call created the notebook.
        let mut created: Option<Created> = None;
        if !exists {
            if self.opts.read_only {
                return Err(err(format!(
                    "{path} doesn't exist (read-only)",
                    path = self.show(&path)
                )));
            }
            let kernel = match &a.kernel {
                Some(k) => Some(k.clone()),
                None => {
                    folder_default = self.installed_folder_kernel(folder::dir_of(&path))?;
                    folder_default.as_ref().map(|f| f.kernel.clone())
                }
            };
            // A kernel will start: with none to start, fail before
            // writing anything.
            if !self.opts.no_execute && kernel.is_none() {
                let specs = self
                    .state
                    .kernels
                    .kernelspecs()
                    .map_err(|e| err(e.message))?;
                let why = if specs.default.is_empty() {
                    "none named, no folder default, and no kernelspecs installed here".to_string()
                } else if !specs.kernelspecs.contains_key(&specs.default) {
                    format!(
                        "none named, no folder default, and the server's default kernel {} isn't installed here",
                        specs.default
                    )
                } else {
                    String::new()
                };
                if !why.is_empty() {
                    return Err(err(format!(
                        "no kernel to start for {path}: {why} (see kernelspecs_list); nothing was created",
                        path = self.show(&path)
                    )));
                }
            }
            if let Some(k) = &a.kernel {
                let specs = self
                    .state
                    .kernels
                    .kernelspecs()
                    .map_err(|e| err(e.message))?;
                if !specs.kernelspecs.contains_key(k) {
                    return Err(err(format!("no kernel named {k}; nothing was created")));
                }
            }
            let made_dirs = self
                .create(&path, kernel.as_deref(), a.title.as_deref())
                .await?;
            // The file as this call made it, so a failure deletes only
            // that. Read after `create` returns, so a save landing between
            // its write and this read is taken for the call's own.
            created = Some(Created {
                stamp: self.state.collab.file_stamp(&path),
                made_dirs,
            });
        }
        // What this connection held before, so a failure leaves it so.
        let had_hold = self.holds_room(&path).await;
        let mut session = Session::None;
        let kernel = if self.opts.read_only || self.opts.no_execute {
            None
        } else {
            match self.kernel_session(&path, a.kernel.as_deref()).await {
                Ok((id, name, s)) => {
                    session = match s {
                        Some(sid) => Session::Started(sid),
                        None => Session::Joined,
                    };
                    Some((id, name))
                }
                Err(e) => {
                    return Err(self
                        .failed_open(&path, created, Session::None, had_hold, e)
                        .await);
                }
            }
        };
        let (nb, token) = match self.read_marked(&path).await {
            Ok(r) => r,
            Err(e) => {
                return Err(self.failed_open(&path, created, session, had_hold, e).await);
            }
        };
        *self.conn.current.lock().expect("current") = Some(path.clone());
        let dir = self.conn.dir.lock().expect("dir").clone();
        let root = if self.state.collab.is_multi_root() {
            match dir.as_deref() {
                Some(d) => match self.state.collab.disk_path(d) {
                    Some(on_disk) => format!(
                        " (paths start in {} [/{d}]; a leading / reaches all mounts)",
                        on_disk.display()
                    ),
                    None => format!(" (paths start in /{d}; a leading / reaches all mounts)"),
                },
                None => " (multi-root server; paths start with <mount>/)".to_string(),
            }
        } else {
            match (self.state.collab.root(), dir) {
                (Some(r), Some(d)) => format!(
                    " (paths start in {}; a leading / is the server root, {})",
                    r.join(&d).display(),
                    r.display()
                ),
                (Some(r), None) => format!(" (server root {})", r.display()),
                (None, _) => String::new(),
            }
        };
        let from = |f: &folder::FolderKernel| {
            format!(" (the folder default, from {})", self.show(&f.file))
        };
        let mut out = format!(
            "{} {}{root}{}\n",
            if exists { "Opened" } else { "Created" },
            self.show(&path),
            match (&kernel, &folder_default) {
                (Some((_, name)), Some(f)) => format!(" on kernel {name}{}", from(f)),
                (Some((_, name)), None) => format!(" on kernel {name}"),
                // No kernel started (--no-execute): the one it names.
                (None, Some(f)) => format!(" for kernel {}{}", f.kernel, from(f)),
                (None, None) => String::new(),
            }
        );
        // A caller that reached this server over the network gets a link
        // naming the server; the Mac app on the server's own machine
        // opens a path (#1110, #1111).
        let link = match caller {
            Reach::Server(server) => Some(server_link(server, &path)),
            Reach::Local if cfg!(target_os = "macos") => self
                .state
                .collab
                .disk_path(&path)
                .as_deref()
                .and_then(app_link),
            _ => None,
        };
        if let Some(link) = link {
            out.push_str(&format!("Open in the Ganymede app: {link}\n"));
        }
        if let Some(note) = &self.opts.not_joined {
            out.push_str(note);
            out.push('\n');
        }
        out.push('\n');
        out.push_str(&self.render(&nb, true));
        out.push_str(&format!("@@read {token}\n"));
        text(out)
    }

    #[tool(
        description = "Read a notebook as text: cells with their ids, sources and outputs, then an `@@read <mark>` line. With `since: <mark>`, return only the cells others (a person, another agent) added, edited, deleted, moved or ran since the read that gave the mark; your own edits and runs through these tools are left out."
    )]
    async fn notebook_read(
        &self,
        Parameters(a): Parameters<ReadArgs>,
    ) -> Result<CallToolResult, McpError> {
        // With a mark and no path, the mark's own notebook.
        let mark_path = match (&a.path, &a.since) {
            (None, Some(since)) => self
                .marks
                .lock()
                .expect("marks")
                .get(since)
                .map(|m| m.path.clone()),
            _ => None,
        };
        let path = match mark_path {
            Some(p) => p,
            None => self.path(a.path)?,
        };
        let Some(since) = a.since else {
            let (nb, token) = self.read_marked(&path).await?;
            return text(format!("{}@@read {token}\n", self.render(&nb, true)));
        };
        match self.read_since(&path, &since).await? {
            Some((nb, changes)) => {
                // The mark is this connection's now, so its own edits
                // move it (as after `ganymede mcp` starts a new session).
                self.conn
                    .tokens
                    .lock()
                    .expect("tokens")
                    .insert(path.clone(), since.clone());
                text(self.render_changes(&nb, &changes, &since))
            }
            None => {
                let (nb, token) = self.read_marked(&path).await?;
                text(format!(
                    "Read mark {since} is unknown here for {path} (the server restarted, \
                     it was dropped, or it is for another path); the whole notebook follows.\n\n{}@@read {token}\n",
                    self.render(&nb, true)
                ))
            }
        }
    }

    #[tool(
        description = "Run code in the notebook's kernel and return its outputs. By default the code is recorded as a new code cell (at the end, or after `after`); `record: false` runs it as scratch work that leaves nothing in the notebook and doesn't advance the execution count; it shares the kernel's state, so variables it assigns stay defined."
    )]
    async fn cell_run(
        &self,
        Parameters(a): Parameters<RunArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_execute()?;
        let path = self.path(a.path)?;
        let timeout = Duration::from_secs(a.timeout.unwrap_or(DEFAULT_TIMEOUT_SECS));
        let (kernel_id, _) = self.kernel_for(&path, None).await?;
        if !a.record.unwrap_or(true) {
            return self.scratch(&kernel_id, a.source, timeout).await;
        }
        self.can_edit()?;
        let id = new_id();
        let drop = a.keep_outputs == Some(false);
        let mut metadata = self.provenance("executed");
        if drop {
            // Marked before it runs, so a failed run leaves it marked.
            metadata["ganymede"]["outputs"] = json!("dropped");
        }
        if a.collapse == Some(true) {
            collapse(&mut metadata);
        }
        let cell = room_ops::new_cell("code", &id, &a.source, metadata).expect("a known cell type");
        self.insert(&path, cell, a.after, None).await?;
        self.run_dropping(&path, &kernel_id, id, timeout, drop)
            .await
    }

    #[tool(
        description = "Add a cell without running it: Markdown narration (the default), or with `mode: recorded` a step that ran outside the kernel, its commands and output in fenced code blocks (`sh` for commands, `text` for output). A recorded Markdown source with no fenced block is saved inside a `text` fence. With `answers` set to a request cell's id, it goes below that request and marks it done. Returns the new cell's id."
    )]
    async fn cell_add(
        &self,
        Parameters(a): Parameters<AddArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_edit()?;
        let path = self.path(a.path)?;
        let id = new_id();
        let mode = match a.mode {
            Some(AddMode::Recorded) => "recorded",
            _ => "note",
        };
        let mut metadata = self.provenance(mode);
        let cell_type = match a.cell_type.unwrap_or(CellKind::Markdown) {
            CellKind::Code => "code",
            CellKind::Markdown => "markdown",
            CellKind::Raw => "raw",
        };
        if a.collapse == Some(true) {
            if cell_type != "code" {
                return Err(err(format!(
                    "collapse is for code cells; this one is {cell_type} (pass cell_type: \"code\")"
                )));
            }
            collapse(&mut metadata);
        }
        let source = if mode == "recorded" && cell_type == "markdown" {
            fence_recorded(&a.source)
        } else {
            Cow::Borrowed(a.source.as_str())
        };
        let cell =
            room_ops::new_cell(cell_type, &id, &source, metadata).expect("a known cell type");
        if let Some(request) = a.answers {
            self.insert_answer(&path, cell, a.after, a.mark, request)
                .await?;
            return text(format!("Added cell {id}; the request is marked done."));
        }
        self.insert(&path, cell, a.after, a.mark).await?;
        text(format!("Added cell {id}"))
    }

    #[tool(
        description = "List the requests to you that are still open: Markdown cells starting `@agent` (or `@` and your client's name) that a person wrote in a notebook open in this server, through JupyterLab or the apps, and that no cell answers yet. Answer one with cell_add, `answers` set to its id."
    )]
    async fn notebook_requests(
        &self,
        Parameters(a): Parameters<RequestsArgs>,
    ) -> Result<CallToolResult, McpError> {
        let edits = a.edits.unwrap_or(false);
        let rooms = match a.path {
            Some(p) => {
                let path = self.resolve(&p);
                let id = notebook_room_id(&self.state.collab, &self.state.contents, &path)
                    .await
                    .map_err(|e| err(format!("cannot open {p}: {e}")))?;
                // A notebook no room has open has no requests (who wrote
                // a cell is known only to a room), and a poller shouldn't
                // load it each time.
                if self.state.collab.notebook_rooms().contains(&id) {
                    vec![(id, path)]
                } else {
                    Vec::new()
                }
            }
            None => {
                // Only notebooks in this connection's folder.
                let dir = self
                    .conn
                    .dir
                    .lock()
                    .expect("dir")
                    .clone()
                    .unwrap_or_default();
                let mut rooms = Vec::new();
                for id in self.state.collab.notebook_rooms() {
                    let file = id.trim_start_matches("json:notebook:").to_string();
                    if let Some(path) = self.state.collab.path_of(&file).await {
                        if dir.is_empty() || ganymede_contents::path_under(&path, &dir).is_some() {
                            rooms.push((id, path));
                        }
                    }
                }
                rooms.sort_by(|x, y| x.1.cmp(&y.1));
                rooms
            }
        };
        let mut out = String::new();
        // `@@notebook` and `@@edit` lines (the `edits` spike), after the
        // requests.
        let mut changed = String::new();
        for (room_id, path) in rooms {
            let client = self.client_name();
            let found = with_notebook(
                &self.state.collab,
                &self.state.contents,
                &room_id,
                move |room| {
                    let found: Option<Vec<(String, String, PersonCell)>> =
                        match room.notebook_with_ids() {
                            Some(Ok(nb)) => Some(
                                nb.cells
                                    .iter()
                                    .filter_map(|c| {
                                        let id = c.id()?;
                                        let by = room.author(id).filter(|a| a.person)?;
                                        let found = if marks::is_request(c, &client) {
                                            PersonCell::Request(
                                                c.source()
                                                    .map(|s| s.as_str().to_string())
                                                    .unwrap_or_default(),
                                            )
                                        } else if edits {
                                            PersonCell::Edit(marks::fingerprint(c))
                                        } else {
                                            return None;
                                        };
                                        Some((id.to_string(), by.name.clone(), found))
                                    })
                                    .collect(),
                            ),
                            _ => None,
                        };
                    (found, Effects::default())
                },
            )
            .await
            .flatten();
            let Some(found) = found else { continue };
            let shown = self.show(&path);
            if edits {
                // Every notebook read, even with no person's cells: a
                // poller takes one it hasn't seen before as it is.
                changed.push_str(&format!("@@notebook {}\n", json!({"path": shown})));
            }
            for (id, by, found) in found {
                let source = match found {
                    PersonCell::Request(source) => source,
                    // A person's edit: a hash of the cell tells a poller
                    // it changed, without the text.
                    PersonCell::Edit(hash) => {
                        changed.push_str(&format!(
                            "@@edit {}\n",
                            json!({"path": shown, "id": id, "by": by,
                                   "hash": format!("{hash:016x}")})
                        ));
                        continue;
                    }
                };
                // A line of the cell's own that starts `@@` is indented by
                // a space, so it can't pass for another request's header.
                let body: Vec<String> = source
                    .trim_end()
                    .lines()
                    .map(|l| {
                        if l.starts_with("@@") {
                            format!(" {l}")
                        } else {
                            l.to_string()
                        }
                    })
                    .collect();
                out.push_str(&format!(
                    "@@request {}\n{}\n\n",
                    json!({"path": shown, "id": id, "by": by}),
                    body.join("\n")
                ));
            }
        }
        if out.is_empty() {
            out.push_str("No open requests.\n");
        }
        out.push_str(&changed);
        text(out)
    }

    #[tool(
        description = "Replace a cell's source; with `run: true`, run it after. A recorded step (Markdown, `mode: recorded`) is fenced as `cell_add` fences it. The replaced source is kept in the cell's metadata.ganymede.agent.history; to remove a secret, delete the cell instead. Refused when someone else changed the cell since your last read; read their change in with notebook_read(since), then redo it."
    )]
    async fn cell_edit(
        &self,
        Parameters(a): Parameters<EditArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_edit()?;
        let run = a.run.unwrap_or(false);
        if run {
            self.can_execute()?;
        }
        let path = self.path(a.path)?;
        let by = self.client_name();
        let id = a.id.clone();
        let source = a.source;
        let found = self
            .own_edit(
                &path,
                vec![a.id.clone()],
                marks::Aspect::Source,
                None,
                move |room| {
                    room.edit(|txn, roots| {
                        // A recorded step stays fenced when it's revised (#930).
                        let source = match schema::find_cell(txn, roots, &id) {
                            Some(cell) if recorded_markdown(txn, &cell) => fence_recorded(&source),
                            _ => Cow::Borrowed(source.as_str()),
                        };
                        room_ops::set_source(txn, roots, &id, &source, &by)
                    })
                },
            )
            .await?;
        if !found {
            return Err(err(format!("no cell {}", a.id)));
        }
        if !run {
            return text(format!("Edited cell {}", a.id));
        }
        let (kernel_id, _) = self.kernel_for(&path, None).await?;
        let timeout = Duration::from_secs(a.timeout.unwrap_or(DEFAULT_TIMEOUT_SECS));
        let drop = match a.keep_outputs {
            // Marked (or not) before it runs, so a failed run keeps the choice.
            Some(keep) => {
                self.drop_outputs(&path, vec![a.id.clone()], !keep).await?;
                !keep
            }
            // A cell marked earlier leaves out the outputs of this run too.
            None => !self
                .dropped_outputs(&self.notebook(&path).await?, Some(&a.id))
                .is_empty(),
        };
        self.run_dropping(&path, &kernel_id, a.id, timeout, drop)
            .await
    }

    #[tool(
        description = "Leave a code cell's outputs out of the notebook: clears them now and whenever the cell runs again through these tools. For output too large or too private to keep; outputs are the record of the run, so keep them otherwise. `keep: true` undoes it for the next run."
    )]
    async fn cell_clear_outputs(
        &self,
        Parameters(a): Parameters<ClearOutputsArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_edit()?;
        let path = self.path(a.path)?;
        let drop = !a.keep.unwrap_or(false);
        if !self.drop_outputs(&path, vec![a.id.clone()], drop).await? {
            return Err(err(format!("no code cell {}", a.id)));
        }
        text(if drop {
            format!(
                "Cleared the outputs of cell {}; they stay out of the notebook when it runs again.",
                a.id
            )
        } else {
            format!("Cell {} keeps its outputs the next time it runs.", a.id)
        })
    }

    #[tool(
        description = "Delete a cell. Refused when someone else changed the cell since your last read; read their change in with notebook_read(since), then redo it."
    )]
    async fn cell_delete(
        &self,
        Parameters(a): Parameters<IdArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_edit()?;
        let path = self.path(a.path)?;
        let id = a.id.clone();
        let found = self
            .own_edit(
                &path,
                vec![a.id.clone()],
                marks::Aspect::All,
                None,
                move |room| room.edit(|txn, roots| room_ops::delete(txn, roots, &id)),
            )
            .await?;
        if !found {
            return Err(err(format!("no cell {}", a.id)));
        }
        text(format!("Deleted cell {}", a.id))
    }

    #[tool(
        description = "Move a cell after another one, or to the top. Refused when someone else changed the cell since your last read; read their change in with notebook_read(since), then redo it."
    )]
    async fn cell_move(
        &self,
        Parameters(a): Parameters<MoveArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_edit()?;
        let path = self.path(a.path)?;
        let (id, after) = (a.id.clone(), a.after.clone());
        let moved = self
            .own_edit(
                &path,
                vec![a.id.clone()],
                marks::Aspect::Place,
                None,
                move |room| {
                    room.edit(|txn, roots| {
                        let Some(from) = schema::cell_index(txn, roots, &id) else {
                            return Err(format!("no cell {id}"));
                        };
                        // Where it goes, as an index before the cell is taken
                        // out; checked first, so a bad `after` changes nothing.
                        let to = match &after {
                            None => 0,
                            Some(a) if *a == id => return Ok(false),
                            Some(a) => match schema::cell_index(txn, roots, a) {
                                Some(i) if i < from => i + 1,
                                Some(i) => i,
                                None => return Err(format!("no cell {a}")),
                            },
                        };
                        if to == from {
                            return Ok(false);
                        }
                        let Some(Out::YMap(cell)) = roots.cells.get(txn, from) else {
                            return Err(format!("no cell {id}"));
                        };
                        let value = schema::out_to_json(txn, &Out::YMap(cell));
                        roots.cells.remove(txn, from);
                        schema::insert_cell(txn, &roots.cells, to, value);
                        Ok(true)
                    })
                },
            )
            .await?;
        if moved.map_err(err)? {
            text(format!("Moved cell {}", a.id))
        } else {
            text(format!("Cell {} is already there", a.id))
        }
    }

    #[tool(description = "Interrupt, restart or shut down the notebook's kernel.")]
    async fn kernel_control(
        &self,
        Parameters(a): Parameters<KernelArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_execute()?;
        let path = self.path(a.path)?;
        // Only restart starts a kernel; there is nothing to interrupt or
        // shut down without one.
        let (kernel_id, name) = match a.action {
            KernelAction::Restart => self.kernel_for(&path, None).await?,
            _ => self.running_kernel(&path).ok_or_else(|| {
                err(format!(
                    "no kernel is running for {path}",
                    path = self.show(&path)
                ))
            })?,
        };
        let kernels = &self.state.kernels;
        let r = match a.action {
            KernelAction::Interrupt => kernels.interrupt(&kernel_id).await.map(|_| "Interrupted"),
            KernelAction::Restart => kernels.restart(&kernel_id).await.map(|_| "Restarted"),
            KernelAction::Shutdown => {
                // Deleting the session shuts its kernel down.
                for s in self.state.sessions.list() {
                    if s.kernel.id == kernel_id {
                        let _ = self.state.sessions.delete(&s.id).await;
                    }
                }
                match kernels.shutdown(&kernel_id).await {
                    Err(e) if e.status == 404 => Ok("Shut down"),
                    r => r.map(|_| "Shut down"),
                }
            }
        };
        let done = r.map_err(|e| err(e.message))?;
        text(format!("{done} kernel {name} ({kernel_id})"))
    }

    #[tool(
        description = "Run every code cell in order, after restarting the kernel unless `restart: false`, and return the notebook. A run that restarted, finished and ran every cell with no error stamps the notebook `metadata.ganymede.clean_run` (when, by whom, on which kernel, and a fingerprint of the cells' types and sources); any other run removes the stamp, and so does a later edit of a cell or a run that changes a cell's execution_count (a run in JupyterLab or the apps does, as they blank the count when a cell starts; only re-running the cells from the top after a restart through the server's execute endpoint or these tools gives the same counts and leaves it)."
    )]
    async fn notebook_run_all(
        &self,
        Parameters(a): Parameters<RunAllArgs>,
    ) -> Result<CallToolResult, McpError> {
        self.can_execute()?;
        let path = self.path(a.path)?;
        let (kernel_id, kernel_name) = self.kernel_for(&path, None).await?;
        // Under way from before the kernel restart, not only once queued.
        let _work = self
            .state
            .restart
            .work
            .begin(Some(&kernel_id))
            .ok_or_else(|| err(crate::execute::RESTARTING))?;
        let restart = a.restart.unwrap_or(true);
        if restart {
            self.state
                .kernels
                .restart(&kernel_id)
                .await
                .map_err(|e| err(e.message))?;
        }
        let nb = self.notebook(&path).await?;
        let layout = run_layout(&nb, false);
        let ids: Vec<String> = nb
            .cells
            .iter()
            .filter(|c| matches!(c, Cell::Code(code) if !code.source.as_str().trim().is_empty()))
            .filter_map(|c| c.id().map(str::to_string))
            .collect();
        let timeout = Duration::from_secs(a.timeout.unwrap_or(DEFAULT_TIMEOUT_SECS));
        let end = crate::execute::run_and_wait(
            &self.state,
            &path,
            &kernel_id,
            ids,
            self.client_name(),
            timeout,
            Some(self.on_own_cell_done(&path)),
        )
        .await
        .map_err(|e| self.refusal(e))?;
        let finished = end.finished;
        // The reply shows what ran, outputs and all; the notebook keeps
        // them all but those of the cells marked to leave them out.
        let nb = self.notebook(&path).await?;
        let dropped = self.dropped_outputs(&nb, None);
        let mut out = String::new();
        if !finished {
            out.push_str("Timed out; cells are still running.\n\n");
        }
        // A clean run: after a restart, finished, with the cells as they
        // were before it and every one with code run, none in error. Judged
        // on the notebook as the run left it, before outputs are dropped.
        // The stamp goes in after the drop, and only if nothing but outputs
        // changed since.
        let clean = (restart && end.all_ok && run_layout(&nb, false) == layout && ran_clean(&nb))
            .then(|| run_layout(&nb, true));
        if !dropped.is_empty() {
            out.push_str(&format!(
                "Outputs of {} left out of the notebook, as marked.",
                dropped.join(", ")
            ));
            if !finished {
                out.push_str(&format!(" {OUTPUTS_LATER}"));
            }
            out.push_str("\n\n");
            self.drop_outputs(&path, dropped, true).await?;
        }
        self.record_clean_run(&path, clean.map(|c| (c, kernel_name)))
            .await?;
        out.push_str(&self.render(&nb, true));
        text(out)
    }

    #[tool(
        description = "Snapshot cells as Markdown to show the user: the code in a fenced block, each chart or image saved as a PNG (or its own format) file and linked by path, tables (table outputs and HTML tables) as Markdown tables, other output as text. The images also come back to you as images, whatever the server's image setting, so use this to look at a chart before describing it. Runs nothing."
    )]
    async fn cell_snapshot(
        &self,
        Parameters(a): Parameters<SnapshotArgs>,
    ) -> Result<CallToolResult, McpError> {
        if a.ids.is_empty() {
            return Err(err("ids is empty: name the cells to snapshot"));
        }
        let dir = match a.dir.as_deref() {
            Some(d) => {
                if self.opts.read_only {
                    return Err(err(
                        "can't save into the server root (read-only); leave out dir",
                    ));
                }
                Some(self.resolve(d))
            }
            None => None,
        };
        let path = self.path(a.path)?;
        let nb = self.notebook(&path).await?;
        let lang = snapshot::language(&nb.metadata);
        let stem = path
            .rsplit('/')
            .next()
            .unwrap_or(&path)
            .trim_end_matches(".ipynb")
            .to_string();
        let mut parts = Vec::new();
        for id in &a.ids {
            let Some((index, cell)) = nb
                .cells
                .iter()
                .enumerate()
                .find(|(_, c)| c.id() == Some(id.as_str()))
            else {
                return Err(err(format!(
                    "no cell {id} in {path}",
                    path = self.show(&path)
                )));
            };
            let (cell, lang) = (cell.clone(), lang.clone());
            let (code, max_rows) = (a.code.unwrap_or(true), a.max_rows.unwrap_or(20));
            // Drawing an SVG is slow work; see `images_off_runtime`.
            let cell_parts = tokio::task::spawn_blocking(move || {
                snapshot::cell(index, &cell, &lang, code, max_rows)
            })
            .await
            .map_err(|e| err(e.to_string()))?;
            parts.push((id.clone(), cell_parts));
        }
        let any_image = parts
            .iter()
            .any(|(_, ps)| ps.iter().any(|p| matches!(p, snapshot::Part::Image(_))));
        if let (Some(dir), true) = (&dir, any_image) {
            self.mkdirs(dir).await?;
        }
        let mut out = String::new();
        let mut blocks = Vec::new();
        for (id, cell_parts) in parts {
            let id = snapshot::safe_name(&id);
            let cell_start = out.len();
            let mut n = 0;
            for part in cell_parts {
                match part {
                    snapshot::Part::Markdown(md) => out.push_str(&md),
                    snapshot::Part::Image(image) => {
                        n += 1;
                        let name = snapshot::file_name(&stem, &id, n, &image);
                        let shown = match &dir {
                            Some(dir) => {
                                let file = if dir.is_empty() {
                                    name
                                } else {
                                    format!("{dir}/{name}")
                                };
                                self.state
                                    .contents
                                    .save(&file, SaveRequest::base64(image.data.clone()))
                                    .await
                                    .map_err(|e| err(format!("cannot save {file}: {e}")))?;
                                match self.state.collab.disk_path(&file) {
                                    Some(p) => p.to_string_lossy().into_owned(),
                                    None => file,
                                }
                            }
                            None => save_snapshot(&self.opts, &name, &image.data)
                                .map_err(|e| err(format!("cannot save {name}: {e}")))?
                                .to_string_lossy()
                                .into_owned(),
                        };
                        match &image.attachment {
                            // The cell's Markdown links it: point those
                            // links at the file. Percent-encoded, not in
                            // angle brackets, since the link may sit in an
                            // `<img src="…">` or already be bracketed.
                            Some(att) => {
                                let cell = ganymede_nbformat::replace_attachment_refs(
                                    &out[cell_start..],
                                    att,
                                    &ganymede_nbformat::url_path(&shown),
                                );
                                out.truncate(cell_start);
                                out.push_str(&cell);
                            }
                            None => out.push_str(&format!(
                                "![Cell `{id}`, image {n}]({})\n",
                                snapshot::link_destination(&shown)
                            )),
                        }
                        blocks.push(ContentBlock::image(image.data, image.mime));
                    }
                }
            }
            out.push('\n');
        }
        blocks.insert(0, ContentBlock::text(out));
        Ok(CallToolResult::success(blocks))
    }

    #[tool(
        description = "Publish the notebook as one self-contained HTML page to read and share: title, contents, Markdown as prose, charts and tables inline, code folded under each result, light and dark. The page holds only the notebook's cells and outputs (no metadata), makes no network requests and runs no notebook script; the server root, home directory, the server token and `mcp_token` (each 8 characters or more) are replaced wherever they appear as a whole name. Unless `code` is `hidden` or `download` is false, the page also carries a copy of the notebook with a Download notebook button, with the same replacements and without metadata or recorded parameters. Saves it under the server root, at `out` relative to this connection's directory (default `published/<name>.html` beside the notebook), replacing an earlier published page but no other file unless `overwrite: true`, and returns its path. Runs nothing; run the notebook first so the outputs are current."
    )]
    async fn notebook_publish(
        &self,
        Parameters(a): Parameters<PublishArgs>,
    ) -> Result<CallToolResult, McpError> {
        if self.opts.read_only {
            return Err(err("can't save into the server root (read-only)"));
        }
        let code: ganymede_nbformat::CodeMode =
            a.code.as_deref().unwrap_or("folded").parse().map_err(err)?;
        let path = self.path(a.path)?;
        let (dir, file) = match path.rsplit_once('/') {
            Some((d, f)) => (d.to_owned(), f.to_owned()),
            None => (String::new(), path.clone()),
        };
        let stem = file.strip_suffix(".ipynb").unwrap_or(&file).to_owned();
        let out = match a.out.as_deref() {
            Some(o) => self.resolve(o),
            None if dir.is_empty() => format!("published/{stem}.html"),
            None => format!("{dir}/published/{stem}.html"),
        };
        let out_name = out.rsplit('/').next().unwrap_or(&out);
        if !out_name.to_ascii_lowercase().ends_with(".html") || out_name.len() <= ".html".len() {
            return Err(err(format!(
                "out must be a file ending in .html, not {:?}",
                self.show(&out)
            )));
        }
        // Replace only an earlier published page unless told to.
        if !a.overwrite.unwrap_or(false) {
            if let Ok(existing) = self
                .state
                .contents
                .get(
                    &out,
                    GetOptions {
                        content: true,
                        ..GetOptions::default()
                    },
                )
                .await
            {
                let published = existing
                    .content
                    .as_ref()
                    .and_then(Value::as_str)
                    .is_some_and(|t| t.contains(ganymede_nbformat::HTML_GENERATOR_MARK));
                if !published {
                    return Err(err(format!(
                        "{} exists and isn't a page published from a notebook; pick another `out`, or pass `overwrite: true` to replace it",
                        self.show(&out)
                    )));
                }
            }
        }
        let nb = self.notebook(&path).await?;
        let opts = ganymede_nbformat::HtmlOptions {
            code,
            byline: Some(
                a.byline
                    .unwrap_or_else(|| local_date(&jiff::ZonedDateTime::now())),
            ),
            redact: crate::routes::server_redactions(&self.state),
            download: a
                .download
                .unwrap_or(code != ganymede_nbformat::CodeMode::Hidden),
        };
        // Encoding a notebook's images can take a while.
        let export =
            tokio::task::spawn_blocking(move || ganymede_nbformat::to_html(&nb, &stem, &opts))
                .await
                .map_err(|e| err(e.to_string()))?;
        if let Some((parent, _)) = out.rsplit_once('/') {
            self.mkdirs(parent).await?;
        }
        let size = export.body.len();
        self.state
            .contents
            .save(&out, SaveRequest::text(export.body))
            .await
            .map_err(|e| err(format!("cannot save {out}: {e}", out = self.show(&out))))?;
        let mut msg = format!(
            "Published {} as {} ({} KB).",
            self.show(&path),
            self.show(&out),
            size.div_ceil(1024)
        );
        if let Some(on_disk) = self.state.collab.disk_path(&out) {
            msg.push_str(&format!(" On disk: {}", on_disk.display()));
        }
        if !export.skipped.is_empty() {
            msg.push_str(&format!(
                "\nLeft out (bad base64): {}.",
                export.skipped.join("; ")
            ));
        }
        text(msg)
    }

    #[tool(
        description = "Search notebooks under a directory (default: this connection's directory, with subdirectories) for cells containing every word of `query`, ignoring case. Searches sources, and text outputs with `outputs: true`. Returns each matching cell's notebook, title, index, id, type and an excerpt; read a hit in full with `notebook_read`. Use it before starting a journal, to find what earlier notebooks found."
    )]
    async fn notebooks_search(
        &self,
        Parameters(a): Parameters<SearchArgs>,
    ) -> Result<CallToolResult, McpError> {
        let words = search::words(&a.query);
        if words.is_empty() {
            return Err(err("query is empty"));
        }
        if let Some(t) = a.cell_type.as_deref() {
            if !matches!(t, "code" | "markdown" | "raw") {
                return Err(err("cell_type must be code, markdown or raw"));
            }
        }
        let scope = search::Scope {
            outputs: a.outputs.unwrap_or(false),
            cell_type: a.cell_type.as_deref(),
        };
        let limit = a.limit.unwrap_or(20).clamp(1, 200);
        let dir = self.resolve(a.dir.as_deref().unwrap_or(""));
        let found = search_notebooks(&self.state, &dir, &words, scope, limit, &|_, _| true)
            .await
            .map_err(err)?;
        let mut out = String::new();
        for (path, title, hits) in &found.notebooks {
            let head = json!({"path": self.show(path), "title": title});
            out.push_str(&format!("@@notebook {head}\n"));
            for h in hits {
                let head =
                    json!({"index": h.index, "id": h.id, "cell_type": h.cell_type, "in": h.r#in});
                out.push_str(&format!("@@cell {head}\n{}\n", h.excerpt));
            }
            out.push('\n');
        }
        let shown: usize = found.notebooks.iter().map(|(_, _, h)| h.len()).sum();
        let mut summary = format!(
            "{} matching cells in {} of {} notebooks under {}",
            found.total,
            found.matched,
            found.searched,
            if self.conn.dir.lock().expect("dir").is_some() {
                self.show(&dir)
            } else if dir.is_empty() {
                "the root".to_string()
            } else {
                dir.clone()
            }
        );
        if shown < found.total {
            summary.push_str(&format!(
                "; showing {shown} (raise `limit` or narrow `dir`)"
            ));
        }
        if found.truncated {
            summary.push_str(&format!(
                "; stopped after {SEARCH_MAX_NOTEBOOKS} notebooks or {SEARCH_MAX_DIRS} directories (narrow `dir`)"
            ));
        }
        text(format!("{summary}.\n\n{out}"))
    }

    #[tool(
        description = "List the kernels that can run notebooks here, the server's default, and the default for a folder when a `.ganymede.toml` there or above sets one (`kernel = \"<name>\"`). New notebooks in that folder start it unless `notebook_open` names a kernel."
    )]
    async fn kernelspecs_list(
        &self,
        Parameters(a): Parameters<KernelspecsArgs>,
    ) -> Result<CallToolResult, McpError> {
        let specs = self
            .state
            .kernels
            .kernelspecs()
            .map_err(|e| err(e.message))?;
        let mut out = format!("default: {}\n", specs.default);
        let dir = self.resolve(a.dir.as_deref().unwrap_or(""));
        match self.folder_kernel(&dir) {
            Ok(Some(f)) => out.push_str(&format!(
                "folder default for {}: {} (from {}){}\n",
                match self.show(&dir) {
                    d if d.is_empty() => ".".to_owned(),
                    d => d,
                },
                f.kernel,
                self.show(&f.file),
                if specs.kernelspecs.contains_key(&f.kernel) {
                    ""
                } else {
                    ", which isn't installed here"
                }
            )),
            Ok(None) => {}
            Err(e) => out.push_str(&format!("folder default: none ({})\n", e.message)),
        }
        for (name, k) in &specs.kernelspecs {
            out.push_str(&format!(
                "{name}: {} ({})\n",
                k.spec.display_name, k.spec.language
            ));
        }
        text(out)
    }

    #[tool(description = "List notebooks and directories in a directory.")]
    async fn notebooks_list(
        &self,
        Parameters(a): Parameters<ListArgs>,
    ) -> Result<CallToolResult, McpError> {
        let dir = self.resolve(a.dir.as_deref().unwrap_or(""));
        let model = self
            .state
            .contents
            .get(
                &dir,
                GetOptions {
                    content: true,
                    type_hint: Some(ContentType::Directory),
                    ..Default::default()
                },
            )
            .await
            .map_err(|e| err(e.to_string()))?;
        let mut out = String::new();
        if let Some(Value::Array(items)) = model.content {
            for item in items {
                let kind = item["type"].as_str().unwrap_or_default();
                let path = self.show(item["path"].as_str().unwrap_or_default());
                match kind {
                    "directory" => out.push_str(&format!("{path}/\n")),
                    "notebook" => out.push_str(&format!("{path}\n")),
                    _ => {}
                }
            }
        }
        if out.is_empty() {
            out.push_str("(no notebooks)\n");
        }
        text(out)
    }
}

#[prompt_router]
impl Notebooks {
    /// How to journal an analysis into a notebook.
    #[prompt(name = "journal")]
    async fn journal(&self) -> Vec<PromptMessage> {
        vec![PromptMessage::new_text(Role::User, JOURNAL_PROMPT)]
    }
}

const JOURNAL_PROMPT: &str = "\
Keep a notebook as the record of this analysis while you work, not as a write-up at the end.

- Before a new notebook, `notebooks_search` for the topic's key words to find what earlier notebooks found, and build on it.
- Start with `notebook_open` (a new notebook gets a title cell); later tools may leave out `path`.
- For a new notebook, call `kernelspecs_list` with `dir` set to the notebook's folder, and leave out `kernel` when it shows a folder default (a `.ganymede.toml`); otherwise use the kernel the user asks for, else the one their notebooks nearby use.
- Before each step, add a short Markdown note with `cell_add` saying what you are about to find out and why.
- Run the code that produces results with `cell_run`, so the notebook keeps both the code and its output. The outputs are the record of the run: keep them.
- When an output is too large or too private to keep, pass `keep_outputs: false` (or call `cell_clear_outputs`): the code stays, the outputs stay out of the notebook. Don't print credentials at all.
- Use `cell_run` with `record: false` for checks that don't belong in the record (peeking at a value, trying a call).
- When a step happens outside the kernel (a shell command, a file you wrote), add it with `cell_add` and `mode: recorded`. Put its commands in a ```sh block and its output in a ```text block, never bare: a bare `# comment` line is a Markdown heading.
- After a result, add a Markdown note with what it shows. Fix a wrong cell with `cell_edit` rather than adding another.
- Look at a chart before writing what it shows: if `cell_run` returned no image, `cell_snapshot` with the cell's id returns it.
- To show the user a result, paste what `cell_snapshot` returns for the cells behind it: charts as image files, tables as Markdown, code as a fenced block.
- A person may edit the notebook while you work. Before building on it again, call `notebook_read` with `since` set to the mark from your last `@@read` line, and work from what they changed. A reply that ends with an `@@changed` line means they changed it since your last read; an edit to a cell they changed is refused until you read it.
- End with a Markdown summary of what was found. `notebook_run_all` checks that the notebook runs top to bottom.";

#[tool_handler(router = self.tool_router)]
#[prompt_handler(router = self.prompt_router)]
impl ServerHandler for Notebooks {
    /// The tool's reply, then an `@@changed` line for each notebook
    /// others changed since this connection's read mark, so an agent in
    /// the middle of its work learns of a person's edits on its next call.
    /// Reads leave it out: they report the changes themselves.
    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, McpError> {
        let (bound, key) = self.bind_client(&context, true)?;
        let reads = matches!(request.name.as_ref(), "notebook_read" | "notebook_open");
        let tcc = rmcp::handler::server::tool::ToolCallContext::new(&bound, request, context);
        let mut r = bound.tool_router.call(tcc).await?;
        if !reads {
            if let CallToolResponse::Complete(res) = &mut r {
                let lines = bound.changed_lines().await;
                if !lines.is_empty() {
                    res.content.push(ContentBlock::text(lines));
                }
            }
        }
        if let Some(key) = key {
            bound.touch_key(key);
        }
        Ok(r)
    }

    async fn initialize(
        &self,
        request: InitializeRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<InitializeResult, McpError> {
        // `ganymede mcp` names the agent's folder when it forwards to a
        // server rooted above it (`DIR_META`).
        let raw = request
            .meta
            .as_ref()
            .and_then(|m| m.get(DIR_META))
            .or_else(|| context.meta.get(DIR_META))
            .and_then(Value::as_str);
        // A bad folder fails here, not as an outside-root error on every
        // later call that names the agent's path instead.
        if let Some(raw) = raw.filter(|d| !valid_dir(d)) {
            return Err(err(format!(
                "{DIR_META} must be a folder under the server root, without `..` or `\\`: {raw:?}"
            )));
        }
        let dir = raw
            .map(ganymede_contents::normalize_api_path)
            .filter(|d| !d.is_empty());
        self.session.store(true, Ordering::Release);
        *self.conn.dir.lock().expect("dir") = dir;
        context.peer.set_peer_info(request.clone());
        let name = ganymede_documents::clean_name(&request.client_info.name);
        if !name.is_empty() {
            *self.conn.client.lock().expect("client") = name;
        }
        self.negotiate_initialize(&request)
    }

    async fn discover(
        &self,
        context: RequestContext<RoleServer>,
    ) -> Result<DiscoverResult, McpError> {
        // Validate any client id / folder metadata and record it when
        // supplied, without allocating empty state for plain probes.
        let _bound = self.bind_client_for_discover(&context)?;
        Ok(DiscoverResult::from_server_info(
            self.supported_protocol_versions().into_owned(),
            self.get_info(),
        ))
    }

    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(
            ServerCapabilities::builder()
                .enable_tools()
                .enable_prompts()
                .enable_resources()
                .enable_skills()
                .build(),
        )
        .with_server_info(Implementation::new("ganymede", env!("CARGO_PKG_VERSION")))
        .with_instructions(
            "Jupyter notebooks on a Ganymede server. Open one with notebook_open, \
             then journal your work into it: cell_run records code with its output, \
             cell_add adds Markdown notes. The `journal` prompt (or the `journal` skill, \
             for clients that load MCP skills) has the conventions.",
        )
    }

    async fn list_skills(
        &self,
        _request: Option<PaginatedRequestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<ListSkillsResult, McpError> {
        let _ = self.bind_client(&context, false);
        Ok(ListSkillsResult::with_all_items(skills::list()))
    }

    async fn get_skill(
        &self,
        request: GetSkillRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<GetSkillResult, McpError> {
        let _ = self.bind_client(&context, false);
        skills::get(&request.uri)
            .map(GetSkillResult::new)
            .ok_or_else(|| McpError::invalid_params(format!("no skill at {}", request.uri), None))
    }

    async fn list_resources(
        &self,
        _request: Option<PaginatedRequestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<ListResourcesResult, McpError> {
        let (bound, _) = self.bind_client(&context, false)?;
        let current = bound.conn.current.lock().expect("current").clone();
        let resources = current
            .into_iter()
            .map(|p| {
                // Named as this connection's tools name the notebook.
                let shown = bound.show(&p);
                Resource::new(format!("notebook://{shown}"), shown).with_mime_type("text/markdown")
            })
            .collect();
        Ok(ListResourcesResult::with_all_items(resources))
    }

    async fn read_resource(
        &self,
        request: ReadResourceRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<ReadResourceResponse, McpError> {
        if request.uri.starts_with(skills::SCHEME) {
            let _ = self.bind_client(&context, false);
            let (mime, text) = skills::file(&request.uri).ok_or_else(|| {
                McpError::resource_not_found(format!("no such skill file: {}", request.uri), None)
            })?;
            return Ok(ReadResourceResult::new(vec![ResourceContents::text(
                text,
                request.uri.clone(),
            )
            .with_mime_type(mime)])
            .into());
        }
        let (bound, key) = self.bind_client(&context, true)?;
        let Some(path) = request.uri.strip_prefix("notebook://") else {
            return Err(McpError::resource_not_found(
                format!("not a notebook:// or skill:// URI: {}", request.uri),
                None,
            ));
        };
        // From this connection's directory, as the tools' paths; they are
        // normalized, so one file is one room.
        let path = bound.resolve(path);
        if !path.ends_with(".ipynb") {
            return Err(McpError::resource_not_found(
                format!("not a notebook: {}", bound.show(&path)),
                None,
            ));
        }
        let nb = bound.notebook(&path).await?;
        if let Some(key) = key {
            bound.touch_key(key);
        }
        Ok(ReadResourceResult::new(vec![ResourceContents::text(
            bound.render(&nb, true),
            request.uri.clone(),
        )])
        .into())
    }
}

/// The cells of `nb` in order, each as its id and its type and source
/// joined, and with `counts` a code cell's execution count too: what a
/// run of the whole notebook was of, and left behind.
fn run_layout(nb: &Notebook, counts: bool) -> Vec<(String, String)> {
    nb.cells
        .iter()
        .map(|c| {
            let source = match c {
                Cell::Code(c) if counts => {
                    format!("{:?}\n{}", c.execution_count, c.source.as_str())
                }
                Cell::Code(c) => c.source.as_str().to_string(),
                Cell::Markdown(c) => c.source.as_str().to_string(),
                Cell::Raw(c) => c.source.as_str().to_string(),
                Cell::Unknown(v) => v.to_string(),
            };
            (
                c.id().unwrap_or_default().to_string(),
                format!("{}\n{source}", c.cell_type().unwrap_or_default()),
            )
        })
        .collect()
}

/// The room edit that ends a `notebook_run_all`: write the stamp when `run`
/// is a clean run (its layout, with counts, and the kernel) and `room` is
/// still as that layout has it, or else remove any stamp.
fn clean_run_edit(
    room: &mut Room,
    run: Option<(Vec<(String, String)>, String)>,
    by: &str,
) -> ((), Effects) {
    let stamp = run.and_then(|(layout, kernel)| {
        let nb = room.notebook_with_ids()?.ok()?;
        (run_layout(&nb, true) == layout).then(|| {
            json!({"at": room_ops::now(), "by": by, "kernel": kernel,
                    "fingerprint": schema::source_fingerprint(&nb)})
        })
    });
    room.edit(|txn, roots| schema::set_clean_run(txn, roots, stamp))
}

/// Whether every code cell with code in it has run, in order, on one
/// fresh run of the kernel, and none ended with an error. A restart leaves
/// the old counts, and a cell that was skipped keeps its old one, so the
/// counts must start at 1, as a restarted kernel's do, and follow each
/// other by exactly one: work on the kernel before the first cell, another
/// run in between, or a restart during the run, breaks the sequence.
fn ran_clean(nb: &Notebook) -> bool {
    let mut last = 0u64;
    for c in &nb.cells {
        let Cell::Code(code) = c else { continue };
        if code.source.as_str().trim().is_empty() {
            continue;
        }
        let failed = code.outputs.iter().any(|o| matches!(o, Output::Error(_)));
        if failed || code.execution_count != last.checked_add(1) {
            return false;
        }
        last += 1;
    }
    true
}

/// A person's cell `notebook_requests` lists.
enum PersonCell {
    /// An open request, with its text.
    Request(String),
    /// Another cell they last changed (the `edits` spike), with
    /// [`marks::fingerprint`].
    Edit(u64),
}

use crate::room_ops::now;

pub(crate) fn new_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..12].to_string()
}

/// A recorded step's Markdown `source`, inside a ```text fence when it has
/// no fenced block of its own (#930). An agent that writes a shell session
/// bare gets its `# comment` lines rendered as headings; fenced, it reads
/// as the session it was. The fence is longer than any backtick run in the
/// source, so nothing in it can close it early.
fn fence_recorded(source: &str) -> Cow<'_, str> {
    // CommonMark: a fence opens with up to three spaces of indent.
    let fenced = source.lines().any(|l| {
        let t = l.trim_start_matches(' ');
        l.len() - t.len() <= 3 && (t.starts_with("```") || t.starts_with("~~~"))
    });
    if fenced || source.trim().is_empty() {
        return Cow::Borrowed(source);
    }
    let longest = source.split(|c| c != '`').map(str::len).max().unwrap_or(0);
    let fence = "`".repeat(longest.max(2) + 1);
    Cow::Owned(format!(
        "{fence}text\n{}\n{fence}\n",
        source.trim_end_matches('\n')
    ))
}

/// Whether `cell` is a Markdown cell an agent recorded as a step
/// (`metadata.ganymede.agent.mode` is `recorded`).
fn recorded_markdown<T: ReadTxn>(txn: &T, cell: &MapRef) -> bool {
    let field = |k: &str| {
        cell.get(txn, k)
            .map(|o| schema::out_to_json(txn, &o))
            .unwrap_or(Value::Null)
    };
    field("cell_type") == "markdown" && field("metadata")["ganymede"]["agent"]["mode"] == "recorded"
}

/// Mark a new cell's code collapsed, where JupyterLab keeps it
/// (`metadata.jupyter.source_hidden`), so JupyterLab, VS Code and the
/// apps show it folded.
fn collapse(metadata: &mut Value) {
    metadata["jupyter"]["source_hidden"] = json!(true);
}

/// The note a run adds when the notebook leaves out its outputs.
const OUTPUTS_DROPPED: &str =
    "Outputs left out of the notebook (keep_outputs: false); they are only in this reply.";

/// The note when a cell that leaves its outputs out is still running.
const OUTPUTS_LATER: &str = "The cell is still running, and its outputs reach the notebook when it finishes. Call cell_clear_outputs then.";

/// Whether a cell's metadata marks its outputs to stay out of the
/// notebook: `metadata.ganymede.outputs` is `"dropped"`.
fn outputs_dropped(metadata: &serde_json::Map<String, Value>) -> bool {
    metadata
        .get("ganymede")
        .and_then(|g| g.get("outputs"))
        .and_then(Value::as_str)
        == Some("dropped")
}

/// Set or clear the mark [`outputs_dropped`] reads.
fn mark_dropped(txn: &mut TransactionMut, cell: &ganymede_documents::yrs::MapRef, drop: bool) {
    let meta = match cell.get(txn, "metadata") {
        Some(Out::YMap(m)) => m,
        _ => cell.insert(
            txn,
            "metadata",
            ganymede_documents::yrs::MapPrelim::default(),
        ),
    };
    let mut g = meta
        .get(txn, "ganymede")
        .map(|o| schema::out_to_json(txn, &o))
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    let had = g["outputs"] == json!("dropped");
    if had == drop {
        return;
    }
    let obj = g.as_object_mut().expect("an object");
    if drop {
        obj.insert("outputs".into(), json!("dropped"));
    } else {
        obj.remove("outputs");
    }
    meta.insert(txn, "ganymede", schema::json_to_any(&g));
}

/// `result` with `note` after its text.
fn with_note(mut result: CallToolResult, note: &str) -> CallToolResult {
    result.content.push(ContentBlock::text(note));
    result
}

pub use crate::room_ops::HISTORY_LIMIT;

/// Parsed client identity and connection-directory metadata from a
/// sessionless (`2026-07-28`) HTTP request.
struct RequestClientMeta {
    explicit_id: Option<String>,
    dir_update: Option<Option<String>>,
    client_info: Option<Implementation>,
}

fn parse_request_client_meta(
    context: &RequestContext<RoleServer>,
    parts: &axum::http::request::Parts,
) -> Result<RequestClientMeta, McpError> {
    let explicit_id = if let Some(v) = context.meta.get(CLIENT_META) {
        let s = v
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| err(format!("{CLIENT_META} must be a non-empty string")))?;
        Some(s.to_string())
    } else if let Some(hv) = parts.headers.get(CLIENT_HEADER) {
        let s = hv
            .to_str()
            .map_err(|_| err(format!("{CLIENT_HEADER} must be valid UTF-8")))?
            .trim();
        if s.is_empty() {
            return Err(err(format!("{CLIENT_HEADER} must not be empty")));
        }
        Some(s.to_string())
    } else {
        None
    };

    let dir_update = if let Some(v) = context.meta.get(DIR_META) {
        let raw = v
            .as_str()
            .ok_or_else(|| err(format!("{DIR_META} must be a string")))?;
        if !valid_dir(raw) {
            return Err(err(format!(
                "{DIR_META} must be a folder under the server root, without `..` or `\\`: {raw:?}"
            )));
        }
        Some(Some(ganymede_contents::normalize_api_path(raw)).filter(|d| !d.is_empty()))
    } else if let Some(hv) = parts.headers.get(DIR_HEADER) {
        let raw = hv
            .to_str()
            .map_err(|_| err(format!("{DIR_HEADER} must be valid UTF-8")))?;
        if !valid_dir(raw) {
            return Err(err(format!(
                "{DIR_HEADER} must be a folder under the server root, without `..` or `\\`: {raw:?}"
            )));
        }
        Some(Some(ganymede_contents::normalize_api_path(raw)).filter(|d| !d.is_empty()))
    } else {
        None
    };

    Ok(RequestClientMeta {
        explicit_id,
        dir_update,
        client_info: context.meta.client_info(),
    })
}

impl Notebooks {
    /// For sessionless (`2026-07-28`) HTTP requests, resolves the caller's
    /// shared [`ClientState`] from `clients`, updates `client` / `dir` from
    /// request metadata, and returns a cheap clone bound to that state.
    /// Legacy sessions (`initialize` + `Mcp-Session-Id`) and non-HTTP
    /// handlers keep their own `self.conn`.
    fn bind_client(
        &self,
        context: &RequestContext<RoleServer>,
        create: bool,
    ) -> Result<(Self, Option<ClientKey>), McpError> {
        if self.session.load(Ordering::Acquire) {
            return Ok((self.clone(), None));
        }
        let Some(clients) = &self.clients else {
            return Ok((self.clone(), None));
        };
        let Some(parts) = context.extensions.get::<axum::http::request::Parts>() else {
            return Ok((self.clone(), None));
        };
        let parsed = parse_request_client_meta(context, parts)?;
        let principal = parts
            .extensions
            .get::<AuthPrincipal>()
            .unwrap_or(&AuthPrincipal::Anonymous);
        let key = ClientKey::derive(
            principal,
            parsed.explicit_id.as_deref(),
            parsed.client_info.as_ref(),
        );
        self.bind_key(clients, key, parsed, create)
    }

    /// Variant of [`Self::bind_client`] for `server/discover`: validates
    /// metadata and only allocates a new entry when the request carries a
    /// connection folder (`ganymede/dir` / `X-Ganymede-Dir`) or an explicit
    /// client id (`ganymede/client` / `X-Ganymede-Client`).
    fn bind_client_for_discover(
        &self,
        context: &RequestContext<RoleServer>,
    ) -> Result<(Self, Option<ClientKey>), McpError> {
        if self.session.load(Ordering::Acquire) {
            return Ok((self.clone(), None));
        }
        let Some(clients) = &self.clients else {
            return Ok((self.clone(), None));
        };
        let Some(parts) = context.extensions.get::<axum::http::request::Parts>() else {
            return Ok((self.clone(), None));
        };
        let parsed = parse_request_client_meta(context, parts)?;
        let create = parsed.dir_update.is_some() || parsed.explicit_id.is_some();
        let principal = parts
            .extensions
            .get::<AuthPrincipal>()
            .unwrap_or(&AuthPrincipal::Anonymous);
        let key = ClientKey::derive(
            principal,
            parsed.explicit_id.as_deref(),
            parsed.client_info.as_ref(),
        );
        self.bind_key(clients, key, parsed, create)
    }

    fn bind_key(
        &self,
        clients: &Arc<Mutex<Clients>>,
        key: ClientKey,
        parsed: RequestClientMeta,
        create: bool,
    ) -> Result<(Self, Option<ClientKey>), McpError> {
        let now = tokio::time::Instant::now();
        let conn = if create {
            let (conn, evicted) = clients.lock().expect("clients").get_or_create(key, now);
            drop(evicted);
            conn
        } else {
            let (existing, expired) = clients.lock().expect("clients").touch_existing(key, now);
            drop(expired);
            let Some(conn) = existing else {
                return Ok((self.clone(), None));
            };
            conn
        };
        if let Some(info) = parsed.client_info {
            let name = ganymede_documents::clean_name(&info.name);
            if !name.is_empty() {
                *conn.client.lock().expect("client") = name;
            }
        }
        if let Some(dir) = parsed.dir_update {
            *conn.dir.lock().expect("dir") = dir;
        }
        let mut bound = self.clone();
        bound.conn = conn;
        Ok((bound, Some(key)))
    }

    /// Refreshes `last_used` for `key` after a request finishes so long-running
    /// tools (e.g. `cell_run`) start their idle clock at completion.
    fn touch_key(&self, key: ClientKey) {
        if let Some(clients) = &self.clients {
            let (_, expired) = clients
                .lock()
                .expect("clients")
                .touch_existing(key, tokio::time::Instant::now());
            drop(expired);
        }
    }

    fn provenance(&self, mode: &str) -> Value {
        json!({"ganymede": {"agent": {"by": self.client_name(), "mode": mode, "at": now()}}})
    }

    /// An error for a refusal, with the `not_joined` note added when the
    /// refusal is that another server owns the notebook.
    fn refusal(&self, msg: String) -> McpError {
        match &self.opts.not_joined {
            Some(note) if msg.contains(room_ops::OPEN_ELSEWHERE) => err(format!("{msg}. {note}")),
            _ => err(msg),
        }
    }

    fn can_edit(&self) -> Result<(), McpError> {
        if self.opts.read_only {
            return Err(err("this server is read-only"));
        }
        Ok(())
    }

    fn can_execute(&self) -> Result<(), McpError> {
        if self.opts.read_only || self.opts.no_execute {
            return Err(err("execution is turned off on this server"));
        }
        Ok(())
    }

    /// `path` from this connection, as an API path from the root.
    fn resolve(&self, path: &str) -> String {
        resolve_from(self.conn.dir.lock().expect("dir").as_deref(), path)
    }

    /// Where the person's app can reach this server from, for a call that
    /// came over HTTP ([`reach`]); [`Reach::Local`] for calls that didn't.
    fn caller_url(&self, context: &RequestContext<RoleServer>) -> Reach {
        let Some(parts) = context.extensions.get::<axum::http::request::Parts>() else {
            return Reach::Local;
        };
        caller_reach(
            parts,
            self.state.trust_xheaders,
            &self.state.tailnet_allow,
            &self.state.base_url,
        )
    }

    /// API path `path` as this connection sees it.
    fn show(&self, path: &str) -> String {
        show_from(self.conn.dir.lock().expect("dir").as_deref(), path)
    }

    fn path(&self, path: Option<String>) -> Result<String, McpError> {
        match path {
            Some(p) => Ok(self.resolve(&p)),
            None => self
                .conn
                .current
                .lock()
                .expect("current")
                .clone()
                .ok_or_else(|| err("no notebook open: call notebook_open first, or pass path")),
        }
    }

    async fn room<R: Send + 'static>(
        &self,
        path: &str,
        f: impl FnOnce(&mut Room) -> (R, Effects) + Send + 'static,
    ) -> Result<R, McpError> {
        // By room id, so a file recreated at the same path (a new room)
        // is held too; a room that stopped is held again.
        let room_id = notebook_room_id(&self.state.collab, &self.state.contents, path)
            .await
            .map_err(|e| err(format!("cannot open {path}: {e}", path = self.show(path))))?;
        let held = self
            .conn
            .holds
            .lock()
            .expect("holds")
            .get(&room_id)
            .is_some_and(Hold::is_live);
        if !held {
            let agent = Listing::Agent(self.client_name());
            if let Some(h) =
                hold_notebook(&self.state.collab, &self.state.contents, &room_id, agent).await
            {
                // A hold made meanwhile by another call is replaced; it
                // leaves the room as this one joins it.
                let mut holds = self.conn.holds.lock().expect("holds");
                holds.retain(|_, h| h.is_live());
                holds.insert(room_id.clone(), h);
            }
        }
        // The same room as the hold, even if the file moves meanwhile:
        // the room follows its file id.
        with_notebook(&self.state.collab, &self.state.contents, &room_id, f)
            .await
            .ok_or_else(|| err(format!("cannot open {path}", path = self.show(path))))
    }

    /// The name this connection's client gave.
    fn client_name(&self) -> String {
        self.conn.client.lock().expect("client").clone()
    }

    /// `f` in the notebook's room if this connection holds it open now;
    /// `None` otherwise, without opening or holding it.
    async fn held_room<R: Send + 'static>(
        &self,
        path: &str,
        f: impl FnOnce(&mut Room) -> (R, Effects) + Send + 'static,
    ) -> Option<R> {
        let room_id = notebook_room_id(&self.state.collab, &self.state.contents, path)
            .await
            .ok()?;
        let held = self
            .conn
            .holds
            .lock()
            .expect("holds")
            .get(&room_id)
            .is_some_and(Hold::is_live);
        if !held {
            return None;
        }
        with_notebook(&self.state.collab, &self.state.contents, &room_id, f).await
    }

    async fn notebook(&self, path: &str) -> Result<Notebook, McpError> {
        self.room(path, |room| (room.notebook_with_ids(), Effects::default()))
            .await?
            .ok_or_else(|| err(format!("{path} is not a notebook", path = self.show(path))))?
            .map_err(|e| err(e.to_string()))
    }

    /// The notebook, and this connection's read mark moved to it.
    async fn read_marked(&self, path: &str) -> Result<(Notebook, String), McpError> {
        let token = self
            .conn
            .tokens
            .lock()
            .expect("tokens")
            .entry(path.to_string())
            .or_insert_with(marks::token)
            .clone();
        let (marks, t, p) = (self.marks.clone(), token.clone(), path.to_string());
        // In the room, so no edit lands between the read and the mark.
        let nb = self
            .room(path, move |room| {
                let nb = room.notebook_with_ids();
                if let Some(Ok(nb)) = &nb {
                    marks
                        .lock()
                        .expect("marks")
                        .set(&t, &p, marks::snapshot(nb), marks::runs(nb));
                }
                (nb, Effects::default())
            })
            .await?
            .ok_or_else(|| err(format!("{path} is not a notebook", path = self.show(path))))?
            .map_err(|e| err(e.to_string()))?;
        Ok((nb, token))
    }

    /// An `@@changed` line for each notebook this connection has a read
    /// mark for that others changed since: what changed, and the read
    /// that takes it in. The marks don't move.
    async fn changed_lines(&self) -> String {
        let tokens: Vec<(String, String)> = self
            .conn
            .tokens
            .lock()
            .expect("tokens")
            .iter()
            .map(|(p, t)| (p.clone(), t.clone()))
            .collect();
        let mut out = String::new();
        for (path, token) in tokens {
            // Diffed in the room, as `read_since` does, so no edit of this
            // connection's own lands between the mark and the notebook; and
            // only in a room this connection still holds, so a notebook it
            // finished with isn't opened again.
            let (marks, t, p) = (self.marks.clone(), token.clone(), path.clone());
            let client = self.client_name();
            let diffed = self
                .held_room(&path, move |room| {
                    let c = match room.notebook_with_ids() {
                        Some(Ok(nb)) => {
                            let now = marks::snapshot(&nb);
                            let runs = marks::runs(&nb);
                            let found = match marks.lock().expect("marks").get(&t) {
                                Some(m) if m.path == p => Some(marks::since(m, &now, &runs)),
                                _ => None,
                            };
                            found.map(|mut c| {
                                c.credit(room, &nb, &client);
                                c
                            })
                        }
                        _ => None,
                    };
                    (c, Effects::default())
                })
                .await;
            let Some(Some(c)) = diffed else {
                continue;
            };
            if c.is_empty() {
                continue;
            }
            let what: Vec<String> = [
                (c.added.len(), "added"),
                (c.edited.len(), "edited"),
                (c.moved.len(), "moved"),
                (c.deleted.len(), "deleted"),
                (c.ran.len(), "ran"),
            ]
            .iter()
            .filter(|(n, _)| *n > 0)
            .map(|(n, w)| format!("{n} {w}"))
            .collect();
            let shown = self.show(&path);
            let names = c.names();
            // Someone the line doesn't name made some of the counted
            // changes: say so, rather than credit them to the names.
            let unnamed = !c.moved.is_empty()
                || !c.deleted.is_empty()
                || !c.ran.is_empty()
                || c.added
                    .iter()
                    .chain(&c.edited)
                    .any(|id| !c.by.contains_key(id));
            let by = if names.is_empty() {
                String::new()
            } else if unnamed {
                let quoted: Vec<String> = names.iter().map(|n| json!(n).to_string()).collect();
                format!(" by {} and others", quoted.join(", "))
            } else {
                // Quoted, as JSON strings: the names are the clients' own.
                let quoted: Vec<String> = names.iter().map(|n| json!(n).to_string()).collect();
                format!(" by {}", quoted.join(", "))
            };
            let asks = match c.requests.len() {
                0 => String::new(),
                1 => ", including a request to you".to_string(),
                n => format!(", including {n} requests to you"),
            };
            out.push_str(&format!(
                "@@changed {shown}: cells changed{by} since your last read ({}{asks}). \
                 Call notebook_read(path: \"{shown}\", since: \"{token}\") before building on it.\n",
                what.join(", ")
            ));
        }
        out
    }

    /// The notebook and what changed since read mark `since`, which then
    /// moves to it. `None` when the server has no such mark.
    async fn read_since(
        &self,
        path: &str,
        since: &str,
    ) -> Result<Option<(Notebook, marks::Changes)>, McpError> {
        match self.marks.lock().expect("marks").get(since) {
            // A mark for another path (the notebook was renamed, or the
            // caller mixed them up) is as good as none: the whole
            // notebook follows.
            Some(m) if m.path == path => {}
            _ => return Ok(None),
        }
        let (marks, t, p) = (self.marks.clone(), since.to_string(), path.to_string());
        let client = self.client_name();
        let r = self
            .room(path, move |room| {
                let r = match room.notebook_with_ids() {
                    Some(Ok(nb)) => {
                        let now = marks::snapshot(&nb);
                        let runs = marks::runs(&nb);
                        let mut marks = marks.lock().expect("marks");
                        match marks.get(&t).filter(|m| m.path == p) {
                            Some(m) => {
                                let mut changes = marks::since(m, &now, &runs);
                                m.cells = now;
                                m.runs = runs;
                                changes.credit(room, &nb, &client);
                                Ok(Some((nb, changes)))
                            }
                            None => Ok(None),
                        }
                    }
                    Some(Err(e)) => Err(e.to_string()),
                    None => Err("not a notebook".to_string()),
                };
                (r, Effects::default())
            })
            .await?;
        r.map_err(|e| err(format!("{path}: {e}", path = self.show(path))))
    }

    /// Edit the notebook's room with `f`, moving this connection's read
    /// mark past the change to cells `ids`, so the change isn't reported
    /// to it as someone else's: only the `aspect` the tool changes, and
    /// only when `f` changed the document (a failed or no-op edit adopts
    /// nothing, so someone else's change to the cell is still reported).
    /// `also` is another read mark to move the same way (`cell_add`'s
    /// `mark`), when it is for this notebook.
    ///
    /// Before the edit, each of `ids` already in the notebook must be as
    /// this connection's mark has it: an edit to a cell someone else
    /// changed since the read would lose their change unseen, so it is
    /// refused with the cell as it is now. Without a mark, or with one
    /// the server forgot, nothing is checked.
    async fn own_edit<R: Send + 'static>(
        &self,
        path: &str,
        ids: Vec<String>,
        aspect: marks::Aspect,
        also: Option<String>,
        f: impl FnOnce(&mut Room) -> (R, Effects) + Send + 'static,
    ) -> Result<R, McpError> {
        self.own_edit_checking(path, ids, Vec::new(), aspect, also, f)
            .await
    }

    /// [`Notebooks::own_edit`] that also refuses the edit when one of
    /// cells `check` changed unseen, without crediting or adopting them:
    /// for a cell the edit reads but doesn't change as the agent's
    /// (the request `cell_add(answers)` closes).
    async fn own_edit_checking<R: Send + 'static>(
        &self,
        path: &str,
        ids: Vec<String>,
        check: Vec<String>,
        aspect: marks::Aspect,
        also: Option<String>,
        f: impl FnOnce(&mut Room) -> (R, Effects) + Send + 'static,
    ) -> Result<R, McpError> {
        let own = self.conn.tokens.lock().expect("tokens").get(path).cloned();
        let mut tokens: Vec<String> = own.iter().cloned().collect();
        tokens.extend(also.filter(|t| !tokens.contains(t)));
        let (marks, p) = (self.marks.clone(), path.to_string());
        let checked = ids.clone();
        let client = self.client_name();
        let r = self
            .room(path, move |room| {
                // Another server owns the file (#272): its room would undo
                // the edit and never save it, so refuse it here.
                if !room_ops::writable(room) {
                    return (Err(Refused::ReadOnly), Effects::default());
                }
                // Nothing to refuse for no cells (clearing outputs).
                let checking = own
                    .as_ref()
                    .filter(|_| !checked.is_empty() || !check.is_empty());
                if let (Some(own), Some(Ok(nb))) = (checking, room.notebook_with_ids()) {
                    let now = marks::snapshot(&nb);
                    let mut marks = marks.lock().expect("marks");
                    if let Some(m) = marks.get(own).filter(|m| m.path == p) {
                        // A `check` cell the mark lacks is new to the
                        // reader: no version of it could be overwritten
                        // unseen.
                        let known = |id: &&String| m.cells.iter().any(|(i, _)| i == *id);
                        if let Some(id) = checked
                            .iter()
                            .chain(check.iter().filter(known))
                            .find(|id| marks::unseen(&m.cells, &now, id))
                        {
                            // The cell as the check saw it, for the message.
                            let cell = nb
                                .cells
                                .iter()
                                .enumerate()
                                .find(|(_, c)| c.id() == Some(id.as_str()))
                                .map(|(i, c)| Box::new((i, c.clone())));
                            return (
                                Err(Refused::Unseen(id.clone(), own.clone(), cell)),
                                Effects::default(),
                            );
                        }
                    }
                }
                let (r, fx) = f(room);
                // The agent's own source changes are credited to it, not
                // to a person; a move changes no source.
                if fx.changed && aspect != marks::Aspect::Place {
                    let author = ganymede_documents::Author {
                        name: client,
                        person: false,
                    };
                    room.set_author(&ids, &author);
                }
                if tokens.is_empty() || !fx.changed {
                    return (Ok(r), fx);
                }
                if let Some(Ok(nb)) = room.notebook_with_ids() {
                    let now = marks::snapshot(&nb);
                    let mut marks = marks.lock().expect("marks");
                    for token in &tokens {
                        if let Some(m) = marks.get(token).filter(|m| m.path == p) {
                            for id in &ids {
                                marks::adopt(&mut m.cells, &now, id, aspect);
                            }
                        }
                    }
                }
                (Ok(r), fx)
            })
            .await?;
        match r {
            Ok(r) => Ok(r),
            Err(Refused::ReadOnly) => Err(self.refusal(format!(
                "{path} {}, so it is read-only here",
                room_ops::OPEN_ELSEWHERE,
                path = self.show(path)
            ))),
            Err(Refused::Unseen(id, token, cell)) => {
                let cell = cell
                    .map(|b| self.render_cell_as(b.0, &b.1, true, None))
                    .unwrap_or_default();
                Err(err(format!(
                    "Cell {id} changed since your last read of {shown}, by a person or another \
                     agent, so this edit wasn't made. It is now:\n\n{cell}\n\
                     Take in their changes with notebook_read(path: \"{shown}\", since: \"{token}\"), \
                     then redo your edit on top of them.",
                    shown = self.show(path)
                )))
            }
        }
    }

    async fn create(
        &self,
        path: &str,
        kernel: Option<&str>,
        title: Option<&str>,
    ) -> Result<bool, McpError> {
        let specs = self
            .state
            .kernels
            .kernelspecs()
            .map_err(|e| err(e.message))?;
        let name = kernel.unwrap_or(&specs.default);
        let mut metadata = json!({"ganymede": {"journal": true}});
        if let Some(spec) = specs.kernelspecs.get(name) {
            metadata["kernelspec"] = json!({
                "display_name": spec.spec.display_name,
                "language": spec.spec.language,
                "name": name,
            });
        } else if kernel.is_some() {
            return Err(err(format!("no kernel named {name}")));
        }
        let cells: Vec<Value> = title
            .map(|t| json!({"cell_type": "markdown", "id": new_id(), "metadata": {}, "source": format!("# {t}")}))
            .into_iter()
            .collect();
        let nb = json!({"cells": cells, "metadata": metadata, "nbformat": 4, "nbformat_minor": 5});
        // Its directories, as `mkdir -p`.
        let mut made_dirs = false;
        if let Some((dir, _)) = path.rsplit_once('/') {
            made_dirs = self.mkdirs(dir).await?;
        }
        self.state
            .contents
            .save(path, SaveRequest::notebook(nb))
            .await
            .map_err(|e| err(e.to_string()))?;
        Ok(made_dirs)
    }

    /// Whether this connection holds `path`'s room open now.
    async fn holds_room(&self, path: &str) -> bool {
        let Ok(id) = notebook_room_id(&self.state.collab, &self.state.contents, path).await else {
            return false;
        };
        self.conn
            .holds
            .lock()
            .expect("holds")
            .get(&id)
            .is_some_and(Hold::is_live)
    }

    /// Let go of this connection's hold on `path`'s room (it leaves the
    /// room as the hold drops).
    async fn release_hold(&self, path: &str) {
        if let Ok(id) = notebook_room_id(&self.state.collab, &self.state.contents, path).await {
            self.conn.holds.lock().expect("holds").remove(&id);
        }
    }

    /// `e`, for a failed open, once what this call made is undone: the
    /// hold on the room (if the connection had none before), the notebook
    /// it created (`created`) and then the session it started (`session`).
    /// The notebook stays if the file changed since, someone has it open,
    /// or someone has a session on it (one this call joined); the session
    /// stays with a notebook someone has open. Folders it made stay. A
    /// session it joined, and a notebook that was there, are left. What
    /// stays, and why, is in the message.
    async fn failed_open(
        &self,
        path: &str,
        created: Option<Created>,
        session: Session,
        had_hold: bool,
        e: McpError,
    ) -> McpError {
        if !had_hold {
            self.release_hold(path).await;
        }
        let mut msg = e.message.to_string();
        let shown = self.show(path);
        // The file first, under the move lock, so a notebook someone has
        // open is kept with its kernel: they may have edits not saved yet,
        // and a kernel they use.
        let mut open = false;
        let tail = match created {
            None => String::new(),
            Some(Created { stamp, made_dirs }) => {
                let folders = if made_dirs {
                    " (the folders it made stay)"
                } else {
                    ""
                };
                let stays = match stamp {
                    None => Some("the contents aren't a local folder".to_string()),
                    // A session another client made while this call waited:
                    // its kernel runs code in the file.
                    Some(_) if matches!(session, Session::Joined) => {
                        Some("someone has a session on it".to_string())
                    }
                    Some(st) => match self
                        .state
                        .collab
                        .delete_if_unchanged(&self.state.contents, path, &st)
                        .await
                    {
                        Ok(DeleteIf::Deleted) => None,
                        Ok(DeleteIf::Changed) => {
                            Some("it changed since this call created it".to_string())
                        }
                        Ok(DeleteIf::InUse) => {
                            open = true;
                            Some(match session {
                                Session::Started(_) => {
                                    "someone has it open; it and its kernel stay".to_string()
                                }
                                _ => "someone has it open".to_string(),
                            })
                        }
                        Err(d) => Some(format!("deleting it failed: {d}")),
                    },
                };
                match stays {
                    None => format!("the notebook was removed{folders}, "),
                    Some(why) => format!("{shown} was created and stays ({why}){folders}, but "),
                }
            }
        };
        if let (Session::Started(id), false) = (&session, open) {
            // Not found: someone else deleted it, and its kernel with it.
            if let Err(d) = self.state.sessions.delete(id).await {
                if d.status != 404 {
                    msg.push_str(&format!(
                        "; the kernel session it started for {shown} wasn't shut down: {}",
                        d.message
                    ));
                }
            }
        }
        err(format!("{msg}; {tail}no notebook is current, so pass path"))
    }

    /// Make `dir` (an API path) and its parents, as `mkdir -p`. True when
    /// it made any.
    async fn mkdirs(&self, dir: &str) -> Result<bool, McpError> {
        let mut made = false;
        let mut sofar = String::new();
        for part in dir.split('/').filter(|p| !p.is_empty()) {
            if !sofar.is_empty() {
                sofar.push('/');
            }
            sofar.push_str(part);
            if self
                .state
                .contents
                .get(&sofar, GetOptions::default())
                .await
                .is_err()
            {
                self.state
                    .contents
                    .save(&sofar, SaveRequest::directory())
                    .await
                    .map_err(|e| err(e.to_string()))?;
                made = true;
            }
        }
        Ok(made)
    }

    /// The kernel of the notebook's session, if it has one.
    fn running_kernel(&self, path: &str) -> Option<(String, String)> {
        self.state
            .sessions
            .list()
            .into_iter()
            .find(|s| s.path == path)
            .map(|s| (s.kernel.id, s.kernel.name))
    }

    /// The default kernel a `.ganymede.toml` sets for API directory
    /// `dir`, when the contents are a local directory.
    fn folder_kernel(&self, dir: &str) -> Result<Option<folder::FolderKernel>, McpError> {
        self.state
            .collab
            .folder_kernel(dir)
            .map_err(|e| err(format!("{}: {}", self.show(&e.file), e.why)))
    }

    /// [`Self::folder_kernel`], with an error naming the file when the
    /// kernel it sets isn't installed.
    fn installed_folder_kernel(&self, dir: &str) -> Result<Option<folder::FolderKernel>, McpError> {
        let Some(f) = self.folder_kernel(dir)? else {
            return Ok(None);
        };
        let specs = self
            .state
            .kernels
            .kernelspecs()
            .map_err(|e| err(e.message))?;
        if !specs.kernelspecs.contains_key(&f.kernel) {
            return Err(err(format!(
                "{} sets kernel {}, which isn't installed here (see kernelspecs_list); choose another with `notebook_open` and `kernel`, or fix the file",
                self.show(&f.file),
                f.kernel
            )));
        }
        Ok(Some(f))
    }

    /// The kernel of the notebook's session, started (with a session, so
    /// JupyterLab joins the same kernel) when there is none.
    async fn kernel_for(
        &self,
        path: &str,
        kernel: Option<&str>,
    ) -> Result<(String, String), McpError> {
        let (id, name, _) = self.kernel_session(path, kernel).await?;
        Ok((id, name))
    }

    /// [`Self::kernel_for`], and the id of the session this call started:
    /// `None` when it joined one that was running.
    async fn kernel_session(
        &self,
        path: &str,
        kernel: Option<&str>,
    ) -> Result<(String, String, Option<String>), McpError> {
        if let Some(s) = self
            .state
            .sessions
            .list()
            .into_iter()
            .find(|s| s.path == path)
        {
            return Ok((s.kernel.id, s.kernel.name, None));
        }
        let name = match kernel {
            Some(k) => Some(k.to_string()),
            None => {
                let own = self
                    .notebook(path)
                    .await
                    .ok()
                    .and_then(|nb| nb.metadata.get("kernelspec").cloned())
                    .and_then(|k| k["name"].as_str().map(str::to_string));
                match own {
                    Some(k) => Some(k),
                    // A notebook that names no kernel: its folder's default.
                    None => self
                        .installed_folder_kernel(folder::dir_of(path))?
                        .map(|f| f.kernel),
                }
            }
        };
        let (s, made) = self
            .state
            .sessions
            .create_reporting(SessionCreate {
                path: path.to_string(),
                name: Some(path.rsplit('/').next().unwrap_or(path).to_string()),
                type_: Some("notebook".into()),
                kernel: KernelRef { id: None, name },
            })
            .await
            .map_err(|e| err(e.message))?;
        Ok((s.kernel.id, s.kernel.name, made.then_some(s.id)))
    }

    async fn insert(
        &self,
        path: &str,
        cell: Value,
        after: Option<String>,
        mark: Option<String>,
    ) -> Result<(), McpError> {
        let id = cell["id"].as_str().unwrap_or_default().to_string();
        let r = self
            .own_edit(path, vec![id], marks::Aspect::All, mark, move |room| {
                room.edit(|txn, roots: &Roots| {
                    room_ops::insert(txn, roots, cell, after.as_deref())
                        .map_err(|a| format!("no cell {a}"))
                })
            })
            .await?;
        r.map_err(err)
    }

    /// Insert `cell` as the answer to request cell `request` and mark the
    /// request done, in one edit:
    /// `metadata.ganymede.request = {"done": <time>, "answer": <id>, "id": <request>}`.
    /// The request's source, author and place stay as they are. Refused,
    /// with nothing changed, when `request` isn't an open request a person
    /// wrote to this client, or changed since this connection's read.
    async fn insert_answer(
        &self,
        path: &str,
        cell: Value,
        after: Option<String>,
        mark: Option<String>,
        request: String,
    ) -> Result<(), McpError> {
        let id = cell["id"].as_str().unwrap_or_default().to_string();
        let client = self.client_name();
        let r = self
            .own_edit_checking(
                path,
                vec![id.clone()],
                vec![request.clone()],
                marks::Aspect::All,
                mark,
                move |room| {
                    let open = match room.notebook_with_ids() {
                        Some(Ok(nb)) => nb.cells.iter().any(|c| {
                            c.id() == Some(request.as_str()) && marks::is_request(c, &client)
                        }),
                        _ => false,
                    };
                    if !open || !room.author(&request).is_some_and(|a| a.person) {
                        return (
                            Err(format!(
                                "cell {request} is not an open request to you from a person, \
                                 so no cell was added; see notebook_requests"
                            )),
                            Effects::default(),
                        );
                    }
                    room.edit(|txn, roots: &Roots| {
                        let at = match &after {
                            None => schema::cell_index(txn, roots, &request),
                            Some(a) => schema::cell_index(txn, roots, a),
                        };
                        let Some(at) = at else {
                            return Err(format!(
                                "no cell {}",
                                after.as_deref().unwrap_or(&request)
                            ));
                        };
                        let Some(req) = schema::find_cell(txn, roots, &request) else {
                            return Err(format!("no cell {request}"));
                        };
                        let meta = match req.get(txn, "metadata") {
                            Some(Out::YMap(m)) => m,
                            _ => req.insert(
                                txn,
                                "metadata",
                                ganymede_documents::yrs::MapPrelim::default(),
                            ),
                        };
                        let mut g = meta
                            .get(txn, "ganymede")
                            .map(|o| schema::out_to_json(txn, &o))
                            .filter(Value::is_object)
                            .unwrap_or_else(|| json!({}));
                        g["request"] = json!({"done": now(), "answer": id, "id": request});
                        meta.insert(txn, "ganymede", schema::json_to_any(&g));
                        schema::insert_cell(txn, &roots.cells, at + 1, cell);
                        Ok(())
                    })
                },
            )
            .await?;
        r.map_err(err)
    }

    /// Stamp notebook `path` as run from a clean kernel
    /// (`metadata.ganymede.clean_run`), or remove the stamp for `None`.
    /// `Some((layout, kernel))` is a clean `notebook_run_all`: `layout` is
    /// the notebook as that run left it (`run_layout` with counts) and
    /// `kernel` the kernel it ran on. The stamp is written only if the
    /// notebook is still as `layout` has it, so an edit or a run since
    /// leaves none; otherwise any old stamp goes.
    async fn record_clean_run(
        &self,
        path: &str,
        run: Option<(Vec<(String, String)>, String)>,
    ) -> Result<(), McpError> {
        let by = self.client_name();
        self.own_edit(path, Vec::new(), marks::Aspect::Source, None, move |room| {
            clean_run_edit(room, run, &by)
        })
        .await
    }

    /// Clear the outputs of code cells `ids` and mark them to stay out of
    /// the notebook (`drop`), or take the mark off. False when no code
    /// cell has one of the ids.
    async fn drop_outputs(
        &self,
        path: &str,
        ids: Vec<String>,
        drop: bool,
    ) -> Result<bool, McpError> {
        // No ids for the read marks: clearing outputs changes no source or
        // place, and taking a source in would hide someone else's edit.
        // The cleared runs are this connection's own, though.
        let cleared = ids.clone();
        let found = self
            .own_edit(path, Vec::new(), marks::Aspect::Source, None, move |room| {
                room.edit(|txn, roots| {
                    let mut found = false;
                    for id in &ids {
                        let Some(cell) = schema::find_cell(txn, roots, id) else {
                            continue;
                        };
                        if cell
                            .get(txn, "cell_type")
                            .map(|o| schema::out_to_json(txn, &o))
                            != Some(json!("code"))
                        {
                            continue;
                        }
                        found = true;
                        if drop {
                            schema::set_outputs(txn, &cell, Vec::new());
                            // Outputs gone: no source ran to give them.
                            schema::clear_ran_source_hash(txn, &cell);
                        }
                        mark_dropped(txn, &cell, drop);
                    }
                    found
                })
            })
            .await?;
        // Taking the mark off changes no output: someone else's run since
        // the mark is still theirs to report.
        if drop {
            self.own_runs(path, cleared).await;
        }
        Ok(found)
    }

    /// A callback for [`crate::execute::run_and_wait`] that moves this
    /// connection's read mark past each cell as it finishes — both before
    /// and after a timeout, so a timed-out batch adopts each cell as it
    /// finishes instead of waiting for the whole batch (#763).
    ///
    /// Captures only `marks`, `self.conn.tokens` (detached from
    /// `ClientState.holds`, so held rooms close when the connection ends
    /// while late completions still adopt into any mark created or switched
    /// after the run started), and `path`. Ignores completions if the room
    /// has moved away from `path`.
    fn on_own_cell_done(&self, path: &str) -> crate::execute::OnCellDone {
        let tokens = self.conn.tokens.clone();
        let marks = self.marks.clone();
        let path = path.to_string();
        Arc::new(move |notebook, cell_id, count| {
            if notebook != Some(path.as_str()) {
                return;
            }
            let Some(token) = tokens.lock().expect("tokens").get(&path).cloned() else {
                return;
            };
            if let Some(m) = marks.lock().expect("marks").get(&token) {
                if m.path == path {
                    m.runs.insert(cell_id.to_string(), count);
                }
            }
        })
    }

    /// Move this connection's read mark past its clearing of cells `ids`,
    /// so they aren't reported to it as someone else's.
    async fn own_runs(&self, path: &str, ids: Vec<String>) {
        let Some(token) = self.conn.tokens.lock().expect("tokens").get(path).cloned() else {
            return;
        };
        let (marks, p) = (self.marks.clone(), path.to_string());
        let _ = self
            .room(path, move |room| {
                if let Some(Ok(nb)) = room.notebook_with_ids() {
                    let now = marks::runs(&nb);
                    if let Some(m) = marks.lock().expect("marks").get(&token) {
                        if m.path == p {
                            marks::adopt_runs(&mut m.runs, &now, &ids);
                        }
                    }
                }
                ((), Effects::default())
            })
            .await;
    }

    /// The ids of code cells marked to leave their outputs out, among
    /// all of them or just `only`.
    fn dropped_outputs(&self, nb: &Notebook, only: Option<&str>) -> Vec<String> {
        nb.cells
            .iter()
            .filter_map(|c| match c {
                Cell::Code(code) if outputs_dropped(&code.metadata) => code.id.clone(),
                _ => None,
            })
            .filter(|id| only.is_none_or(|o| o == id))
            .collect()
    }

    /// Run cell `id`, and when `drop`, clear its outputs after. A cell
    /// still running at the timeout keeps adding outputs, and the reply
    /// says so.
    async fn run_dropping(
        &self,
        path: &str,
        kernel_id: &str,
        id: String,
        timeout: Duration,
        drop: bool,
    ) -> Result<CallToolResult, McpError> {
        let (result, finished) = self
            .run_cells(path, kernel_id, vec![id.clone()], timeout)
            .await?;
        if !drop {
            return Ok(result);
        }
        self.drop_outputs(path, vec![id], true).await?;
        let note = if finished {
            OUTPUTS_DROPPED
        } else {
            OUTPUTS_LATER
        };
        Ok(with_note(result, note))
    }

    async fn run_cells(
        &self,
        path: &str,
        kernel_id: &str,
        ids: Vec<String>,
        timeout: Duration,
    ) -> Result<(CallToolResult, bool), McpError> {
        let finished = crate::execute::run_and_wait(
            &self.state,
            path,
            kernel_id,
            ids.clone(),
            self.client_name(),
            timeout,
            Some(self.on_own_cell_done(path)),
        )
        .await
        // Covers a room turning read-only between the edit and the run.
        .map_err(|e| self.refusal(e))?
        .finished;
        let nb = self.notebook(path).await?;
        let mut shown = Vec::new();
        let mut out = String::new();
        if !finished {
            out.push_str("Timed out; the cell is still running. Outputs so far:\n\n");
        }
        for (index, cell) in nb.cells.iter().enumerate() {
            if cell.id().is_some_and(|id| ids.iter().any(|i| i == id)) {
                out.push_str(&self.render_cell(index, cell, true));
                out.push('\n');
                if self.opts.images {
                    if let Cell::Code(c) = cell {
                        shown.extend(c.outputs.iter().cloned());
                    }
                }
            }
        }
        let mut blocks = images_off_runtime(shown).await;
        blocks.insert(0, ContentBlock::text(out));
        Ok((CallToolResult::success(blocks), finished))
    }

    async fn scratch(
        &self,
        kernel_id: &str,
        source: String,
        timeout: Duration,
    ) -> Result<CallToolResult, McpError> {
        let _work = self
            .state
            .restart
            .work
            .begin(Some(kernel_id))
            .ok_or_else(|| err(crate::execute::RESTARTING))?;
        self.state
            .kernels
            .wait_started(kernel_id)
            .await
            .map_err(|e| err(e.message))?;
        let kernel = self
            .state
            .kernels
            .get(kernel_id)
            .map_err(|e| err(e.message))?;
        kernel.touch();
        let cell = ganymede_nbformat::CodeCell {
            source: source.into(),
            ..Default::default()
        };
        let opts = ganymede_exec::Options {
            timeout: Some(timeout),
            allow_errors: true,
            record_timing: false,
            store_widget_state: false,
            coalesce_streams: true,
            // Scratch runs don't advance the kernel's execution count.
            store_history: false,
            ..Default::default()
        };
        // Whether the kernel took the request up: its `busy` for the
        // request (`on_busy`, which a lag doesn't lose).
        let mut handler = ScratchHandler {
            started: false,
            kernel: kernel.clone(),
            run_by: Some(self.client_name()),
            msg_id: None,
        };
        let mut cells = vec![Cell::Code(cell)];
        let r = ganymede_exec::NotebookRun::new(opts)
            .execute_cell_with(&kernel.session(), &mut cells, 0, &mut handler)
            .await;
        if let Err(ganymede_exec::Error::Kernel(_)) = &r {
            if let Some(msg_id) = handler.msg_id.as_deref() {
                kernel.finish_execution(msg_id, ganymede_api::ExecutionStatus::Error);
            }
        }
        let started = handler.started;
        let Some(Cell::Code(cell)) = cells.pop() else {
            unreachable!("one code cell went in")
        };
        let mut out = String::new();
        if let Err(e) = &r {
            out.push_str(&format!("{e}\n"));
        }
        // Stop a timed-out scratch run rather than leave the shared kernel
        // busy: its outputs go nowhere, and later runs would queue behind
        // it. Only when the kernel is running it: still queued, it waits
        // behind another run (a recorded cell that timed out, a cell a
        // person ran), which an interrupt would stop instead.
        if let Err(ganymede_exec::Error::CellTimeout { .. }) = r {
            if !started {
                out.push_str(
                    "The kernel hadn't started it: it is busy with another run, and this \
                     code runs when that finishes. Interrupt the kernel to stop that run.\n",
                );
            } else {
                match self.state.kernels.interrupt(kernel_id).await {
                    Ok(_) => out.push_str("Interrupted the kernel.\n"),
                    Err(e) => out.push_str(&format!(
                        "Interrupting the kernel failed ({}); it may still be running the code.\n",
                        e.message
                    )),
                }
            }
        }
        kernel.touch();
        out.push_str(&self.render_outputs(&cell.outputs));
        if out.is_empty() {
            out.push_str("(no output)");
        }
        let mut blocks = vec![ContentBlock::text(out)];
        if self.opts.images {
            blocks.extend(images_off_runtime(cell.outputs.clone()).await);
        }
        Ok(CallToolResult::success(blocks))
    }

    fn render(&self, nb: &Notebook, outputs: bool) -> String {
        let mut out = String::new();
        for (i, cell) in nb.cells.iter().enumerate() {
            out.push_str(&self.render_cell(i, cell, outputs));
            out.push('\n');
        }
        if out.is_empty() {
            out.push_str("(empty notebook)\n");
        }
        out
    }

    /// What [`Notebooks::read_since`] found: the changed cells as
    /// `@@cell` blocks whose head says how they changed, and an
    /// `@@deleted` line per deleted cell.
    fn render_changes(&self, nb: &Notebook, c: &marks::Changes, token: &str) -> String {
        if c.is_empty() {
            return format!("No changes by others since that read.\n@@read {token}\n");
        }
        let mut out = format!(
            "Changed by others since that read: {} added, {} edited, {} moved, {} deleted, {} ran.\n\n",
            c.added.len(),
            c.edited.len(),
            c.moved.len(),
            c.deleted.len(),
            c.ran.len()
        );
        for (index, cell) in nb.cells.iter().enumerate() {
            let Some(id) = cell.id() else { continue };
            let has = |v: &[String]| v.iter().any(|i| i == id);
            let mut how = Vec::new();
            if has(&c.added) {
                how.push("added");
            }
            if has(&c.edited) {
                how.push("edited");
            }
            if has(&c.moved) {
                how.push("moved");
            }
            if has(&c.ran) {
                how.push("ran");
            }
            if has(&c.requests) {
                how.push("request");
            }
            if !how.is_empty() {
                let by = c.by.get(id).map(|a| a.name.as_str());
                out.push_str(&self.render_cell_as(index, cell, true, Some((&how, by))));
                out.push('\n');
            }
        }
        for id in &c.deleted {
            out.push_str(&format!("@@deleted {}\n", json!({"id": id})));
        }
        out.push_str(&format!("@@read {token}\n"));
        out
    }

    fn render_cell(&self, index: usize, cell: &Cell, outputs: bool) -> String {
        self.render_cell_as(index, cell, outputs, None)
    }

    fn render_cell_as(
        &self,
        index: usize,
        cell: &Cell,
        outputs: bool,
        change: Option<(&[&str], Option<&str>)>,
    ) -> String {
        let (kind, count, source, outs) = match cell {
            Cell::Code(c) => (
                "code",
                c.execution_count,
                c.source.as_str(),
                Some(&c.outputs),
            ),
            Cell::Markdown(c) => ("markdown", None, c.source.as_str(), None),
            Cell::Raw(c) => ("raw", None, c.source.as_str(), None),
            _ => ("unknown", None, "", None),
        };
        let mut head = json!({"index": index, "id": cell.id(), "cell_type": kind});
        if let Some(n) = count {
            head["execution_count"] = json!(n);
        }
        if let Some((how, by)) = change {
            head["change"] = json!(how);
            if let Some(by) = by {
                head["by"] = json!(by);
            }
        }
        let mut s = format!("@@cell {head}\n");
        if kind == "code" {
            s.push_str(&format!("```\n{source}\n```\n"));
        } else {
            s.push_str(source);
            s.push('\n');
        }
        if let (true, Some(outs)) = (outputs, outs) {
            if !outs.is_empty() {
                s.push('\n');
                s.push_str(&self.render_outputs(outs));
            }
        }
        s
    }

    fn render_outputs(&self, outputs: &[Output]) -> String {
        render_outputs(&self.opts, outputs)
    }
}

/// The `@@output` blocks for `outputs`.
fn render_outputs(opts: &McpOptions, outputs: &[Output]) -> String {
    let mut s = String::new();
    for o in outputs {
        let v = serde_json::to_value(o).unwrap_or_default();
        let kind = v["output_type"].as_str().unwrap_or_default();
        let mut head = json!({"output_type": kind});
        let body = match kind {
            "stream" => {
                head["name"] = v["name"].clone();
                v["text"].as_str().unwrap_or_default().to_string()
            }
            "error" => {
                // The message can carry colours too, as cdp-kernel's
                // `util.inspect` of a thrown non-Error does (#614).
                let plain = |k: &str| {
                    json!(ganymede_nbformat::strip_ansi(
                        v[k].as_str().unwrap_or_default()
                    ))
                };
                head["ename"] = plain("ename");
                head["evalue"] = plain("evalue");
                let frames: Vec<String> = v["traceback"]
                    .as_array()
                    .map(|t| {
                        t.iter()
                            .filter_map(Value::as_str)
                            .map(str::to_string)
                            .collect()
                    })
                    .unwrap_or_default();
                let skip = frames.len().saturating_sub(TRACEBACK_FRAMES);
                let mut b = String::new();
                if skip > 0 {
                    b.push_str(&format!("[{skip} earlier frames]\n"));
                }
                b.push_str(&frames[skip..].join("\n"));
                b
            }
            _ => {
                if let Some(n) = v.get("execution_count").filter(|n| n.is_number()) {
                    head["execution_count"] = n.clone();
                }
                let (mime, body) = best_text(&v["data"]);
                if let Some(m) = mime {
                    head["mime"] = json!(m);
                }
                body
            }
        };
        // Kernels colour more than tracebacks (cdp-kernel's results
        // are `util.inspect` with colours on); the agent gets none of it.
        let body = ganymede_nbformat::strip_ansi(&body);
        let body = if body.chars().count() > INLINE_LIMIT {
            match spill(opts, &body) {
                Ok(p) => {
                    head["path"] = json!(p.to_string_lossy());
                    let cut: String = body.chars().take(500).collect();
                    format!(
                        "{cut}\n[{} characters; the rest is in the file]",
                        body.chars().count()
                    )
                }
                Err(_) => body.chars().take(INLINE_LIMIT).collect(),
            }
        } else {
            body
        };
        s.push_str(&format!(
            "@@output {head}\n{}\n",
            body.trim_end_matches('\n')
        ));
    }
    s
}

/// Write a long output to a file named by its sha256, in a directory
/// only this user can read (outputs may print secrets): by default
/// under the Jupyter runtime dir, not the shared temp dir. The file is
/// always written, never trusted because it exists.
fn spill(opts: &McpOptions, body: &str) -> std::io::Result<PathBuf> {
    let dir = outputs_dir(opts)?;
    let name = hex::encode(sha2::Sha256::digest(body.as_bytes()));
    let path = dir.join(format!("{name}.txt"));
    std::fs::write(&path, body)?;
    Ok(path)
}

/// The outputs directory, made readable only by this user.
fn outputs_dir(opts: &McpOptions) -> std::io::Result<PathBuf> {
    let dir = opts.outputs_dir.clone().unwrap_or_else(|| {
        ganymede_kernel_host::kernelspec::jupyter_runtime_dir().join("ganymede-mcp-outputs")
    });
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(&dir)?;
    Ok(dir)
}

/// Save a snapshot image (base64 `data`) as `name` in the private outputs
/// directory's `snapshots`, as [`spill`] does for long text.
fn save_snapshot(opts: &McpOptions, name: &str, data: &str) -> std::io::Result<PathBuf> {
    let dir = outputs_dir(opts)?.join("snapshots");
    std::fs::create_dir_all(&dir)?;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    let path = dir.join(name);
    std::fs::write(&path, bytes)?;
    Ok(path)
}

/// Markdown, then plain text, then HTML with tags stripped.
fn best_text(data: &Value) -> (Option<&'static str>, String) {
    let get = |m: &str| data.get(m).and_then(Value::as_str).map(str::to_string);
    if let Some(t) = get("text/markdown") {
        return (Some("text/markdown"), t);
    }
    if let Some(t) = get("text/plain") {
        return (Some("text/plain"), t);
    }
    if let Some(t) = get("text/html") {
        return (Some("text/html"), strip_html(&t));
    }
    let kinds: Vec<&str> = data
        .as_object()
        .map(|m| m.keys().map(String::as_str).collect())
        .unwrap_or_default();
    (None, format!("[{}]", kinds.join(", ")))
}

fn strip_html(s: &str) -> String {
    let mut out = String::new();
    let mut in_tag = false;
    for c in s.chars() {
        match c {
            '<' => in_tag = true,
            '>' => in_tag = false,
            c if !in_tag => out.push(c),
            _ => {}
        }
    }
    out.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&amp;", "&")
}

/// Whether a scratch run's request was taken up by the kernel (#340),
/// by [`ganymede_exec::Handler::on_busy`]'s rule.
struct ScratchHandler {
    started: bool,
    kernel: Arc<ganymede_api::RunningKernel>,
    run_by: Option<String>,
    msg_id: Option<String>,
}

impl ganymede_exec::NotebookHandler for ScratchHandler {
    fn on_request(&mut self, _index: usize, msg_id: &str) {
        self.msg_id = Some(msg_id.to_string());
        self.kernel
            .record_execution_start(msg_id, None, None, self.run_by.clone());
    }

    fn on_reply(
        &mut self,
        _index: usize,
        msg_id: &str,
        reply: &ganymede_kernel_host::protocol::Message,
    ) {
        self.kernel
            .finish_execution(msg_id, ganymede_api::executions::status_from_reply(reply));
    }

    fn on_busy(&mut self, _index: usize) {
        self.started = true;
    }
}

/// Notebook paths under `dir`, depth first in name order, skipping
/// checkpoints; and whether [`SEARCH_MAX_NOTEBOOKS`] or
/// [`SEARCH_MAX_DIRS`] cut the list. Hidden files stay out as the
/// contents API leaves them out. A directory reached twice, through a
/// symlink to it or to an ancestor, is listed once. `keep(path, is_dir)`
/// chooses the notebooks listed and the directories entered, before the
/// caps count them.
pub(crate) async fn notebook_paths(
    state: &AppState,
    dir: &str,
    keep: &(dyn Fn(&str, bool) -> bool + Sync),
) -> Result<(Vec<String>, bool), String> {
    let mut found = Vec::new();
    let mut dirs = vec![dir.to_string()];
    let mut visited = std::collections::HashSet::new();
    let mut listed = 0;
    while let Some(d) = dirs.pop() {
        if state.collab.is_multi_root() {
            if !d.is_empty() {
                match state.collab.canonical_disk_path(&d) {
                    Some(real) => {
                        if !visited.insert(real) {
                            continue;
                        }
                    }
                    None if d != dir => continue,
                    None => {}
                }
            }
        } else if let Some(root) = state.collab.root() {
            // Canonical paths, so every way into a directory is one.
            match std::fs::canonicalize(root.join(&d)) {
                Ok(real) => {
                    if !visited.insert(real) {
                        continue;
                    }
                }
                Err(_) if d != dir => continue,
                Err(_) => {}
            }
        }
        if listed == SEARCH_MAX_DIRS {
            return Ok((found, true));
        }
        listed += 1;
        let model = state
            .contents
            .get(
                &d,
                GetOptions {
                    content: true,
                    type_hint: Some(ContentType::Directory),
                    ..Default::default()
                },
            )
            .await;
        let items = match model {
            Ok(m) => match m.content {
                Some(Value::Array(items)) => items,
                _ => continue,
            },
            // The directory asked for must exist; one below it that
            // went away while walking is skipped.
            Err(e) if d == dir => return Err(e.to_string()),
            Err(_) => continue,
        };
        let mut subdirs = Vec::new();
        let mut entries: Vec<_> = items.iter().collect();
        entries.sort_by(|a, b| a["path"].as_str().cmp(&b["path"].as_str()));
        for item in entries {
            let path = item["path"].as_str().unwrap_or_default().to_string();
            match item["type"].as_str() {
                Some("directory") if item["name"] != ".ipynb_checkpoints" && keep(&path, true) => {
                    subdirs.push(path)
                }
                Some("notebook") if keep(&path, false) => {
                    if found.len() == SEARCH_MAX_NOTEBOOKS {
                        return Ok((found, true));
                    }
                    found.push(path);
                }
                _ => {}
            }
        }
        // Popped from the end: push in reverse for name order.
        dirs.extend(subdirs.into_iter().rev());
    }
    Ok((found, false))
}

/// A notebook for `notebooks_search` and the host API: from its room when one
/// is open, so unsaved edits count, else from disk. `None` when it
/// can't be read.
pub(crate) async fn notebook_for_search(state: &AppState, path: &str) -> Option<Notebook> {
    if let Some(nb) = state.collab.open_notebook(path).await {
        return Some(nb);
    }
    let model = state
        .contents
        .get(
            path,
            GetOptions {
                content: true,
                type_hint: Some(ContentType::Notebook),
                ..Default::default()
            },
        )
        .await
        .ok()?;
    Notebook::from_value(model.content?).ok()
}

/// What [`search_notebooks`] found.
pub(crate) struct Found {
    /// Each notebook with hits, its title and the hits shown.
    pub notebooks: Vec<(String, Option<String>, Vec<search::Hit>)>,
    /// Matching cells in all, shown or not.
    pub total: usize,
    /// Notebooks with a match.
    pub matched: usize,
    /// Notebooks searched.
    pub searched: usize,
    /// The walk stopped at [`SEARCH_MAX_NOTEBOOKS`] or [`SEARCH_MAX_DIRS`].
    pub truncated: bool,
}

/// Search the notebooks under `dir` that `keep` lets through (see
/// [`notebook_paths`]), keeping at most `limit` hits: `notebooks_search`
/// and the host API's `notebooks.search`.
pub(crate) async fn search_notebooks(
    state: &AppState,
    dir: &str,
    words: &[String],
    scope: search::Scope<'_>,
    limit: usize,
    keep: &(dyn Fn(&str, bool) -> bool + Sync),
) -> Result<Found, String> {
    let (paths, truncated) = notebook_paths(state, dir, keep).await?;
    let mut found = Found {
        notebooks: Vec::new(),
        total: 0,
        matched: 0,
        searched: 0,
        truncated,
    };
    let mut shown = 0;
    for path in &paths {
        found.searched += 1;
        let Some(nb) = notebook_for_search(state, path).await else {
            continue;
        };
        let hits = search::search(&nb, words, scope);
        if hits.is_empty() {
            continue;
        }
        found.total += hits.len();
        found.matched += 1;
        if shown >= limit {
            continue;
        }
        let hits: Vec<_> = hits.into_iter().take(limit - shown).collect();
        shown += hits.len();
        found
            .notebooks
            .push((path.clone(), search::title(&nb), hits));
    }
    Ok(found)
}

/// [`images`] on a blocking thread: drawing an SVG loads the system fonts
/// the first time and rasterizes up to 1,600 px square, which would hold
/// up the runtime's other work (under `serve --mcp`, the whole server).
async fn images_off_runtime(outputs: Vec<Output>) -> Vec<ContentBlock> {
    if outputs.is_empty() {
        return Vec::new();
    }
    tokio::task::spawn_blocking(move || images(&outputs))
        .await
        .unwrap_or_default()
}

/// The image blocks for `outputs`: raster images as they are, and an SVG
/// as a PNG when the output has no raster image of its own. An SVG that
/// can't be drawn adds nothing; the text reply still names it.
fn images(outputs: &[Output]) -> Vec<ContentBlock> {
    outputs
        .iter()
        .filter_map(|o| {
            let v = serde_json::to_value(o).unwrap_or_default();
            snapshot::image(&v["data"])
        })
        .map(|i| ContentBlock::image(i.data, i.mime))
        .collect()
}

/// An SVG mime bundle value: one string, or lines as nbformat stores them.
fn svg_source(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => Some(s.clone()),
        Value::Array(lines) => lines.iter().map(Value::as_str).collect(),
        _ => None,
    }
}

/// Bytes percent-encoded in a `ganymede://open` path: all but unreserved
/// ASCII and `/`, so a space is `%20` (never `+`) and the app's
/// `URLComponents.queryItems` reads the path back exactly.
const LINK_PATH: &percent_encoding::AsciiSet = &percent_encoding::NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'.')
    .remove(b'_')
    .remove(b'~')
    .remove(b'/');

/// The `ganymede://open?path=<path>` link that opens the notebook at
/// absolute OS path `disk` in the Mac app. `None` for a relative path or
/// one that isn't valid UTF-8.
fn app_link(disk: &Path) -> Option<String> {
    if !disk.is_absolute() {
        return None;
    }
    let path = disk.to_str()?;
    Some(format!(
        "ganymede://open?path={}",
        percent_encoding::utf8_percent_encode(path, LINK_PATH)
    ))
}

/// How the person's app can reach the server a call came in on.
#[derive(Debug, PartialEq, Eq)]
enum Reach {
    /// By this URL (`scheme://host[:port]/base_url`), as the caller used it.
    Server(String),
    /// The caller is on the server's own machine, so the Mac app there
    /// opens a path on disk.
    Local,
    /// No address the app could use: no link.
    Nowhere,
}

/// Where a caller reached the server: `https`, the `Host` it sent and the
/// server's `base_url`, e.g. `http://mac-mini.local:8888/`.
///
/// - A non-loopback peer gets [`Reach::Server`] when `Host` is a valid,
///   non-loopback `host[:port]`, else [`Reach::Nowhere`]: the app
///   elsewhere can't use a loopback name, and a refused `Host` is never
///   turned into a disk path on another machine.
/// - A loopback peer that is `proxied` (a trusted reverse proxy or
///   `tailscale serve`, where the real client is elsewhere) is treated
///   alike, from `Host`.
/// - Any other loopback or unknown peer is [`Reach::Local`] when `Host` is
///   absent or loopback, else [`Reach::Nowhere`].
///
/// The link only goes back to the caller that sent the `Host`, so a forged
/// one can't send it anywhere else; the syntax check just keeps userinfo,
/// paths and the like out of the URL.
fn reach(
    peer: Option<std::net::IpAddr>,
    host: Option<&str>,
    https: bool,
    proxied: bool,
    base_url: &str,
) -> Reach {
    let loopback_peer = peer.is_none_or(|p| p.to_canonical().is_loopback());
    if loopback_peer && !proxied {
        return match host {
            None => Reach::Local,
            Some(h) if is_loopback_host(h) => Reach::Local,
            Some(_) => Reach::Nowhere,
        };
    }
    let Some(host) = host.and_then(reachable_host) else {
        return Reach::Nowhere;
    };
    let scheme = if https { "https" } else { "http" };
    let base = base_url.trim_start_matches('/');
    Reach::Server(format!("{scheme}://{host}/{base}"))
}

/// Where the app of the caller that sent the HTTP request `parts` can
/// reach this server, for a server with these settings ([`reach`]).
///
/// A caller [`crate::connections::is_remote`] counts as remote, an
/// unknown peer included, never gets [`Reach::Local`] (#1152).
fn caller_reach(
    parts: &axum::http::request::Parts,
    trust: bool,
    tailnet_allow: &[String],
    base_url: &str,
) -> Reach {
    let peer = parts
        .extensions
        .get::<axum::extract::ConnectInfo<std::net::SocketAddr>>()
        .map(|axum::extract::ConnectInfo(p)| p.ip());
    let host = parts
        .headers
        .get(axum::http::header::HOST)
        .and_then(|v| v.to_str().ok());
    // `tailscale serve` is HTTPS from loopback with an identity the
    // server accepts; a reverse proxy is believed only with
    // `trust_xheaders`, by the scheme it forwards or by an
    // `X-Forwarded-For` whose client is elsewhere: the rule the
    // remote-connections count uses too.
    let tailnet = crate::tailscale::allowed_login(tailnet_allow, &parts.headers, &parts.extensions);
    let proxied = trust
        && (["x-scheme", "x-forwarded-proto"]
            .iter()
            .any(|h| parts.headers.contains_key(*h))
            || crate::connections::forwarded_from_elsewhere(&parts.headers));
    let remote = crate::connections::request_is_remote(&parts.extensions, &parts.headers, trust);
    local_only_when_not_remote(
        reach(
            peer,
            host,
            crate::auth::forwarded_https(trust, &parts.headers) || tailnet,
            proxied || tailnet,
            base_url,
        ),
        remote,
    )
}

/// `reach` for a caller that [`crate::connections::is_remote`] counts as
/// remote is never [`Reach::Local`]: the path link would name a file on
/// this machine for an app on another one. Such a caller with no usable
/// server address gets no link (#1152).
fn local_only_when_not_remote(reach: Reach, remote: bool) -> Reach {
    match reach {
        Reach::Local if remote => Reach::Nowhere,
        other => other,
    }
}

/// Whether `host` (`host[:port]`) names this machine: `localhost` and
/// its subdomains, `127.0.0.0/8`, `[::1]`.
fn is_loopback_host(host: &str) -> bool {
    use std::net::{Ipv4Addr, Ipv6Addr};
    let name = if let Some(rest) = host.strip_prefix('[') {
        let Some((v6, _)) = rest.split_once(']') else {
            return false;
        };
        return v6
            .parse::<Ipv6Addr>()
            .is_ok_and(|ip| ip.to_canonical().is_loopback());
    } else {
        host.split_once(':').map_or(host, |(n, _)| n)
    };
    let bare = name.trim_end_matches('.').to_ascii_lowercase();
    bare == "localhost"
        || bare.ends_with(".localhost")
        || bare.parse::<Ipv4Addr>().is_ok_and(|ip| ip.is_loopback())
}

/// `host` when it is `name`, `IPv4` or `[IPv6]`, optionally with `:port`,
/// and names no loopback or unspecified address.
fn reachable_host(host: &str) -> Option<&str> {
    use std::net::{Ipv4Addr, Ipv6Addr};
    let port = if let Some(rest) = host.strip_prefix('[') {
        let (v6, rest) = rest.split_once(']')?;
        let ip = v6.parse::<Ipv6Addr>().ok()?.to_canonical();
        if ip.is_loopback() || ip.is_unspecified() {
            return None;
        }
        let port = match rest {
            "" => None,
            _ => Some(rest.strip_prefix(':')?),
        };
        port
    } else {
        let (name, port) = match host.split_once(':') {
            Some((n, p)) => (n, Some(p)),
            None => (host, None),
        };
        let bare = name.trim_end_matches('.').to_ascii_lowercase();
        let chars_ok = bare
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'));
        if bare.is_empty() || !chars_ok || bare == "localhost" || bare.ends_with(".localhost") {
            return None;
        }
        // Digits and dots must be a dotted quad: `127.1` is not spelled
        // out, so it is not trusted to be what it looks like.
        if bare.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
            let ip: Ipv4Addr = bare.parse().ok()?;
            if ip.is_loopback() || ip.is_unspecified() {
                return None;
            }
        }
        port
    };
    match port {
        None => Some(host),
        Some(p) if !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) => {
            p.parse::<u16>().ok().filter(|n| *n != 0).map(|_| host)
        }
        Some(_) => None,
    }
}

/// The `ganymede://open?server=<url>&notebook=<path>` link that opens the
/// notebook at API `path` on the server at `server` in an app connected
/// to it. The item is `notebook`, not `path`: apps released before this
/// link read `path` as a file in their own open folder, and without it
/// they refuse the link instead of opening a local file of that name.
/// Both values are percent-encoded with [`LINK_PATH`], so
/// `URLComponents.queryItems` (or any query parser) reads them back.
fn server_link(server: &str, path: &str) -> String {
    use percent_encoding::utf8_percent_encode as enc;
    format!(
        "ganymede://open?server={}&notebook={}",
        enc(server, LINK_PATH),
        enc(path.trim_start_matches('/'), LINK_PATH)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_link_encodes_a_plain_path() {
        assert_eq!(
            app_link(Path::new("/Users/a/work/j-1_v.2~x.ipynb")).as_deref(),
            Some("ganymede://open?path=/Users/a/work/j-1_v.2~x.ipynb")
        );
    }

    #[test]
    fn app_link_encodes_spaces_as_percent_20() {
        assert_eq!(
            app_link(Path::new("/Users/a/My Notes/a b.ipynb")).as_deref(),
            Some("ganymede://open?path=/Users/a/My%20Notes/a%20b.ipynb")
        );
    }

    #[test]
    fn app_link_encodes_query_delimiters() {
        assert_eq!(
            app_link(Path::new("/a/+&#%?=.ipynb")).as_deref(),
            Some("ganymede://open?path=/a/%2B%26%23%25%3F%3D.ipynb")
        );
    }

    #[test]
    fn app_link_encodes_non_ascii_as_utf8_bytes() {
        assert_eq!(
            app_link(Path::new("/Users/a/Résumé ü.ipynb")).as_deref(),
            Some("ganymede://open?path=/Users/a/R%C3%A9sum%C3%A9%20%C3%BC.ipynb")
        );
    }

    fn ip(s: &str) -> Option<std::net::IpAddr> {
        Some(s.parse().unwrap())
    }

    #[test]
    fn reach_case_table() {
        let srv = |s: &str| Reach::Server(s.into());
        // A non-loopback peer: the scheme, Host and base_url it used.
        assert_eq!(
            reach(
                ip("192.168.1.9"),
                Some("mini.local:8888"),
                false,
                false,
                "/"
            ),
            srv("http://mini.local:8888/")
        );
        assert_eq!(
            reach(
                ip("100.64.0.2"),
                Some("mini.tailnet.ts.net"),
                true,
                false,
                "/"
            ),
            srv("https://mini.tailnet.ts.net/")
        );
        assert_eq!(
            reach(ip("fd00::2"), Some("10.0.0.5:80"), false, false, "/"),
            srv("http://10.0.0.5:80/")
        );
        // A base_url prefix is kept, once.
        assert_eq!(
            reach(ip("10.0.0.2"), Some("h:1"), false, false, "/jupyter/"),
            srv("http://h:1/jupyter/")
        );
        // IPv6 literal Host, with brackets and a port.
        assert_eq!(
            reach(ip("10.0.0.2"), Some("[fd00::5]:8888"), false, false, "/"),
            srv("http://[fd00::5]:8888/")
        );
        // A remote peer whose Host is refused gets no link at all, not a
        // disk path of the server's machine.
        for host in [None, Some("localhost:8888"), Some("127.0.0.1"), Some("a/b")] {
            assert_eq!(
                reach(ip("10.0.0.2"), host, false, false, "/"),
                Reach::Nowhere,
                "{host:?}"
            );
        }
        // A loopback peer (v4, v6, v4-mapped) that is not proxied keeps the
        // local link with an absent or loopback Host, and none otherwise.
        for peer in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            for host in [
                None,
                Some("localhost:8888"),
                Some("[::1]:1"),
                Some("127.0.0.2"),
            ] {
                assert_eq!(reach(ip(peer), host, false, false, "/"), Reach::Local);
            }
            assert_eq!(
                reach(ip(peer), Some("mini.local"), false, false, "/"),
                Reach::Nowhere,
                "{peer}"
            );
        }
        // An unknown peer (no connection info) is local the same way.
        assert_eq!(reach(None, None, false, false, "/"), Reach::Local);
        assert_eq!(
            reach(None, Some("mini.local"), false, false, "/"),
            Reach::Nowhere
        );
        // A proxied loopback peer: the server link from Host, never local.
        assert_eq!(
            reach(ip("127.0.0.1"), Some("mini.local"), true, true, "/"),
            srv("https://mini.local/")
        );
        assert_eq!(
            reach(ip("::1"), Some("localhost:8888"), false, true, "/"),
            Reach::Nowhere
        );
        assert_eq!(
            reach(ip("127.0.0.1"), None, false, true, "/"),
            Reach::Nowhere
        );
    }

    /// The request parts of an HTTP call from `peer` with `headers`.
    fn parts(peer: &str, headers: &[(&str, &str)]) -> axum::http::request::Parts {
        let mut req = axum::http::Request::builder().uri("/mcp");
        for (k, v) in headers {
            req = req.header(*k, *v);
        }
        let (mut parts, ()) = req.body(()).unwrap().into_parts();
        let peer: std::net::SocketAddr = peer.parse().unwrap();
        parts.extensions.insert(axum::extract::ConnectInfo(peer));
        parts
    }

    #[test]
    fn a_caller_the_connection_count_calls_remote_never_gets_the_local_link() {
        let allow = ["me@example.com".to_string()];
        let lo = "127.0.0.1:50000";
        let xff = ("x-forwarded-for", "203.0.113.5");
        // (trust_xheaders, headers, expected)
        let cases = [
            // Plain local caller: the local link.
            (true, vec![("host", "localhost:8888")], Reach::Local),
            // A loopback X-Forwarded-For first hop is still local.
            (
                true,
                vec![("host", "localhost:8888"), ("x-forwarded-for", "127.0.0.1")],
                Reach::Local,
            ),
            // A trusted proxy for a client elsewhere, loopback or no Host:
            // no link, never the local path.
            (true, vec![("host", "localhost:8888"), xff], Reach::Nowhere),
            (true, vec![xff], Reach::Nowhere),
            // Untrusted, the header is ignored: local.
            (false, vec![("host", "localhost:8888"), xff], Reach::Local),
            // A tailnet login the server doesn't allow, loopback Host.
            (
                true,
                vec![
                    ("host", "localhost:8888"),
                    ("tailscale-user-login", "other@example.com"),
                ],
                Reach::Nowhere,
            ),
        ];
        for (trust, headers, want) in cases {
            assert_eq!(
                caller_reach(&parts(lo, &headers), trust, &allow, "/"),
                want,
                "{trust} {headers:?}"
            );
        }
        // A trusted X-Forwarded-For with a usable Host: the server link.
        assert_eq!(
            caller_reach(
                &parts(lo, &[("host", "nb.example.com"), xff]),
                true,
                &allow,
                "/"
            ),
            Reach::Server("http://nb.example.com/".into())
        );
    }

    #[test]
    fn a_remote_caller_never_gets_the_local_link() {
        let srv = || Reach::Server("http://h/".into());
        assert_eq!(
            local_only_when_not_remote(Reach::Local, true),
            Reach::Nowhere
        );
        assert_eq!(
            local_only_when_not_remote(Reach::Local, false),
            Reach::Local
        );
        for remote in [false, true] {
            assert_eq!(local_only_when_not_remote(srv(), remote), srv());
            assert_eq!(
                local_only_when_not_remote(Reach::Nowhere, remote),
                Reach::Nowhere
            );
        }
    }

    #[test]
    fn is_loopback_host_spellings() {
        for h in [
            "localhost",
            "LOCALHOST:80",
            "localhost.",
            "a.localhost",
            "127.0.0.1",
            "127.9.9.9:1",
            "[::1]",
            "[::1]:8888",
            "[::ffff:127.0.0.1]",
        ] {
            assert!(is_loopback_host(h), "{h}");
        }
        for h in ["mini.local", "10.0.0.1", "[fd00::1]", "[::1", "", "127.1"] {
            assert!(!is_loopback_host(h), "{h}");
        }
    }

    #[test]
    fn reachable_host_refuses_what_is_not_a_reachable_host_and_port() {
        for ok in [
            "mini.local",
            "Mini.Local:8888",
            "10.0.0.5",
            "[fd00::1]",
            "[fd00::1]:80",
            "a_b-c.d:65535",
            "mini.local.",
        ] {
            assert_eq!(reachable_host(ok), Some(ok), "{ok}");
        }
        for bad in [
            "",
            ":8888",
            "mini.local:",
            "mini.local:0",
            "mini.local:65536",
            "mini.local:80:80",
            "mini.local:http",
            "user@mini.local",
            "user:pw@mini.local:80",
            "mini.local/x",
            "mini.local?x",
            "mini.local#x",
            "mini local",
            "mini.local\\x",
            "ex%61mple.com",
            "[fd00::1",
            "[fd00::1]x",
            "[fd00::1]:",
            "[nope]",
            "fd00::1",
            // Loopback and unspecified, by every spelling this accepts.
            "localhost",
            "LOCALHOST:8888",
            "localhost.",
            "app.localhost",
            "127.0.0.1",
            "127.1.2.3:80",
            "0.0.0.0",
            "[::1]",
            "[::1]:8888",
            "[::]",
            "[::ffff:127.0.0.1]",
            // Digits and dots that aren't a dotted quad.
            "2130706433",
            "127.1",
            "1.2.3",
        ] {
            assert_eq!(reachable_host(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn server_link_round_trips_through_a_query_parser() {
        let server = "http://mini.local:8888/a b/?x=1&y=2#f+%";
        let path = "/dir/My Notes/a&b=c+d#e?f%g Résumé.ipynb";
        let link = server_link(server, path);
        assert!(link.starts_with("ganymede://open?server="), "{link}");
        // One `&` between the two values and none inside them.
        let query = link.strip_prefix("ganymede://open?").unwrap();
        assert_eq!(query.matches('&').count(), 1, "{link}");
        assert!(!query.contains(['#', '+', ' ']), "{link}");
        let got: std::collections::HashMap<_, _> = form_urlencoded::parse(query.as_bytes())
            .into_owned()
            .collect();
        assert_eq!(got["server"], server);
        // The API path is relative to the root: no leading slash.
        assert_eq!(got["notebook"], path.trim_start_matches('/'));
        assert!(!got.contains_key("path"), "{link}");
        assert_eq!(
            server_link("http://h:1/", "j.ipynb"),
            "ganymede://open?server=http%3A//h%3A1/&notebook=j.ipynb"
        );
    }

    #[test]
    fn app_link_needs_an_absolute_path() {
        assert_eq!(app_link(Path::new("work/a.ipynb")), None);
        assert_eq!(app_link(Path::new("a.ipynb")), None);
    }

    /// A recorded step written bare goes in a ```text fence, so its
    /// `# comment` lines can't render as headings (#930).
    #[test]
    fn a_bare_recorded_step_is_fenced() {
        let src = "# install the packages\nnpm install jsdom canvas\n# -> no prebuilt binary\n";
        assert_eq!(
            fence_recorded(src),
            "```text\n# install the packages\nnpm install jsdom canvas\n# -> no prebuilt binary\n```\n"
        );
        // The fence outlasts any backtick run inside.
        assert_eq!(
            fence_recorded("echo ````x````"),
            "`````text\necho ````x````\n`````\n"
        );
    }

    /// A recorded step with a fenced block of its own, and an empty one,
    /// are kept as they are.
    #[test]
    fn a_fenced_recorded_step_is_kept() {
        for src in [
            "Ran in the shell.\n\n```sh\n$ ls\n```\n",
            "Wrote a file:\n\n   ~~~text\n# not a heading\n   ~~~\n",
            "",
            "  \n",
        ] {
            assert!(
                matches!(fence_recorded(src), Cow::Borrowed(s) if s == src),
                "{src:?}"
            );
        }
        // Indented four spaces, it's an indented code block, not a fence.
        assert!(matches!(fence_recorded("    ```\n# x\n"), Cow::Owned(_)));
    }

    /// A run is clean when the code cells with code have counts 1, 2, 3 in
    /// order and none has an error output (#898).
    #[test]
    fn a_run_is_clean_only_with_counts_from_one_in_order() {
        let nb = |cells: &[(&str, Option<u64>, bool)]| {
            let cells: Vec<Value> = cells
                .iter()
                .map(|(src, count, error)| {
                    let outputs = if *error {
                        json!([{"output_type": "error", "ename": "E", "evalue": "", "traceback": []}])
                    } else {
                        json!([])
                    };
                    json!({"cell_type": "code", "id": src, "execution_count": count,
                           "metadata": {}, "outputs": outputs, "source": src})
                })
                .collect();
            let mut v = json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
            // A Markdown cell and an empty cell are no part of the run.
            v["cells"].as_array_mut().unwrap().insert(
                0,
                json!({"cell_type": "markdown", "id": "m", "metadata": {}, "source": "x"}),
            );
            Notebook::from_value(v).unwrap()
        };
        assert!(ran_clean(&nb(&[
            ("a", Some(1), false),
            ("b", Some(2), false)
        ])));
        assert!(ran_clean(&nb(&[])), "nothing to run");
        assert!(ran_clean(&nb(&[("a", Some(1), false), ("", None, false)])));
        // Work on the fresh kernel before the first cell.
        assert!(!ran_clean(&nb(&[
            ("a", Some(2), false),
            ("b", Some(3), false)
        ])));
        // A restart, an extra run, a skipped cell with an old count.
        assert!(!ran_clean(&nb(&[
            ("a", Some(1), false),
            ("b", Some(1), false)
        ])));
        assert!(!ran_clean(&nb(&[
            ("a", Some(1), false),
            ("b", Some(3), false)
        ])));
        assert!(!ran_clean(&nb(&[
            ("a", Some(1), false),
            ("b", None, false)
        ])));
        // An error output, whatever the counts.
        assert!(!ran_clean(&nb(&[
            ("a", Some(1), false),
            ("b", Some(2), true)
        ])));
    }

    /// A clean run stamps the notebook only while it is as the run left it:
    /// an edit between the judgment and the stamp leaves none, and takes an
    /// older stamp off (#898).
    #[test]
    fn the_stamp_is_written_only_if_nothing_changed_since_the_run() {
        let nb = Notebook::from_str(
            r#"{"cells":[
              {"cell_type":"code","id":"a","execution_count":1,"metadata":{},"outputs":[],"source":"x"},
              {"cell_type":"code","id":"b","execution_count":2,"metadata":{},"outputs":[],"source":"y"}],
              "metadata":{},"nbformat":4,"nbformat_minor":5}"#,
        )
        .unwrap();
        let judged = || {
            let nb = Notebook::from_str(&nb.to_file_string()).unwrap();
            (run_layout(&nb, true), "fake".to_string())
        };
        let stamp_of = |room: &Room| {
            let roots = Roots::get(room.doc());
            let txn = ganymede_documents::yrs::Transact::transact(room.doc());
            schema::clean_run(&txn, &roots)
        };

        // Unchanged: stamped.
        let mut room = Room::notebook_room(&nb, "n.ipynb");
        clean_run_edit(&mut room, Some(judged()), "agent");
        let s = stamp_of(&room).expect("stamped");
        assert_eq!(
            (s["by"].as_str(), s["kernel"].as_str()),
            (Some("agent"), Some("fake"))
        );

        // Each change since the judgment: no stamp, and the old one goes.
        type Change = fn(&mut ganymede_documents::yrs::TransactionMut, &Roots);
        let changes: [(&str, Change); 3] = [
            ("source", |txn, roots| {
                let cell = schema::find_cell(txn, roots, "a").unwrap();
                let Some(Out::YText(t)) = cell.get(txn, "source") else {
                    panic!()
                };
                ganymede_documents::yrs::Text::insert(&t, txn, 0, "# ");
            }),
            ("count", |txn, roots| {
                let cell = schema::find_cell(txn, roots, "b").unwrap();
                cell.insert(txn, "execution_count", 9);
            }),
            ("delete", |txn, roots| {
                roots.cells.remove(txn, 0);
            }),
        ];
        for (name, change) in changes {
            let mut room = Room::notebook_room(&nb, "n.ipynb");
            room.edit(|txn, roots| schema::set_clean_run(txn, roots, Some(json!({"at": "old"}))));
            // The judgment, then the change, then the stamp.
            let run = judged();
            room.edit(change);
            // The room cleared the old stamp for the change already for
            // `source`, `count` and `delete`; put it back to see the
            // re-check remove it.
            room.edit(|txn, roots| schema::set_clean_run(txn, roots, Some(json!({"at": "old"}))));
            clean_run_edit(&mut room, Some(run), "agent");
            assert_eq!(stamp_of(&room), None, "{name}");
        }
    }

    /// The byline's format, as chrono wrote it before the port to jiff,
    /// and in the zone's own day, not UTC's.
    #[test]
    fn bylines_are_the_local_date() {
        let at = |s: &str, hours: i8| {
            s.parse::<jiff::Timestamp>()
                .unwrap()
                .to_zoned_datetime(jiff::tz::offset(hours).to_time_zone())
        };
        assert_eq!(local_date(&at("2026-01-02T12:00:00Z", 0)), "2 January 2026");
        assert_eq!(
            local_date(&at("2026-11-17T12:00:00Z", 0)),
            "17 November 2026"
        );
        assert_eq!(local_date(&at("2026-03-09T12:00:00Z", 0)), "9 March 2026");
        assert_eq!(
            local_date(&at("2026-12-31T12:00:00Z", 0)),
            "31 December 2026"
        );
        // 03:04 UTC on the 2nd is still the 1st five hours west.
        assert_eq!(
            local_date(&at("2026-01-02T03:04:05Z", -5)),
            "1 January 2026"
        );
        assert_eq!(local_date(&at("2026-01-01T23:04:05Z", 5)), "2 January 2026");
    }

    #[test]
    fn paths_from_a_connections_directory() {
        let d = Some("Users/me/proj");
        assert_eq!(resolve_from(d, "a.ipynb"), "Users/me/proj/a.ipynb");
        assert_eq!(
            resolve_from(d, "./x/../b.ipynb"),
            "Users/me/proj/x/../b.ipynb"
        );
        assert_eq!(resolve_from(d, "/tmp/a.ipynb"), "tmp/a.ipynb");
        assert_eq!(resolve_from(d, ""), "Users/me/proj");
        assert_eq!(resolve_from(None, "/a/b.ipynb"), "a/b.ipynb");
        assert_eq!(show_from(d, "Users/me/proj/x/a.ipynb"), "x/a.ipynb");
        assert_eq!(show_from(d, "Users/me/proj"), "/Users/me/proj");
        assert_eq!(
            show_from(d, "Users/me/project/a.ipynb"),
            "/Users/me/project/a.ipynb"
        );
        assert_eq!(show_from(None, "a.ipynb"), "a.ipynb");
        // What it shows, it reads back.
        for p in ["Users/me/proj/x/a.ipynb", "tmp/a.ipynb", "Users/me/proj"] {
            assert_eq!(resolve_from(d, &show_from(d, p)), p);
        }
    }

    #[test]
    fn a_connections_directory_stays_under_the_root() {
        for ok in ["Users/me/proj", "/Users/me/proj/", "a..b/c", "", "."] {
            assert!(valid_dir(ok), "{ok}");
        }
        for bad in ["..", "../x", "Users/../..", "a/..", "a\\b", "C:\\Users"] {
            assert!(!valid_dir(bad), "{bad}");
        }
    }

    #[test]
    fn client_key_isolates_principal_explicit_id_and_client_info() {
        let a1 = Implementation::new("alpha", "1.0");
        let a2 = Implementation::new("alpha", "2.0");
        let b1 = Implementation::new("beta", "1.0");
        let blank = Implementation::new("   ", "1.0");

        // Same principal + clientInfo -> same key.
        assert_eq!(
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&a1)),
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&a1)),
        );
        // Different principals -> distinct keys even with identical explicit id or clientInfo.
        let principals = [
            AuthPrincipal::McpToken,
            AuthPrincipal::ServerToken,
            AuthPrincipal::Cookie([1u8; 32]),
            AuthPrincipal::Cookie([2u8; 32]),
            AuthPrincipal::Anonymous,
        ];
        for (i, p1) in principals.iter().enumerate() {
            for p2 in &principals[i + 1..] {
                assert_ne!(
                    ClientKey::derive(p1, Some("shared"), Some(&a1)),
                    ClientKey::derive(p2, Some("shared"), Some(&a1)),
                );
                assert_ne!(
                    ClientKey::derive(p1, None, Some(&a1)),
                    ClientKey::derive(p2, None, Some(&a1)),
                );
            }
        }
        // Distinct clientInfo name or version -> distinct keys.
        assert_ne!(
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&a1)),
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&b1)),
        );
        assert_ne!(
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&a1)),
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&a2)),
        );
        // Distinct explicit ids -> distinct keys even with identical clientInfo.
        assert_ne!(
            ClientKey::derive(&AuthPrincipal::ServerToken, Some("w1"), Some(&a1)),
            ClientKey::derive(&AuthPrincipal::ServerToken, Some("w2"), Some(&a1)),
        );
        // Explicit id stays stable whether or not clientInfo is repeated.
        assert_eq!(
            ClientKey::derive(&AuthPrincipal::ServerToken, Some("w1"), Some(&a1)),
            ClientKey::derive(&AuthPrincipal::ServerToken, Some("w1"), None),
        );
        // Blank clientInfo name falls back to the default key.
        assert_eq!(
            ClientKey::derive(&AuthPrincipal::ServerToken, None, Some(&blank)),
            ClientKey::derive(&AuthPrincipal::ServerToken, None, None),
        );
    }

    #[test]
    fn clients_store_evicts_expired_and_lru_preferring_empty() {
        let ttl = Duration::from_secs(60);
        let mut store = Clients::new(2, ttl);
        let t0 = tokio::time::Instant::now();
        let k1 = ClientKey::derive(&AuthPrincipal::ServerToken, Some("c1"), None);
        let k2 = ClientKey::derive(&AuthPrincipal::ServerToken, Some("c2"), None);
        let k3 = ClientKey::derive(&AuthPrincipal::ServerToken, Some("c3"), None);

        // c1 holds an active open notebook; c2 is empty (e.g. a probe).
        let (s1, evicted) = store.get_or_create(k1, t0);
        assert!(evicted.is_empty());
        *s1.current.lock().unwrap() = Some("a.ipynb".into());

        let (s2, evicted) = store.get_or_create(k2, t0 + Duration::from_secs(1));
        assert!(evicted.is_empty());
        assert!(s2.is_idle_empty());

        // Even though c1 is older than c2, c3 prefers evicting empty c2 over active c1.
        let (s3, evicted) = store.get_or_create(k3, t0 + Duration::from_secs(2));
        assert_eq!(evicted.len(), 1);
        assert!(Arc::ptr_eq(&evicted[0], &s2));
        *s3.current.lock().unwrap() = Some("c.ipynb".into());

        // c1 is still alive; touching it refreshes its recency.
        let (touched, expired) = store.touch_existing(k1, t0 + Duration::from_secs(3));
        assert!(expired.is_none());
        assert!(Arc::ptr_eq(&touched.unwrap(), &s1));

        // Now both c1 and c3 are active; inserting c2 again evicts LRU (c3).
        let (s2_new, evicted) = store.get_or_create(k2, t0 + Duration::from_secs(4));
        assert_eq!(evicted.len(), 1);
        assert!(Arc::ptr_eq(&evicted[0], &s3));
        assert!(!Arc::ptr_eq(&s2_new, &s2));

        // Advancing past TTL expires remaining entries on sweep or lookup.
        let (s1_fresh, evicted) = store.get_or_create(k1, t0 + Duration::from_secs(100));
        assert!(!Arc::ptr_eq(&s1_fresh, &s1));
        assert!(evicted.iter().any(|e| Arc::ptr_eq(e, &s1)));
        assert!(s1_fresh.current.lock().unwrap().is_none());

        let swept = store.sweep_expired(t0 + Duration::from_secs(200));
        assert_eq!(swept.len(), 2);
        assert!(swept.iter().any(|e| Arc::ptr_eq(e, &s1_fresh)));
        assert!(swept.iter().any(|e| Arc::ptr_eq(e, &s2_new)));
        assert!(store.entries.is_empty());
    }

    #[test]
    fn outputs_reach_the_agent_without_ansi_colours() {
        let outputs: Vec<Output> = serde_json::from_value(json!([
            {"output_type": "stream", "name": "stdout", "text": "\u{1b}[1mbold\u{1b}[22m\n"},
            {"output_type": "execute_result", "execution_count": 1, "metadata": {},
             "data": {"text/plain": "[ \u{1b}[32m'day'\u{1b}[39m, \u{1b}[33m3\u{1b}[39m ]"}},
            {"output_type": "error", "ename": "Uncaught", "traceback": [],
             "evalue": "{ code: \u{1b}[33m1\u{1b}[39m }"},
        ]))
        .unwrap();
        let s = render_outputs(&McpOptions::default(), &outputs);
        assert!(!s.contains('\u{1b}'), "{s}");
        assert!(s.contains("bold\n"), "{s}");
        assert!(s.contains("[ 'day', 3 ]"), "{s}");
        assert!(s.contains(r#""evalue":"{ code: 1 }""#), "{s}");
    }

    #[test]
    fn text_helpers() {
        assert_eq!(strip_html("<b>a &amp; b</b><br/>c"), "a & bc");
        let (m, t) = best_text(&json!({"text/html": "<p>x</p>", "text/plain": "y"}));
        assert_eq!((m, t.as_str()), (Some("text/plain"), "y"));
    }

    #[cfg(feature = "svg")]
    #[test]
    fn svg_outputs_go_to_the_agent_as_png() {
        let output = |data: Value| -> Output {
            serde_json::from_value(json!({
                "output_type": "display_data", "metadata": {}, "data": data
            }))
            .unwrap()
        };
        let svg = [
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\">\n",
            "<rect width=\"40\" height=\"20\" fill=\"red\"/></svg>",
        ];
        // Lines, as nbformat stores them; and with a PNG of its own, the
        // output's PNG goes instead.
        let png = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG");
        let outputs = [
            output(json!({"image/svg+xml": svg, "text/plain": "<Figure>"})),
            output(json!({"image/svg+xml": svg.concat(), "image/png": png})),
            output(json!({"image/svg+xml": "<svg", "text/plain": "broken"})),
        ];
        let blocks = images(&outputs);
        assert_eq!(blocks.len(), 2, "{blocks:?}");
        let image = |b: &ContentBlock| {
            let v = serde_json::to_value(b).unwrap();
            (
                v["mimeType"].as_str().unwrap().to_string(),
                v["data"].as_str().unwrap().to_string(),
            )
        };
        let (mime, data) = image(&blocks[0]);
        assert_eq!(mime, "image/png");
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(data)
            .unwrap();
        assert_eq!(&bytes[..4], b"\x89PNG");
        assert!(bytes.len() > 8, "a whole PNG, not the second output's");
        assert_eq!(image(&blocks[1]), ("image/png".to_string(), png));
    }

    /// Scratch runs and "run all" are refused while a restart is being
    /// decided, "run all" before it restarts the kernel.
    #[tokio::test]
    async fn runs_are_refused_while_a_restart_holds_them() {
        use crate::restart::testing;
        let dir = tempfile::tempdir().unwrap();
        let fake = testing::Fake::new(dir.path());
        testing::notebook(dir.path(), "nb.ipynb", "echo");
        let tools = Notebooks::new(
            fake.state.clone(),
            Arc::new(McpOptions {
                read_only: false,
                no_execute: false,
                images: false,
                not_joined: None,
                outputs_dir: None,
            }),
            Default::default(),
        );
        let run_all = || {
            let args = serde_json::from_value(serde_json::json!({"path": "nb.ipynb"})).unwrap();
            tools.notebook_run_all(Parameters(args))
        };
        run_all().await.unwrap();
        let kernel = fake.state.kernels.list()[0].id.clone();
        let launched = || fake.kernels.launched.load(Ordering::SeqCst);
        let before = launched();

        let hold = fake.state.restart.work.hold();
        let refused = |e: McpError| assert!(e.message.contains("restarting"), "{e:?}");
        refused(run_all().await.unwrap_err());
        assert_eq!(launched(), before, "the kernel was restarted");
        let timeout = Duration::from_secs(5);
        refused(
            tools
                .scratch(&kernel, "echo".into(), timeout)
                .await
                .unwrap_err(),
        );
        drop(hold);
        tools
            .scratch(&kernel, "echo".into(), timeout)
            .await
            .unwrap();
    }
}
