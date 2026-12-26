//! Another Ganymede server mounted into this one: a connected machine
//! (ganymede-ui#697). The embedding app adds a machine by id, URL and
//! optional token; the server then forwards an allowlist of routes below
//! `/machines/{id}/` to it, HTTP and websocket ([`route`]), so a page that
//! only talks to its own origin can work on that machine's files, rooms and
//! kernels.
//!
//! This module is the framework-free part: the registry, the path rules,
//! what is stripped from a request and a response, and the two ways of
//! reaching the machine ([`Machine::forward`], [`Machine::connect`]).
//! `ganymede-server`'s `mount` module checks who may use the mount and
//! joins these to its router.
//!
//! The machine's credential lives here and is added to each forwarded
//! request: a token, or a password the mount logs in with itself, the way
//! a browser does at a stock `jupyter_server`'s `/login` (#1094). The
//! page's own credentials, the local token, cookie, `Origin` and so on,
//! never leave: see [`sanitize_request`].

use bytes::Bytes;
use futures::{SinkExt, StreamExt};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use reqwest::Method;
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::watch;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::Message as WsMessage;

/// Sent on every forwarded request, so a machine with `[tailscale] allow`
/// takes it for a program on an allowed device rather than a web page. The
/// page's own value is dropped first.
pub const CLIENT_HEADER: (&str, &str) = ("Ganymede-Client", "ganymede-mount");

/// Longest machine id, and what it is made of: `[A-Za-z0-9_-]`.
const MAX_ID: usize = 64;

// ----- paths --------------------------------------------------------------------

/// What an allowed path is, for the sandbox policy the server sets on
/// its response.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// `nbconvert/html/...`: a published page, which may download.
    Page,
    /// `files/...`: a file, which may download only when the machine's own
    /// response carried the published-page policy (`sandbox allow-scripts
    /// allow-downloads`).
    Files,
    /// Everything else.
    Other,
}

/// Why a path is not forwarded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refused {
    /// Not a plain path: `..`, an encoded or raw slash or backslash, a NUL,
    /// an empty segment, bad percent-encoding.
    Malformed,
    /// A plain path, but not on the allowlist.
    NotAllowed,
}

/// `s` with its `%XX` escapes decoded, or None when one is malformed or the
/// result is not UTF-8.
fn percent_decode(s: &str) -> Option<String> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' {
            let hex = b.get(i + 1..i + 3)?;
            let hex = std::str::from_utf8(hex).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// Checks `rest`, the request path after `/machines/{id}/` exactly as it was
/// sent (still percent-encoded), and says what it is when it is allowed.
///
/// Each segment is decoded on its own, so an encoded slash can't pass for
/// part of a name: a segment may not decode to `.`, `..`, or anything with
/// a `/`, `\` or NUL, and only the last may be empty (a trailing slash).
/// What is forwarded is `rest` itself, not the decoded form.
///
/// Allowed: `api/status`, `api/me`, `api/contents`, `files`,
/// `api/collaboration`, `api/fileid`, `api/kernels` (with its channels),
/// `api/sessions`, `api/kernelspecs`, `api/terminals`, `terminals/websocket`
/// (the terminal's socket), `api/notebooks/run`,
/// `api/metrics/v1/kernel_usage`, `api/events/subscribe`, `api/nbconvert`
/// and `nbconvert`; subpaths of those that take them. Also
/// `kernelspecs/{name}/{file}`, exactly that deep, for a kernel's logo, and
/// `api/host/grants`, a notebook's access settings: a page that may run
/// code on the machine through this mount adds nothing by setting what its
/// notebooks may reach (#972). Nothing else, `mcp` and the rest of
/// `api/host` (the cells' own host API) included.
pub fn route(rest: &str) -> Result<Kind, Refused> {
    let mut segments = Vec::new();
    let raw: Vec<&str> = rest.split('/').collect();
    for (i, seg) in raw.iter().enumerate() {
        let last = i + 1 == raw.len();
        if seg.is_empty() {
            if last && i > 0 {
                continue;
            }
            return Err(Refused::Malformed);
        }
        let seg = percent_decode(seg).ok_or(Refused::Malformed)?;
        if matches!(seg.as_str(), "." | "..") || seg.contains(['/', '\\', '\0']) {
            return Err(Refused::Malformed);
        }
        segments.push(seg);
    }
    let s: Vec<&str> = segments.iter().map(String::as_str).collect();
    // `exact`: the path is the route; otherwise anything below it too.
    let kind = match s.as_slice() {
        ["api", "status"] | ["api", "me"] | ["api", "notebooks", "run"] => Kind::Other,
        ["api", "events", "subscribe"] | ["api", "nbconvert"] => Kind::Other,
        ["nbconvert", "html", ..] => Kind::Page,
        ["files", ..] => Kind::Files,
        ["nbconvert", ..] => Kind::Other,
        // A notebook's access settings, and nothing else under `api/host` (#972).
        ["api", "host", "grants", ..] => Kind::Other,
        ["api", "contents" | "collaboration" | "fileid" | "kernels", ..]
        | ["api", "sessions" | "kernelspecs" | "terminals", ..]
        | ["api", "metrics", "v1", "kernel_usage", ..]
        | ["terminals", "websocket", _]
        | ["kernelspecs", _, _] => Kind::Other,
        _ => return Err(Refused::NotAllowed),
    };
    Ok(kind)
}

// ----- what is stripped ---------------------------------------------------------

/// Headers that are never forwarded to the machine: the page's credentials
/// and origin, hop-by-hop headers, what a browser adds that would make the
/// machine take the request for a web page's (`Sec-Fetch-*`), and proxy and
/// tailnet identity headers a page could forge.
fn strip_request_header(name: &str) -> bool {
    matches!(
        name,
        "cookie"
            | "authorization"
            | "origin"
            | "referer"
            | "x-xsrftoken"
            | "x-csrftoken"
            | "ganymede-client"
            | "host"
            | "content-length"
            | "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "proxy-connection"
            | "te"
            | "trailer"
            | "transfer-encoding"
            | "upgrade"
            | "expect"
            | "forwarded"
            | "x-real-ip"
            | "x-scheme"
    ) || name.starts_with("sec-fetch-")
        || name.starts_with("sec-websocket-")
        || name.starts_with("x-forwarded-")
        || name.starts_with("tailscale-")
}

/// `headers` as the machine should get them: without the page's credentials
/// and the rest of `strip_request_header`, and without any header the
/// `Connection` header names.
pub fn sanitize_request(headers: &HeaderMap) -> HeaderMap {
    let named: Vec<String> = headers
        .get_all("connection")
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(|t| t.trim().to_ascii_lowercase())
        .collect();
    let mut out = HeaderMap::new();
    for (name, value) in headers {
        if !strip_request_header(name.as_str()) && !named.iter().any(|n| n == name.as_str()) {
            out.append(name.clone(), value.clone());
        }
    }
    out
}

/// `query` without the `token` and `_xsrf` parameters (the local server's
/// credentials), the other pairs kept as they were sent. None when nothing
/// is left.
pub fn sanitize_query(query: Option<&str>) -> Option<String> {
    let kept: Vec<&str> = query?
        .split('&')
        .filter(|pair| {
            let key = pair.split_once('=').map_or(*pair, |(k, _)| k);
            let key = percent_decode(&key.replace('+', " "));
            !matches!(key.as_deref(), Some("token" | "_xsrf"))
        })
        .filter(|pair| !pair.is_empty())
        .collect();
    (!kept.is_empty()).then(|| kept.join("&"))
}

/// The response headers of the machine's that are passed on, and no
/// others: what describes the body and its caching. Cookies, policies
/// (`Content-Security-Policy`, CORS, HSTS) and the rest are the mount's
/// to set, never the machine's.
fn pass_response_header(name: &str) -> bool {
    matches!(
        name,
        "content-type"
            | "content-length"
            | "content-disposition"
            | "content-encoding"
            | "content-language"
            | "content-range"
            | "accept-ranges"
            | "cache-control"
            | "etag"
            | "last-modified"
            | "expires"
            | "vary"
            | "x-content-type-options"
    )
}

/// Whether the machine's `Content-Security-Policy` is Ganymede's
/// published-page sandbox (`sandbox allow-scripts allow-downloads`,
/// optionally alongside one `frame-ancestors` directive as Ganymede's
/// middleware appends it), and nothing else.
///
/// Fails closed on missing, multiple, comma-separated, wider, or custom
/// policies: the mount never passes the machine's policy through, and uses
/// this only to decide whether a `files/...` response gets this server's
/// own `PAGE_CSP` instead of `FILES_CSP` (#899).
fn is_page_csp(headers: &HeaderMap) -> bool {
    let mut all = headers
        .get_all(reqwest::header::CONTENT_SECURITY_POLICY)
        .iter();
    let Some(first) = all.next() else {
        return false;
    };
    if all.next().is_some() {
        return false;
    }
    let Ok(value) = first.to_str() else {
        return false;
    };
    // A comma starts a second policy in one header.
    if value.contains(',') {
        return false;
    }
    let mut saw_sandbox = false;
    let mut saw_frame_ancestors = false;
    for raw in value.split(';') {
        let mut tokens = raw.split_ascii_whitespace();
        let Some(name) = tokens.next() else {
            continue;
        };
        if name.eq_ignore_ascii_case("sandbox") {
            if saw_sandbox {
                return false;
            }
            let (Some(a), Some(b), None) = (tokens.next(), tokens.next(), tokens.next()) else {
                return false;
            };
            let exact = (a.eq_ignore_ascii_case("allow-scripts")
                && b.eq_ignore_ascii_case("allow-downloads"))
                || (a.eq_ignore_ascii_case("allow-downloads")
                    && b.eq_ignore_ascii_case("allow-scripts"));
            if !exact {
                return false;
            }
            saw_sandbox = true;
        } else if name.eq_ignore_ascii_case("frame-ancestors") {
            if saw_frame_ancestors || tokens.next().is_none() {
                return false;
            }
            saw_frame_ancestors = true;
        } else {
            return false;
        }
    }
    saw_sandbox
}

/// The machine's response headers as the page gets them: only those
/// `pass_response_header` lists. A `Location` that is a path on the
/// machine gets the mount's prefix (`mount_prefix`, such as
/// `/machines/mini`) so the page stays under it, but only when the path
/// (before any `?` or `#`) is one [`route`] allows. Anything else is
/// dropped: a whole URL would send the page to the machine itself, and
/// `/../..` in any encoding would climb out of the mount onto this
/// server, where a followed 307 repeats the method, body and credentials.
pub fn sanitize_response(headers: &HeaderMap, base_path: &str, mount_prefix: &str) -> HeaderMap {
    let mut out = HeaderMap::new();
    for (name, value) in headers {
        if name == reqwest::header::LOCATION {
            let Some(loc) = value.to_str().ok().filter(|l| l.starts_with('/')) else {
                continue;
            };
            let base = base_path.trim_end_matches('/');
            let tail = if base.is_empty() {
                Some(loc)
            } else {
                loc.strip_prefix(base)
                    .filter(|t| t.is_empty() || t.starts_with(['/', '?', '#']))
            };
            let Some(tail) = tail else { continue };
            // The page follows it below the mount, so it must be a path
            // the mount would forward itself: not one that climbs out
            // (`/../..`, in any encoding) onto this server.
            let path = tail.split(['?', '#']).next().unwrap_or("");
            if route(path.strip_prefix('/').unwrap_or("")).is_err() || !path.starts_with('/') {
                continue;
            }
            if let Ok(v) = HeaderValue::from_str(&format!("{mount_prefix}{tail}")) {
                out.append(name.clone(), v);
            }
        } else if pass_response_header(name.as_str()) {
            out.append(name.clone(), value.clone());
        }
    }
    out
}

// ----- the registry ---------------------------------------------------------------

/// The machines mounted on a server, changeable while it runs. Nothing is
/// mounted until [`Machines::add`].
#[derive(Default)]
pub struct Machines {
    map: RwLock<HashMap<String, Arc<Machine>>>,
    /// Given to machines added from now on; `None`: [`RESPONSE_TIMEOUT`].
    response_timeout: Option<Duration>,
    /// Given to machines added from now on; `None`: [`LOGIN_RETRY_DELAY`].
    login_retry_delay: Option<Duration>,
}

/// How long a machine has to start answering a forwarded request.
pub const RESPONSE_TIMEOUT: Duration = Duration::from_secs(30);

/// How long after a login the machine refused (or did not offer) the
/// mount does not try again, so a wrong password is not sent over and over,
/// and the least time between two logins made because the machine turned a
/// session down.
pub const LOGIN_RETRY_DELAY: Duration = Duration::from_secs(10);

impl Machines {
    pub fn new() -> Machines {
        Machines::default()
    }

    /// [`Machines::new`], with machines given `timeout` instead of
    /// [`RESPONSE_TIMEOUT`] to start answering.
    pub fn with_response_timeout(timeout: Duration) -> Machines {
        Machines {
            response_timeout: Some(timeout),
            ..Machines::default()
        }
    }

    /// [`Machines::with_response_timeout`] and the rest of a builder:
    /// machines given a password are not tried again for `delay` after
    /// the machine refused it, and log in again because it turned a
    /// session down at most once per `delay`, instead of
    /// [`LOGIN_RETRY_DELAY`].
    pub fn with_login_retry_delay(mut self, delay: Duration) -> Machines {
        self.login_retry_delay = Some(delay);
        self
    }

    /// Mounts the server at `url` (`http(s)://host[:port][/base]`) as
    /// `id`, authenticating with `token` when given (otherwise the
    /// machine may let it in by tailnet identity). An empty `token` is
    /// none. An `id` already mounted is replaced, and the replaced
    /// machine's open websockets, requests waiting for an answer and
    /// response bodies still streaming are ended. No request is made yet.
    pub fn add(&self, id: &str, url: &str, token: Option<&str>) -> Result<(), String> {
        let credential = match token.filter(|t| !t.is_empty()) {
            Some(t) => Credential::Token(t.to_string()),
            None => Credential::None,
        };
        self.insert(Machine::new(id, url, credential)?, id)
    }

    /// [`Machines::add`] for a machine that logs in with a password, as a
    /// stock `jupyter_server` does (`PasswordIdentityProvider`; a
    /// JupyterHub single-user server is mounted by its token instead).
    /// The mount logs in at the machine's `login` page on the first
    /// request, keeps the session cookies in memory only, and logs in
    /// again, once, when the machine says the session has ended. An empty
    /// password is an error. No request is made yet.
    pub fn add_with_password(&self, id: &str, url: &str, password: &str) -> Result<(), String> {
        if password.is_empty() {
            return Err("the machine's password must not be empty".into());
        }
        let credential = Credential::Password {
            password: password.to_string(),
            state: tokio::sync::Mutex::new(LoginState::default()),
        };
        self.insert(Machine::new(id, url, credential)?, id)
    }

    fn insert(&self, mut machine: Machine, id: &str) -> Result<(), String> {
        if let Some(t) = self.response_timeout {
            machine.response_timeout = t;
        }
        if let Some(d) = self.login_retry_delay {
            machine.login_retry_delay = d;
        }
        let machine = Arc::new(machine);
        let old = self
            .map
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id.to_string(), machine);
        if let Some(old) = old {
            old.close();
        }
        Ok(())
    }

    /// Unmounts `id`, closing its open websockets and ending its requests
    /// waiting for an answer and its response bodies still streaming.
    /// Whether it was mounted.
    pub fn remove(&self, id: &str) -> bool {
        let old = self
            .map
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
        old.map(|m| m.close()).is_some()
    }

    pub fn get(&self, id: &str) -> Option<Arc<Machine>> {
        self.map
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .get(id)
            .cloned()
    }

    /// The ids mounted now, sorted.
    pub fn ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self
            .map
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .keys()
            .cloned()
            .collect();
        ids.sort();
        ids
    }
}

/// One mounted machine.
pub struct Machine {
    id: String,
    /// Ends in `/`, so a path joins below any base path.
    base: reqwest::Url,
    credential: Credential,
    http: reqwest::Client,
    tls: Arc<rustls::ClientConfig>,
    /// True once removed or replaced.
    closed: watch::Sender<bool>,
    /// How long the machine has to start its answer.
    response_timeout: Duration,
    /// How long after a refused login none is tried.
    login_retry_delay: Duration,
}

/// What the mount sends to prove who it is. Not `Debug`: the password
/// and the session's cookies are never printed.
enum Credential {
    /// Only the client header (a tailnet identity may let it in).
    None,
    /// `Authorization: token ...`.
    Token(String),
    /// Logs in at `login`; the session is below.
    Password {
        password: String,
        state: tokio::sync::Mutex<LoginState>,
    },
}

/// The session of a password machine, behind a lock a login holds, so
/// requests that arrive during it wait for it and share its outcome.
#[derive(Default)]
struct LoginState {
    session: Option<Arc<Session>>,
    /// Of the last session made; the next is one more.
    generation: u64,
    /// When, and why, the last login was refused.
    refused: Option<(Instant, String)>,
    /// When the last login made because the machine turned a session down
    /// (not the first one): the next is not made before `login_retry_delay`
    /// has passed, whatever turns it down, so a path that answers 403 to
    /// any session costs one login in that time and not one per request.
    last_relogin: Option<Instant>,
}

/// What a login gave: the cookies and the XSRF token to send. Not `Debug`.
struct Session {
    generation: u64,
    /// When the login that made it finished.
    created: Instant,
    /// `name=value; ...` of every cookie the machine set.
    cookie: HeaderValue,
    xsrf: HeaderValue,
    /// Whether the machine has accepted it once, so an `401` or `403` is
    /// an ended session and not a login that never worked. One that was
    /// never accepted and is older than `login_retry_delay` counts as ended
    /// too ([`Machine::may_relogin`]).
    accepted: AtomicBool,
}

/// Why a login or its wait did not give a session.
enum LoginError {
    /// The machine was removed or replaced.
    Removed,
    /// The machine refused, or has no password login: not tried again for
    /// [`LOGIN_RETRY_DELAY`].
    Refused(String),
    /// A session was turned down, but a login was made for that less than
    /// `login_retry_delay` ago: none is made, and the page gets the
    /// machine's own answer.
    TooSoon,
    Unreachable(String),
    TimedOut(String),
}

impl Machine {
    fn new(id: &str, url: &str, credential: Credential) -> Result<Machine, String> {
        if id.is_empty()
            || id.len() > MAX_ID
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(format!(
                "machine id {id:?} must be 1 to {MAX_ID} characters of A-Z, a-z, 0-9, _ and -"
            ));
        }
        let mut base = reqwest::Url::parse(url).map_err(|e| format!("{url}: {e}"))?;
        if !matches!(base.scheme(), "http" | "https") || base.host_str().is_none() {
            return Err(format!("{url}: not an http or https URL"));
        }
        if base.query().is_some()
            || base.fragment().is_some()
            || !base.username().is_empty()
            || base.password().is_some()
        {
            return Err(format!(
                "{url}: give the URL without a query, fragment or credentials"
            ));
        }
        if !base.path().ends_with('/') {
            base.set_path(&format!("{}/", base.path()));
        }
        let tls = Arc::new(super::tls_config().map_err(|e| e.to_string())?);
        let http = reqwest::Client::builder()
            .tls_backend_preconfigured((*tls).clone())
            .connect_timeout(Duration::from_secs(10))
            // A redirect is the page's to follow, below the mount.
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|e| e.to_string())?;
        Ok(Machine {
            id: id.to_string(),
            base,
            credential,
            http,
            tls,
            closed: watch::channel(false).0,
            response_timeout: RESPONSE_TIMEOUT,
            login_retry_delay: LOGIN_RETRY_DELAY,
        })
    }

    pub fn id(&self) -> &str {
        &self.id
    }

    fn close(&self) {
        // Not `send`, which keeps the old value when no one is subscribed:
        // a request that arrives after the removal must still see it.
        self.closed.send_replace(true);
    }

    fn removed(&self) -> ForwardError {
        ForwardError::Unreachable(removed_message(&self.id))
    }

    fn url(&self, rest: &str, query: Option<&str>) -> Result<reqwest::Url, String> {
        let mut url = self.base.join(rest).map_err(|e| e.to_string())?;
        // `rest` was checked by `route`; it can only stay below the base.
        if !url.path().starts_with(self.base.path()) {
            return Err("path leaves the machine's base path".into());
        }
        url.set_query(sanitize_query(query).as_deref());
        Ok(url)
    }

    /// The credentials this mount sends, and nothing of the page's: with a
    /// session its cookies and XSRF token, which `jupyter_server` checks
    /// on every change (and on `files` and `nbconvert`), never an
    /// `Authorization` header.
    fn credentials(
        &self,
        headers: &mut HeaderMap,
        session: Option<&Session>,
    ) -> Result<(), String> {
        headers.insert(
            HeaderName::from_static("ganymede-client"),
            HeaderValue::from_static(CLIENT_HEADER.1),
        );
        if let Credential::Token(t) = &self.credential {
            let mut v = HeaderValue::from_str(&format!("token {t}")).map_err(|e| e.to_string())?;
            v.set_sensitive(true);
            headers.insert(reqwest::header::AUTHORIZATION, v);
        }
        if let Some(s) = session {
            headers.insert(reqwest::header::COOKIE, s.cookie.clone());
            headers.insert(HeaderName::from_static("x-xsrftoken"), s.xsrf.clone());
        }
        Ok(())
    }

    /// The session to send, logging in when there is none: None for a
    /// machine without a password. `expired` is the generation of a
    /// session the machine just turned down; it is dropped if it is still
    /// the current one, so a request that waited behind another's login
    /// uses that login's session and does not log in again. One login at
    /// a time; it ends when the machine is removed.
    async fn session(
        &self,
        closed: &mut watch::Receiver<bool>,
        expired: Option<u64>,
    ) -> Result<Option<Arc<Session>>, LoginError> {
        let Credential::Password { password, state } = &self.credential else {
            return Ok(None);
        };
        let mut st = tokio::select! {
            biased;
            () = wait_closed(closed) => return Err(LoginError::Removed),
            st = state.lock() => st,
        };
        if let Some(g) = expired {
            if st.session.as_ref().is_some_and(|s| s.generation == g) {
                // At most one such login per `login_retry_delay`.
                if st
                    .last_relogin
                    .is_some_and(|at| at.elapsed() < self.login_retry_delay)
                {
                    return Err(LoginError::TooSoon);
                }
                st.session = None;
                st.last_relogin = Some(Instant::now());
            }
        }
        if let Some(s) = &st.session {
            return Ok(Some(s.clone()));
        }
        if let Some((at, why)) = &st.refused {
            if at.elapsed() < self.login_retry_delay {
                return Err(LoginError::Refused(why.clone()));
            }
        }
        let logged_in = tokio::select! {
            biased;
            () = wait_closed(closed) => return Err(LoginError::Removed),
            r = self.login(password) => r,
        };
        match logged_in {
            Ok((cookie, xsrf)) => {
                st.generation += 1;
                let session = Arc::new(Session {
                    generation: st.generation,
                    created: Instant::now(),
                    cookie,
                    xsrf,
                    accepted: AtomicBool::new(false),
                });
                st.session = Some(session.clone());
                Ok(Some(session))
            }
            Err(e) => {
                if let LoginError::Refused(why) = &e {
                    st.refused = Some((Instant::now(), why.clone()));
                }
                Err(e)
            }
        }
    }

    /// Logs in as `jupyter_server` 2.x has it: `GET login` sets the
    /// `_xsrf` cookie, and `POST login` with the password and that token
    /// in the form answers a 302 with the login cookie. Neither response
    /// reaches the page.
    async fn login(&self, password: &str) -> Result<(HeaderValue, HeaderValue), LoginError> {
        let url = self
            .base
            .join("login")
            .map_err(|e| LoginError::Unreachable(e.to_string()))?;
        let mut jar = Jar::default();
        let mut headers = HeaderMap::new();
        headers.insert(
            HeaderName::from_static("ganymede-client"),
            HeaderValue::from_static(CLIENT_HEADER.1),
        );
        let page = self
            .login_send(self.http.get(url.clone()).headers(headers.clone()))
            .await?;
        jar.absorb(page.headers());
        let no_login = || {
            LoginError::Refused(format!(
                "machine {} does not offer a password login at {}",
                self.id,
                url.path()
            ))
        };
        let xsrf = match jar.get("_xsrf") {
            Some(x) if page.status() == reqwest::StatusCode::OK => x.to_string(),
            _ => return Err(no_login()),
        };
        drop(page);
        headers.insert(
            reqwest::header::CONTENT_TYPE,
            HeaderValue::from_static("application/x-www-form-urlencoded"),
        );
        headers.insert(
            reqwest::header::COOKIE,
            jar.header().map_err(|_| no_login())?,
        );
        let body = format!(
            "password={}&_xsrf={}",
            form_encode(password),
            form_encode(&xsrf)
        );
        let done = self
            .login_send(self.http.post(url.clone()).headers(headers).body(body))
            .await?;
        jar.absorb(done.headers());
        // A 302 that sets a cookie besides `_xsrf` is the login; the
        // form again (200), or 401 or 403, is the machine saying no.
        let granted = done.status().is_redirection() && jar.0.keys().any(|n| n != "_xsrf");
        drop(done);
        if !granted {
            return Err(LoginError::Refused(format!(
                "machine {} refused the password",
                self.id
            )));
        }
        let cookie = jar.header().map_err(|_| no_login())?;
        let mut xsrf =
            HeaderValue::from_str(jar.get("_xsrf").unwrap_or(&xsrf)).map_err(|_| no_login())?;
        xsrf.set_sensitive(true);
        Ok((cookie, xsrf))
    }

    /// Sends a login request within the machine's response timeout.
    async fn login_send(
        &self,
        req: reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, LoginError> {
        match tokio::time::timeout(self.response_timeout, req.send()).await {
            Err(_) => Err(LoginError::TimedOut(format!(
                "machine {} did not answer within {} seconds",
                self.id,
                self.response_timeout.as_secs().max(1)
            ))),
            Ok(Err(e)) => Err(LoginError::Unreachable(format!(
                "machine {} is unreachable: {}",
                self.id,
                describe(e)
            ))),
            Ok(Ok(r)) => Ok(r),
        }
    }

    fn login_failed(&self, e: LoginError) -> ForwardError {
        match e {
            LoginError::Removed => self.removed(),
            LoginError::Refused(m) | LoginError::Unreachable(m) => ForwardError::Unreachable(m),
            LoginError::TooSoon => ForwardError::Unreachable(format!(
                "machine {} turned the session down again",
                self.id
            )),
            LoginError::TimedOut(m) => ForwardError::TimedOut(m),
        }
    }

    /// Whether a response says the session it was sent with is over: 401
    /// or 403, or a redirect to this machine's `login`.
    fn turned_down(&self, status: reqwest::StatusCode, headers: &HeaderMap) -> bool {
        if matches!(status.as_u16(), 401 | 403) {
            return true;
        }
        status.is_redirection()
            && headers
                .get(reqwest::header::LOCATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|l| self.base.join(l).ok())
                .is_some_and(|l| {
                    l.host_str() == self.base.host_str()
                        && l.port_or_known_default() == self.base.port_or_known_default()
                        && l.path() == format!("{}login", self.base.path())
                })
    }

    /// Whether a session the machine turned down is over, so that another
    /// login may help: one it accepted before, or one that never worked but
    /// is older than the login retry delay. A fresh one that never worked is
    /// not helped by another login (and a machine that denies every session
    /// would be logged in to for every request).
    fn may_relogin(&self, s: &Session) -> bool {
        s.accepted.load(Ordering::Relaxed) || s.created.elapsed() >= self.login_retry_delay
    }

    /// Sends the page's request to the machine: `rest` is a path that
    /// [`route`] allowed. The page's credentials are not sent
    /// ([`sanitize_request`], [`sanitize_query`]); this machine's are.
    /// `mount_prefix` is where the machine is mounted, for a redirect.
    /// A machine with a password is logged in to first; when it then turns
    /// a session down, with a 401 or 403 or a redirect to its `login`, and
    /// the session had been accepted before (or never was and is older than
    /// the login retry delay), the mount logs in again and sends the request
    /// once more. That happens at most once per login retry delay for the
    /// machine, whatever path turns the session down; inside it, and if the
    /// login is refused, the page gets the machine's first answer. Fails, with a message for the page, when the machine
    /// can't be reached, refuses the password, or is removed or replaced
    /// before it answers ([`ForwardError::Unreachable`]). The body of the
    /// [`Forwarded`] ends with an error when the machine is removed or
    /// replaced while it streams.
    pub async fn forward(
        &self,
        method: Method,
        rest: &str,
        query: Option<&str>,
        headers: &HeaderMap,
        body: Bytes,
        mount_prefix: &str,
    ) -> Result<Forwarded, ForwardError> {
        let url = self.url(rest, query).map_err(ForwardError::Unreachable)?;
        let page = sanitize_request(headers);
        let mut closed = self.closed.subscribe();
        let mut expired = None;
        let mut again = false;
        loop {
            let session = self
                .session(&mut closed, expired)
                .await
                .map_err(|e| self.login_failed(e))?;
            let mut out = page.clone();
            self.credentials(&mut out, session.as_deref())
                .map_err(ForwardError::Unreachable)?;
            let mut req = self.http.request(method.clone(), url.clone()).headers(out);
            if !body.is_empty() {
                req = req.body(body.clone());
            }
            // Closed first: a machine already removed sends nothing.
            let sent = tokio::select! {
                biased;
                () = wait_closed(&mut closed) => return Err(self.removed()),
                sent = tokio::time::timeout(self.response_timeout, req.send()) => sent,
            };
            let resp = sent
                .map_err(|_| {
                    ForwardError::TimedOut(format!(
                        "machine {} did not answer within {} seconds",
                        self.id,
                        self.response_timeout.as_secs().max(1)
                    ))
                })?
                .map_err(|e| {
                    ForwardError::Unreachable(format!(
                        "machine {} is unreachable: {}",
                        self.id,
                        describe(e)
                    ))
                })?;
            if let Some(s) = &session {
                if !self.turned_down(resp.status(), resp.headers()) {
                    s.accepted.store(true, Ordering::Relaxed);
                // Only a session that has worked, or has had its time to, is
                // over: a fresh one that never worked is not helped by
                // another login.
                } else if !again && self.may_relogin(s) {
                    again = true;
                    expired = Some(s.generation);
                    match self.session(&mut closed, expired).await {
                        Ok(_) => continue,
                        Err(LoginError::Removed) => return Err(self.removed()),
                        // The machine's own answer, as it would have been.
                        Err(_) => {}
                    }
                }
            }
            return Ok(Forwarded {
                status: resp.status(),
                headers: sanitize_response(resp.headers(), self.base.path(), mount_prefix),
                upstream_page_csp: is_page_csp(resp.headers()),
                body: resp,
                id: self.id.clone(),
                closed,
            });
        }
    }

    /// Opens the machine's websocket at `rest`, offering the page's
    /// `protocols`, with this machine's credentials and no `Origin`. A
    /// handshake a session is turned down with (401 or 403) logs in again
    /// once, under the same rules as [`Machine::forward`] (a session it had
    /// accepted, or an old one; at most one login per retry delay).
    pub async fn connect(
        &self,
        rest: &str,
        query: Option<&str>,
        protocols: &[String],
    ) -> Result<Upstream, String> {
        let mut url = self.url(rest, query)?;
        let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
        url.set_scheme(scheme)
            .map_err(|_| "cannot make a websocket URL".to_string())?;
        let mut closed = self.closed.subscribe();
        let mut expired = None;
        let mut again = false;
        loop {
            let session = self.session(&mut closed, expired).await.map_err(|e| {
                match self.login_failed(e) {
                    ForwardError::Unreachable(m) | ForwardError::TimedOut(m) => m,
                }
            })?;
            let mut req = url
                .as_str()
                .into_client_request()
                .map_err(|e| e.to_string())?;
            let mut creds = HeaderMap::new();
            self.credentials(&mut creds, session.as_deref())?;
            for (name, value) in &creds {
                req.headers_mut().insert(name.clone(), value.clone());
            }
            if !protocols.is_empty() {
                let v = HeaderValue::from_str(&protocols.join(", ")).map_err(|e| e.to_string())?;
                req.headers_mut().insert("Sec-WebSocket-Protocol", v);
            }
            let connector = tokio_tungstenite::Connector::Rustls(self.tls.clone());
            let attempt =
                tokio_tungstenite::connect_async_tls_with_config(req, None, true, Some(connector));
            let opened = tokio::time::timeout(Duration::from_secs(10), attempt)
                .await
                .map_err(|_| format!("machine {} is unreachable: timed out", self.id))?;
            let (ws, resp) = match opened {
                Ok(ok) => ok,
                Err(tokio_tungstenite::tungstenite::Error::Http(resp)) if !again => {
                    let handshake = format!(
                        "machine {} is unreachable: HTTP error: {}",
                        self.id,
                        resp.status()
                    );
                    let Some(s) = session.as_ref().filter(|s| {
                        matches!(resp.status().as_u16(), 401 | 403) && self.may_relogin(s)
                    }) else {
                        return Err(handshake);
                    };
                    again = true;
                    expired = Some(s.generation);
                    // A refused login ends it: the machine's answer is
                    // that and not the stale session's. Too soon after
                    // the last one: the handshake error.
                    match self.session(&mut closed, expired).await {
                        Ok(_) => continue,
                        Err(LoginError::TooSoon) => return Err(handshake),
                        Err(e) => {
                            return Err(match self.login_failed(e) {
                                ForwardError::Unreachable(m) | ForwardError::TimedOut(m) => m,
                            })
                        }
                    }
                }
                Err(e) => return Err(format!("machine {} is unreachable: {e}", self.id)),
            };
            if let Some(s) = &session {
                s.accepted.store(true, Ordering::Relaxed);
            }
            let protocol = resp
                .headers()
                .get("Sec-WebSocket-Protocol")
                .and_then(|v| v.to_str().ok())
                .map(String::from);
            return Ok(Upstream {
                ws,
                protocol,
                closed: self.closed.subscribe(),
            });
        }
    }
}

// ----- the login's cookies ------------------------------------------------------------

/// The cookies a machine has set: name and value, nothing of their other
/// attributes but expiry. Not `Debug`.
#[derive(Default)]
struct Jar(BTreeMap<String, String>);

impl Jar {
    fn get(&self, name: &str) -> Option<&str> {
        self.0.get(name).map(String::as_str)
    }

    /// Takes every `Set-Cookie` of a response.
    fn absorb(&mut self, headers: &HeaderMap) {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_secs() as i64);
        for v in headers.get_all(reqwest::header::SET_COOKIE) {
            if let Ok(line) = v.to_str() {
                self.set(line, now);
            }
        }
    }

    /// One `Set-Cookie` line: stored, or removed when it has expired
    /// (`Max-Age` of 0 or less, or else an `Expires` that has passed).
    fn set(&mut self, line: &str, now: i64) {
        let mut parts = line.split(';');
        let Some((name, value)) = parts.next().and_then(|p| p.split_once('=')) else {
            return;
        };
        let (name, value) = (name.trim(), value.trim());
        if name.is_empty() {
            return;
        }
        let (mut max_age, mut expires) = (None, None);
        for attr in parts {
            let (k, v) = attr.split_once('=').unwrap_or((attr, ""));
            match k.trim().to_ascii_lowercase().as_str() {
                "max-age" => max_age = v.trim().parse::<i64>().ok(),
                "expires" => expires = http_date(v.trim()),
                _ => {}
            }
        }
        let gone = match max_age {
            Some(m) => m <= 0,
            None => expires.is_some_and(|e| e <= now),
        };
        if gone {
            self.0.remove(name);
        } else {
            self.0.insert(name.to_string(), value.to_string());
        }
    }

    /// The `Cookie` header value, `name=value; ...`.
    fn header(&self) -> Result<HeaderValue, ()> {
        let line = self
            .0
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("; ");
        let mut v = HeaderValue::from_str(&line).map_err(|_| ())?;
        v.set_sensitive(true);
        Ok(v)
    }
}

/// Seconds since the epoch of an HTTP date such as
/// `Thu, 01 Jan 1970 00:00:00 GMT` (or with dashes), in UTC.
fn http_date(s: &str) -> Option<i64> {
    let t: Vec<&str> = s
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();
    let (day, month, year, h, m, sec) = match t.as_slice() {
        [_, d, mon, y, h, m, s, ..] => (d, mon, y, h, m, s),
        _ => return None,
    };
    let day: i64 = day.parse().ok()?;
    let month = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]
    .iter()
    .position(|n| month.to_ascii_lowercase().starts_with(n))? as i64
        + 1;
    let mut year: i64 = year.parse().ok()?;
    if year < 70 {
        year += 2000;
    } else if year < 100 {
        year += 1900;
    }
    let (h, m, sec): (i64, i64, i64) = (h.parse().ok()?, m.parse().ok()?, sec.parse().ok()?);
    // Days from the civil date (Howard Hinnant's algorithm).
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + h * 3600 + m * 60 + sec)
}

/// `s` as an `application/x-www-form-urlencoded` value.
fn form_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'0'..=b'9' | b'A'..=b'Z' | b'a'..=b'z' | b'*' | b'-' | b'.' | b'_' => {
                out.push(b as char)
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn removed_message(id: &str) -> String {
    format!("machine {id} was removed")
}

/// Completes when the machine is removed or replaced: at once if it
/// already was.
async fn wait_closed(closed: &mut watch::Receiver<bool>) {
    let _ = closed.wait_for(|c| *c).await;
}

/// A transport failure in words, without the URL (the page has it).
fn describe(e: reqwest::Error) -> String {
    if e.is_timeout() {
        "timed out".into()
    } else if e.is_connect() {
        "connection failed".into()
    } else {
        e.without_url().to_string()
    }
}

/// Why a request did not get an answer from the machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ForwardError {
    /// Not reached, or the request could not be made: a 502.
    Unreachable(String),
    /// Reached, but silent too long: a 504.
    TimedOut(String),
}

/// The machine's answer: its status, the headers the page may have, and
/// a body to stream.
pub struct Forwarded {
    pub status: reqwest::StatusCode,
    pub headers: HeaderMap,
    /// Whether the machine's own `Content-Security-Policy` was the
    /// published-page sandbox (`sandbox allow-scripts allow-downloads`,
    /// with or without `frame-ancestors`), before [`sanitize_response`]
    /// dropped it. The server uses this only on `files/...` responses to
    /// pick its own `PAGE_CSP` instead of `FILES_CSP`.
    pub upstream_page_csp: bool,
    body: reqwest::Response,
    id: String,
    closed: watch::Receiver<bool>,
}

impl Forwarded {
    /// The body as it arrives. An error ends it, and so does the machine's
    /// removal or replacement, even while it is silent: the stream then
    /// ends with an error and the connection to the machine is dropped.
    pub fn into_stream(self) -> impl futures::Stream<Item = io::Result<Bytes>> + Send + 'static {
        let state = Some((self.body, self.closed, self.id));
        futures::stream::unfold(state, |state| async move {
            let (mut resp, mut closed, id) = state?;
            let chunk = tokio::select! {
                // First, so a machine that was already removed ends it at once.
                biased;
                () = wait_closed(&mut closed) => {
                    return Some((Err(io::Error::other(removed_message(&id))), None));
                }
                chunk = resp.chunk() => chunk,
            };
            match chunk {
                Ok(Some(chunk)) => Some((Ok(chunk), Some((resp, closed, id)))),
                Ok(None) => None,
                Err(e) => Some((Err(io::Error::other(e.without_url().to_string())), None)),
            }
        })
    }
}

// ----- websockets -------------------------------------------------------------------

/// A websocket frame, as the page's side of the proxy needs it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Frame {
    Text(String),
    Binary(Vec<u8>),
    /// With the code and reason when the sender gave them.
    Close(Option<(u16, String)>),
}

type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// An open websocket to a machine.
pub struct Upstream {
    ws: Socket,
    protocol: Option<String>,
    closed: watch::Receiver<bool>,
}

/// The sending half of an [`Upstream`].
pub struct UpstreamTx(futures::stream::SplitSink<Socket, WsMessage>);

/// The receiving half of an [`Upstream`].
pub struct UpstreamRx(futures::stream::SplitStream<Socket>);

impl Upstream {
    /// The subprotocol the machine chose, if any.
    pub fn protocol(&self) -> Option<&str> {
        self.protocol.as_deref()
    }

    /// The two halves, so each direction can be driven on its own, and
    /// the handle to wait for the machine's removal with.
    pub fn split(self) -> (UpstreamTx, UpstreamRx, Removal) {
        let (tx, rx) = self.ws.split();
        (UpstreamTx(tx), UpstreamRx(rx), Removal(self.closed))
    }
}

impl UpstreamRx {
    /// The next frame from the machine; `None` when it ended the socket.
    /// Pings and pongs are answered by the socket itself and skipped.
    pub async fn recv(&mut self) -> Option<Frame> {
        loop {
            let frame = match self.0.next().await? {
                Ok(f) => f,
                Err(_) => return None,
            };
            match frame {
                WsMessage::Text(t) => return Some(Frame::Text(t.as_str().to_string())),
                WsMessage::Binary(b) => return Some(Frame::Binary(b.to_vec())),
                WsMessage::Close(c) => {
                    return Some(Frame::Close(
                        c.map(|c| (u16::from(c.code), c.reason.as_str().to_string())),
                    ))
                }
                _ => {}
            }
        }
    }
}

impl UpstreamTx {
    /// Sends `frame` to the machine; an error means the socket is gone.
    pub async fn send(&mut self, frame: Frame) -> Result<(), String> {
        let msg = match frame {
            Frame::Text(t) => WsMessage::Text(t.into()),
            Frame::Binary(b) => WsMessage::Binary(b.into()),
            Frame::Close(c) => WsMessage::Close(c.and_then(|(code, reason)| {
                let code = CloseCode::from(code);
                code.is_allowed().then(|| CloseFrame {
                    code,
                    reason: reason.into(),
                })
            })),
        };
        self.0.send(msg).await.map_err(|e| e.to_string())
    }

    /// Closes the socket, giving up on a machine that does not answer.
    pub async fn close(&mut self) {
        let _ = tokio::time::timeout(Duration::from_secs(2), self.0.close()).await;
    }
}

/// Completes when the machine is removed or replaced.
pub struct Removal(watch::Receiver<bool>);

impl Removal {
    pub async fn wait(&mut self) {
        let _ = self.0.wait_for(|c| *c).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut h = HeaderMap::new();
        for (k, v) in pairs {
            h.append(
                HeaderName::from_bytes(k.as_bytes()).unwrap(),
                HeaderValue::from_str(v).unwrap(),
            );
        }
        h
    }

    #[test]
    fn the_allowlist_is_exact() {
        for ok in [
            "api/status",
            "api/me",
            "api/contents",
            "api/contents/",
            "api/contents/a/b%20c.ipynb",
            "files/x/y.html",
            "api/collaboration/session/a.ipynb",
            "api/collaboration/room/json:notebook:abc",
            "api/fileid/index",
            "api/kernels",
            "api/kernels/k1/channels",
            "api/sessions/s",
            "api/kernelspecs",
            "api/terminals/1",
            "terminals/websocket/1",
            "api/notebooks/run",
            "api/metrics/v1/kernel_usage/get_usage/k1",
            "api/events/subscribe",
            "api/nbconvert",
            "nbconvert/html/a.ipynb",
            "kernelspecs/python3/logo-64x64.png",
            "kernelspecs/a/b%20c.svg",
            "kernelspecs/a/b/",
            "api/host/grants",
            "api/host/grants/",
            "api/host/grants/a.ipynb",
            "api/host/grants/a/b%20c.ipynb",
        ] {
            assert!(route(ok).is_ok(), "{ok}");
        }
        for no in [
            "mcp",
            "mcp/",
            // Restarting a machine is not forwarded.
            "api/server/restart",
            "api/host",
            "api/host/",
            "api/host/x",
            "api/host/grantsx",
            "api/host/grantsx/a.ipynb",
            "api",
            "api/",
            "api/config/x",
            "api/statusx",
            "api/status/x",
            "api/me/x",
            "api/notebooks/run/x",
            "api/notebooks",
            "api/metrics/v1",
            "api/events/subscribe/x",
            "api/kernelsx",
            "terminals/websocket",
            "terminals/websocket/1/2",
            "lab",
            "lsp/status",
            "login",
            "File",
            "Files/x",
            "API/status",
            "kernelspecs",
            "kernelspecs/",
            "kernelspecs/a",
            "kernelspecs/a/",
            "kernelspecs/a/b/c",
            "kernelspecs/a/b/c/d.png",
            "Kernelspecs/a/b",
        ] {
            assert_eq!(route(no), Err(Refused::NotAllowed), "{no}");
        }
        assert_eq!(route("files/a"), Ok(Kind::Files));
        assert_eq!(route("%66iles/a"), Ok(Kind::Files));
        assert_eq!(route("nbconvert/html/a"), Ok(Kind::Page));
        assert_eq!(route("nbconvert/%68tml/a"), Ok(Kind::Page));
        assert_eq!(route("nbconvert/script/a"), Ok(Kind::Other));
        assert_eq!(route("api/contents/a"), Ok(Kind::Other));
        assert_eq!(route("kernelspecs/a/logo.png"), Ok(Kind::Other));
        assert_eq!(route("kernelspecs/%61/logo.png"), Ok(Kind::Other));
        // The grant subtree is allowed, but not by climbing into it.
        assert_eq!(route("api/host/grants/a.ipynb"), Ok(Kind::Other));
        assert_eq!(route("api/host/grants/a/b%20c.ipynb"), Ok(Kind::Other));
        assert_eq!(route("api/host/grants/.."), Err(Refused::Malformed));
        assert_eq!(route("api/host/grants/%2e%2e"), Err(Refused::Malformed));
    }

    #[test]
    fn traversal_and_encoded_separators_are_refused() {
        for bad in [
            "api/contents/../../mcp",
            "api/contents/..",
            "api/contents/./a",
            "api/contents/%2e%2e/%2e%2e/mcp",
            "api/contents/%2E%2E",
            "api/contents/.%2e/x",
            "api/contents/a%2fb",
            "api/contents/a%2Fb",
            "api/contents/a%5cb",
            "api/contents/a%5Cb",
            "api/contents/a\\b",
            "api/contents/a%00b",
            "api/contents//a",
            "api//contents",
            "/api/status",
            "api%2fstatus",
            "api/%2e%2e/api/host/grants/x",
            "api/contents/%zz",
            "api/contents/%2",
            "api/contents/%ff",
            "files/..%2f..%2fetc/passwd",
            "",
        ] {
            assert_eq!(route(bad), Err(Refused::Malformed), "{bad:?}");
        }
        // An allowed prefix doesn't excuse what follows, and a double
        // encoding is a literal name, not a separator.
        assert!(route("api/contents/a%252fb").is_ok());
    }

    #[test]
    fn the_pages_credentials_are_stripped() {
        let h = headers(&[
            ("cookie", "username-x=1; _xsrf=2"),
            ("authorization", "token local"),
            ("origin", "http://127.0.0.1:1"),
            ("referer", "http://127.0.0.1:1/lab"),
            ("x-xsrftoken", "x"),
            ("x-csrftoken", "x"),
            ("ganymede-client", "page"),
            ("host", "127.0.0.1:1"),
            ("connection", "keep-alive, x-private"),
            ("x-private", "1"),
            ("upgrade", "websocket"),
            ("transfer-encoding", "chunked"),
            ("sec-fetch-site", "same-origin"),
            ("sec-fetch-mode", "cors"),
            ("sec-websocket-key", "k"),
            ("x-forwarded-for", "1.2.3.4"),
            ("x-forwarded-proto", "https"),
            ("forwarded", "for=1.2.3.4"),
            ("tailscale-user-login", "a@b"),
            ("accept", "application/json"),
            ("content-type", "application/json"),
            ("if-match", "\"e\""),
            ("range", "bytes=0-1"),
        ]);
        let out = sanitize_request(&h);
        let mut names: Vec<&str> = out.keys().map(|k| k.as_str()).collect();
        names.sort();
        assert_eq!(names, ["accept", "content-type", "if-match", "range"]);
    }

    #[test]
    fn local_query_credentials_are_stripped() {
        let s = |q| sanitize_query(Some(q));
        assert_eq!(s("token=t"), None);
        assert_eq!(s("token=t&_xsrf=x"), None);
        assert_eq!(s("a=1&token=t&b=%20c"), Some("a=1&b=%20c".into()));
        assert_eq!(s("%74oken=t&a=1"), Some("a=1".into()));
        assert_eq!(s("a=1&_xsrf=x&_xsrf=y&token"), Some("a=1".into()));
        assert_eq!(s("tokens=1&xtoken=2"), Some("tokens=1&xtoken=2".into()));
        assert_eq!(
            s("path=a%2Fb&content=0"),
            Some("path=a%2Fb&content=0".into())
        );
        assert_eq!(sanitize_query(None), None);
    }

    #[test]
    fn responses_lose_cookies_and_keep_the_rest() {
        let h = headers(&[
            ("set-cookie", "a=b"),
            ("set-cookie", "c=d"),
            ("strict-transport-security", "max-age=1"),
            ("transfer-encoding", "chunked"),
            ("content-type", "text/html"),
            ("etag", "\"x\""),
            ("x-content-type-options", "nosniff"),
            ("content-security-policy", "default-src *"),
            ("access-control-allow-origin", "*"),
            ("x-anything-else", "1"),
        ]);
        let out = sanitize_response(&h, "/", "/machines/m");
        assert!(out.get("set-cookie").is_none());
        assert!(out.get("strict-transport-security").is_none());
        assert!(out.get("transfer-encoding").is_none());
        assert!(out.get("access-control-allow-origin").is_none());
        assert!(out.get("x-anything-else").is_none());
        assert_eq!(out["content-type"], "text/html");
        assert_eq!(out["etag"], "\"x\"");
        assert_eq!(out["x-content-type-options"], "nosniff");
        // The machine's policy is not passed on: the server sets its own.
        assert!(out.get("content-security-policy").is_none());
    }

    #[test]
    fn upstream_page_csp_matches_only_the_published_page_sandbox() {
        for yes in [
            "sandbox allow-scripts allow-downloads",
            "sandbox allow-scripts allow-downloads; frame-ancestors 'self'",
            "sandbox allow-scripts allow-downloads; frame-ancestors 'self' https://portal.example",
            "sandbox allow-downloads allow-scripts",
            "SANDBOX ALLOW-SCRIPTS ALLOW-DOWNLOADS; FRAME-ANCESTORS 'self'",
            "frame-ancestors 'self'; sandbox allow-scripts allow-downloads;",
        ] {
            let h = headers(&[("content-security-policy", yes)]);
            assert!(is_page_csp(&h), "expected true for {yes:?}");
        }
        for no in [
            "",
            ";",
            "sandbox",
            "sandbox allow-scripts",
            "sandbox allow-scripts; frame-ancestors 'self'",
            "sandbox allow-downloads",
            "sandbox allow-scripts allow-same-origin allow-downloads",
            "sandbox allow-scripts allow-same-origin allow-downloads; frame-ancestors 'self'",
            "sandbox allow-scripts allow-downloads allow-popups",
            "sandbox allow-scripts allow-downloads allow-forms",
            "sandbox allow-scripts allow-downloads; default-src *",
            "sandbox allow-scripts allow-downloads; sandbox allow-scripts",
            "sandbox allow-scripts allow-downloads; frame-ancestors",
            "sandbox allow-scripts allow-downloads; frame-ancestors 'self'; frame-ancestors 'none'",
            "sandbox allow-scripts allow-downloads, sandbox allow-scripts",
            "sandbox allow-scripts allow-downloads; frame-ancestors 'self', default-src *",
            "default-src *",
            "frame-ancestors 'self'",
        ] {
            let h = headers(&[("content-security-policy", no)]);
            assert!(!is_page_csp(&h), "expected false for {no:?}");
        }
        // Missing header fails closed.
        assert!(!is_page_csp(&HeaderMap::new()));
        // Multiple Content-Security-Policy headers fail closed.
        let two = headers(&[
            (
                "content-security-policy",
                "sandbox allow-scripts allow-downloads",
            ),
            ("content-security-policy", "sandbox allow-scripts"),
        ]);
        assert!(!is_page_csp(&two));
        let dup = headers(&[
            (
                "content-security-policy",
                "sandbox allow-scripts allow-downloads",
            ),
            (
                "content-security-policy",
                "sandbox allow-scripts allow-downloads",
            ),
        ]);
        assert!(!is_page_csp(&dup));
        // Non-UTF-8 header value fails closed.
        let mut bad = HeaderMap::new();
        bad.insert(
            reqwest::header::CONTENT_SECURITY_POLICY,
            HeaderValue::from_bytes(b"sandbox allow-scripts allow-downloads\xff").unwrap(),
        );
        assert!(!is_page_csp(&bad));
    }

    #[test]
    fn redirects_stay_below_the_mount() {
        let loc = |value: &str, base: &str| {
            let h = headers(&[("location", value)]);
            sanitize_response(&h, base, "/machines/m")
                .get("location")
                .map(|v| v.to_str().unwrap().to_string())
        };
        assert_eq!(
            loc("/api/contents/a", "/"),
            Some("/machines/m/api/contents/a".into())
        );
        assert_eq!(
            loc("/b/files/a?x=1", "/b/"),
            Some("/machines/m/files/a?x=1".into())
        );
        assert_eq!(loc("/other", "/b/"), None);
        assert_eq!(loc("/bad", "/b/"), None);
        assert_eq!(loc("//evil.example/x", "/"), None);
        assert_eq!(loc("http://machine:8888/x", "/"), None);
        assert_eq!(loc("x/y", "/"), None);
        // Nothing that climbs out of the mount, however spelled, and nothing
        // off the allowlist, with or without a base path.
        for base in ["/", "/b/"] {
            let at = |p: &str| format!("{}{p}", base.trim_end_matches('/'));
            for bad in [
                "/../../api/contents/x",
                "/api/contents/../../../api/contents/x",
                "/%2e%2e/%2e%2e/api/host/grants/x",
                "/%2E%2E/api/contents/x",
                "/.%2e/api/contents/x",
                "/api/contents/%2e%2e/%2e%2e/x",
                "/api/contents/a%2fb",
                "/api/contents/a%5cb",
                "/api\\contents/x",
                "/api/contents//x",
                "/mcp",
                "/api/host/x",
                "/lab",
                "/",
                "/?x=/api/status",
                "/#/api/status",
            ] {
                assert_eq!(loc(&at(bad), base), None, "{base} {bad}");
            }
        }
        assert_eq!(
            loc("/api/contents/a%20b?x=/../y#f", "/"),
            Some("/machines/m/api/contents/a%20b?x=/../y#f".into())
        );
    }

    #[test]
    fn machines_are_validated() {
        let m = Machines::new();
        assert!(m.add("mini", "http://127.0.0.1:8888/", Some("t")).is_ok());
        assert!(m.add("a_b-9", "https://box.example/ganymede", None).is_ok());
        for id in ["", "a b", "a/b", "a.b", "é", &"x".repeat(65)] {
            assert!(m.add(id, "http://h/", None).is_err(), "{id:?}");
        }
        for url in [
            "",
            "ftp://h/",
            "file:///x",
            "http://",
            "http://h/?token=x",
            "http://u:p@h/",
            "http://h/#f",
            "not a url",
        ] {
            assert!(m.add("ok", url, None).is_err(), "{url:?}");
        }
        assert_eq!(m.ids(), ["a_b-9", "mini"]);
        assert!(m.remove("mini"));
        assert!(!m.remove("mini"));
        assert!(m.get("mini").is_none());
        assert_eq!(m.get("a_b-9").unwrap().base.path(), "/ganymede/");
    }

    #[test]
    fn urls_stay_below_the_base() {
        let m = Machine::new("m", "http://h:1/base", Credential::None).unwrap();
        let u = m
            .url("api/contents/a%20b", Some("token=t&content=0"))
            .unwrap();
        assert_eq!(u.as_str(), "http://h:1/base/api/contents/a%20b?content=0");
        let u = m.url("api/status", Some("token=t")).unwrap();
        assert_eq!(u.as_str(), "http://h:1/base/api/status");
    }

    #[test]
    fn an_empty_password_is_an_error_and_an_empty_token_is_none() {
        let m = Machines::new();
        let e = m.add_with_password("a", "http://h/", "").unwrap_err();
        assert!(e.contains("password"), "{e}");
        assert!(m.ids().is_empty());
        m.add("b", "http://h/", Some("")).unwrap();
        assert!(matches!(m.get("b").unwrap().credential, Credential::None));
        m.add_with_password("c", "http://h/", "pw").unwrap();
        assert!(m.add_with_password("a/b", "http://h/", "pw").is_err());
        assert_eq!(m.ids(), ["b", "c"]);
    }

    #[test]
    fn the_jar_keeps_cookies_and_honors_expiry() {
        let mut jar = Jar::default();
        let now = http_date("Mon, 07 Dec 2026 12:00:00 GMT").unwrap();
        jar.set("_xsrf=2|a|b|1; Path=/user/alice/; HttpOnly", now);
        jar.set("username-h-1=\"2|1:0|x\"; Path=/; Max-Age=100", now);
        jar.set("other=1; Expires=Tue, 08 Dec 2026 12:00:00 GMT", now);
        jar.set("junk", now);
        jar.set("=nameless", now);
        assert_eq!(jar.get("_xsrf"), Some("2|a|b|1"));
        assert_eq!(
            jar.header().unwrap().to_str().unwrap(),
            "_xsrf=2|a|b|1; other=1; username-h-1=\"2|1:0|x\""
        );
        // Deleted by Max-Age of 0, by a past Expires, and Max-Age wins.
        jar.set("other=; Max-Age=0", now);
        assert_eq!(jar.get("other"), None);
        jar.set("_xsrf=; Expires=Thu, 01 Jan 1970 00:00:00 GMT", now);
        assert_eq!(jar.get("_xsrf"), None);
        jar.set(
            "a=1; Max-Age=60; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
            now,
        );
        assert_eq!(jar.get("a"), Some("1"));
        jar.set("a=1; Max-Age=-1", now);
        assert_eq!(jar.get("a"), None);
    }

    #[test]
    fn http_dates_parse() {
        assert_eq!(http_date("Thu, 01 Jan 1970 00:00:00 GMT"), Some(0));
        assert_eq!(
            http_date("Sun, 06 Nov 1994 08:49:37 GMT"),
            Some(784_111_777)
        );
        assert_eq!(http_date("Sun, 06-Nov-94 08:49:37 GMT"), Some(784_111_777));
        assert_eq!(http_date("tomorrow"), None);
    }

    #[test]
    fn form_values_are_encoded() {
        assert_eq!(form_encode("pw"), "pw");
        assert_eq!(form_encode("a b&c=d+é%"), "a+b%26c%3Dd%2B%C3%A9%25");
    }
}
