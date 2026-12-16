//! Authentication as `jupyter_server` does it: the token in an
//! `Authorization: token` header or a `?token=` parameter, or a signed
//! login cookie set when a token-authenticated request arrives without one,
//! plus the `/login` and `/logout` pages and the `_xsrf` check for
//! cookie-authenticated requests that change state.
//!
//! Cookies use tornado's formats, so their shape matches what browsers get
//! from `jupyter_server`: the login cookie is a version 2 signed value
//! (`2|1:0|10:<time>|<name>|<base64 value>|<hex HMAC-SHA256>`) and `_xsrf`
//! is `2|<mask>|<masked token>|<time>`.

use crate::routes::{origin_allowed, HttpError};
use crate::AppState;
use axum::body::Body;
use axum::extract::{OriginalUri, Query, State};
use axum::http::{header, Extensions, HeaderMap, HeaderValue, Method, Request, StatusCode};
use axum::middleware::Next;
use axum::response::{Html, IntoResponse, Response};
use axum::routing::get;
use axum::{Form, Router};
use base64::Engine;
use hmac::{Hmac, KeyInit, Mac};
use serde::Deserialize;
use sha2::Sha256;
use std::path::Path;

/// Cookies set here expire after 30 days and signed values are accepted
/// for 31, tornado's defaults.
const COOKIE_DAYS: i64 = 30;
const MAX_AGE_DAYS: i64 = 31;

// ----- cookie secret ----------------------------------------------------------

/// The key cookies are signed with. Read from `path` (`jupyter_cookie_secret`
/// in the runtime dir by default, the file `jupyter_server` uses), or
/// generated and written there with owner-only permissions, so a restart
/// keeps browsers logged in. The signing key is derived from the file the
/// way `jupyter_server` derives it with no password configured. If the
/// file cannot be written, the key lives for this process only.
pub fn load_cookie_secret(path: &Path) -> Vec<u8> {
    let key = match std::fs::read(path) {
        Ok(k) if !k.is_empty() => k,
        read => {
            let key = generate_key();
            // A missing file is created without replacing, so two servers
            // starting together agree on one key; an empty one is replaced.
            let exclusive = read.is_err();
            match write_private(path, &key, exclusive) {
                Ok(None) => {
                    tracing::info!("wrote cookie secret to {}", path.display());
                    key
                }
                Ok(Some(theirs)) => theirs,
                Err(e) => {
                    tracing::warn!(
                        "cannot write cookie secret to {}: {e}; logins will not survive a restart",
                        path.display()
                    );
                    key
                }
            }
        }
    };
    hmac_sha256(&key, b"").to_vec()
}

fn generate_key() -> Vec<u8> {
    let mut raw = [0u8; 32];
    getrandom::fill(&mut raw).expect("system random source");
    let mut key = base64::engine::general_purpose::STANDARD
        .encode(raw)
        .into_bytes();
    key.push(b'\n');
    key
}

/// Write `bytes` to `path`, mode 0600, through a synced temp file in the
/// same directory that is renamed into place, so the file is never seen
/// half-written and a symlink planted at `path` is replaced, not written
/// through. With `exclusive`, an existing file is kept: its contents are
/// returned if another process created it first.
fn write_private(path: &Path, bytes: &[u8], exclusive: bool) -> std::io::Result<Option<Vec<u8>>> {
    let dir = match path.parent() {
        Some(d) if !d.as_os_str().is_empty() => d,
        _ => Path::new("."),
    };
    std::fs::create_dir_all(dir)?;
    let mut builder = tempfile::Builder::new();
    builder.prefix(".jupyter_cookie_secret-").suffix(".tmp");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(std::fs::Permissions::from_mode(0o600));
    }
    let mut tmp = builder.tempfile_in(dir)?;
    std::io::Write::write_all(&mut tmp, bytes)?;
    tmp.as_file().sync_all()?;
    if exclusive {
        match tmp.persist_noclobber(path) {
            Ok(_) => {}
            Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists => {
                let theirs = std::fs::read(path)?;
                if theirs.is_empty() {
                    return Err(std::io::Error::other("another process left it empty"));
                }
                return Ok(Some(theirs));
            }
            Err(e) => return Err(e.error),
        }
    } else {
        tmp.persist(path).map_err(|e| e.error)?;
    }
    if let Ok(handle) = std::fs::File::open(dir) {
        let _ = handle.sync_all();
    }
    Ok(None)
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("hmac accepts any key length");
    mac.update(data);
    mac.finalize().into_bytes().into()
}

fn now() -> i64 {
    jiff::Timestamp::now().as_second()
}

// ----- signed values ----------------------------------------------------------

fn field(s: &str) -> String {
    format!("{}:{s}", s.len())
}

/// Tornado's `create_signed_value`, version 2.
fn sign(secret: &[u8], name: &str, value: &str, at: i64) -> String {
    let encoded = base64::engine::general_purpose::STANDARD.encode(value);
    let to_sign = format!(
        "2|{}|{}|{}|{}|",
        field("0"),
        field(&at.to_string()),
        field(name),
        field(&encoded)
    );
    let sig = hex::encode(hmac_sha256(secret, to_sign.as_bytes()));
    to_sign + &sig
}

/// Tornado's `decode_signed_value` for version 2: the value, if the
/// signature, name, and age check out.
fn verify(secret: &[u8], name: &str, signed: &str, at: i64) -> Option<String> {
    let rest = signed.strip_prefix("2|")?;
    let mut fields = Vec::with_capacity(4);
    let mut rest = rest;
    for _ in 0..4 {
        let (len, tail) = rest.split_once(':')?;
        let len: usize = len.parse().ok()?;
        let value = tail.get(..len)?;
        rest = tail.get(len..)?.strip_prefix('|')?;
        fields.push(value);
    }
    let to_sign = &signed[..signed.len() - rest.len()];
    let mut mac = Hmac::<Sha256>::new_from_slice(secret).ok()?;
    mac.update(to_sign.as_bytes());
    mac.verify_slice(&hex::decode(rest).ok()?).ok()?;
    let [_key_version, timestamp, cookie_name, value] = fields[..] else {
        return None;
    };
    let timestamp: i64 = timestamp.parse().ok()?;
    if cookie_name != name || timestamp < at - MAX_AGE_DAYS * 86400 {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(value)
        .ok()?;
    String::from_utf8(bytes).ok()
}

// ----- cookies ------------------------------------------------------------------

/// `username-<host>` with every other character a dash, as
/// `jupyter_server` names it, so servers on different ports of one host
/// keep separate logins.
pub fn login_cookie_name(headers: &HeaderMap) -> String {
    let host = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    format!("username-{host}")
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

/// A cookie from the request's `Cookie` headers, unquoted.
pub fn request_cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(';'))
        .find_map(|kv| {
            let (k, v) = kv.trim().split_once('=')?;
            (k == name).then(|| v.trim_matches('"').to_string())
        })
}

fn expires(days: i64) -> String {
    expires_at(jiff::Timestamp::now(), days)
}

/// The cookie `Expires` value `days` after `now`: an RFC 7231 IMF-fixdate,
/// such as `Sun, 01 Feb 2026 03:04:05 GMT`. A date out of range is clamped
/// to the nearest one that is in it.
fn expires_at(now: jiff::Timestamp, days: i64) -> String {
    jiff::SignedDuration::try_from_hours(days.saturating_mul(24))
        .and_then(|span| now.checked_add(span).ok())
        .unwrap_or(if days < 0 {
            jiff::Timestamp::MIN
        } else {
            jiff::Timestamp::MAX
        })
        .strftime("%a, %d %b %Y %H:%M:%S GMT")
        .to_string()
}

fn header_value(s: String) -> HeaderValue {
    HeaderValue::from_str(&s).expect("cookie is visible ASCII")
}

/// Whether the client reached the server over HTTPS. This server only
/// speaks plain HTTP, so that means through a TLS-terminating proxy, which
/// is believed only with `trust_xheaders` (tornado's `xheaders`).
pub(crate) fn is_https(state: &AppState, headers: &HeaderMap) -> bool {
    forwarded_https(state.trust_xheaders, headers)
}

/// [`is_https`] for a server whose `trust_xheaders` is `trust`.
pub(crate) fn forwarded_https(trust: bool, headers: &HeaderMap) -> bool {
    if !trust {
        return false;
    }
    let scheme = headers
        .get("x-scheme")
        .or_else(|| headers.get("x-forwarded-proto"))
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    // A chain of proxies appends; the last one is the nearest.
    scheme
        .rsplit(',')
        .next()
        .is_some_and(|s| s.trim().eq_ignore_ascii_case("https"))
}

/// The login cookie: HttpOnly, SameSite=Lax, scoped to `base_url`, and
/// `Secure` when the request came over HTTPS, as in `jupyter_server`.
/// `jupyter_server` sends no SameSite attribute; Lax keeps the cookie off
/// cross-site subrequests, which the XSRF check otherwise has to catch.
fn login_cookie(state: &AppState, headers: &HeaderMap) -> HeaderValue {
    let name = login_cookie_name(headers);
    let user = serde_json::json!({
        "username": uuid::Uuid::new_v4().simple().to_string(),
        "name": "Anonymous",
        "display_name": "Anonymous",
        "initials": "A",
        "color": null,
        "avatar_url": null,
    });
    let value = sign(&state.cookie_secret, &name, &user.to_string(), now());
    let secure = if is_https(state, headers) {
        "; Secure"
    } else {
        ""
    };
    header_value(format!(
        "{name}={value}; expires={}; HttpOnly; Path={}; SameSite=Lax{secure}",
        expires(COOKIE_DAYS),
        state.base_url
    ))
}

fn clear_cookie(name: &str, path: &str) -> HeaderValue {
    header_value(format!(
        "{name}=\"\"; expires={}; Path={path}",
        expires(-365)
    ))
}

fn has_login_cookie(state: &AppState, headers: &HeaderMap) -> bool {
    let name = login_cookie_name(headers);
    request_cookie(headers, &name)
        .and_then(|c| verify(&state.cookie_secret, &name, &c, now()))
        .is_some()
}

// ----- XSRF ---------------------------------------------------------------------

/// A new `_xsrf` cookie value: 16 random bytes, masked, in tornado's
/// version 2 format.
fn new_xsrf() -> String {
    let mut bytes = [0u8; 20];
    getrandom::fill(&mut bytes).expect("system random source");
    let (mask, token) = bytes.split_at(4);
    let masked: Vec<u8> = token
        .iter()
        .zip(mask.iter().cycle())
        .map(|(t, m)| t ^ m)
        .collect();
    format!("2|{}|{}|{}", hex::encode(mask), hex::encode(masked), now())
}

/// The raw token of an `_xsrf` value, as tornado reads it: version 2 is
/// `2|<4-byte mask>|<masked token>|<time>`, other numbered versions are
/// refused, and anything else is a version 1 token, hex or verbatim.
fn decode_xsrf(v: &str) -> Option<Vec<u8>> {
    let numbered = v.split_once('|').is_some_and(|(n, _)| {
        !n.starts_with('0') && !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())
    });
    let token = if let Some(rest) = v.strip_prefix("2|") {
        let [mask, masked, time] = rest.split('|').collect::<Vec<_>>()[..] else {
            return None;
        };
        time.parse::<i64>().ok()?;
        let mask = hex::decode(mask).ok().filter(|m| m.len() == 4)?;
        hex::decode(masked)
            .ok()?
            .iter()
            .zip(mask.iter().cycle())
            .map(|(t, m)| t ^ m)
            .collect()
    } else if numbered {
        return None;
    } else {
        hex::decode(v).unwrap_or_else(|_| v.as_bytes().to_vec())
    };
    (!token.is_empty()).then_some(token)
}

/// A `Set-Cookie` for a new `_xsrf` cookie, when the request carries no
/// usable one.
pub(crate) fn xsrf_cookie(state: &AppState, headers: &HeaderMap) -> Option<HeaderValue> {
    xsrf_for_page(state, headers).1
}

/// The `_xsrf` cookie to put in a page, and a `Set-Cookie` for it when the
/// request did not carry a usable one.
fn xsrf_for_page(state: &AppState, headers: &HeaderMap) -> (String, Option<HeaderValue>) {
    if let Some(v) = request_cookie(headers, "_xsrf").filter(|v| decode_xsrf(v).is_some()) {
        return (v, None);
    }
    let v = new_xsrf();
    let cookie = header_value(format!(
        "_xsrf={v}; expires={}; Path={}",
        expires(COOKIE_DAYS),
        state.base_url
    ));
    (v, Some(cookie))
}

/// Tornado's `check_xsrf_cookie`: the `_xsrf` argument, or the
/// `X-XSRFToken` or `X-CSRFToken` header, must carry the token in the
/// `_xsrf` cookie. A cross-origin request fails first, with 404.
fn check_xsrf(
    state: &AppState,
    headers: &HeaderMap,
    query: Option<&str>,
    form: Option<&str>,
) -> Result<(), HttpError> {
    if !origin_allowed(state, headers) {
        return Err(HttpError(404, "Not Found".into()));
    }
    let header = |n: &str| {
        headers
            .get(n)
            .and_then(|v| v.to_str().ok())
            .map(String::from)
    };
    // Each source in turn, an empty one counting as absent, as tornado's
    // `or` chain does (#488).
    let nonempty = |v: Option<String>| v.filter(|v| !v.is_empty());
    let sent = nonempty(form.map(String::from))
        .or_else(|| nonempty(query_param(query, "_xsrf")))
        .or_else(|| nonempty(header("x-xsrftoken")))
        .or_else(|| nonempty(header("x-csrftoken")))
        .ok_or_else(|| HttpError(403, "'_xsrf' argument missing from POST".into()))?;
    let sent = decode_xsrf(&sent)
        .ok_or_else(|| HttpError(403, "'_xsrf' argument has invalid format".into()))?;
    let expected = request_cookie(headers, "_xsrf").and_then(|c| decode_xsrf(&c));
    if expected.is_some_and(|e| constant_time_eq(&e, &sent)) {
        Ok(())
    } else {
        Err(HttpError(
            403,
            "XSRF cookie does not match POST argument".into(),
        ))
    }
}

/// Compares secrets without stopping at the first difference, so response
/// timing does not reveal how much of a guess was right. The kernel
/// provider socket's `hello` compares its token with it too (#983).
pub(crate) fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Whether `sent` is the server's token.
fn token_matches(expected: &str, sent: Option<&str>) -> bool {
    sent.is_some_and(|s| constant_time_eq(s.as_bytes(), expected.as_bytes()))
}

// ----- identifying a request ------------------------------------------------------

/// How a request authenticated.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Via {
    Token,
    Cookie,
    /// An allowed tailnet login or tag, from `tailscale serve` or `tailscale
    /// whois` ([`crate::tailscale`]). Checked like the cookie: XSRF and
    /// `Origin`, except that a program's request ([`CLIENT_HEADER`], no
    /// `Origin`) needs no XSRF token.
    Tailnet,
}

fn query_param(query: Option<&str>, name: &str) -> Option<String> {
    form_urlencoded::parse(query?.as_bytes())
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.into_owned())
}

/// `uri` with the value of any `token` query parameter replaced by
/// `[secret]`, so request logs do not leak it (`jupyter_server`'s
/// `_scrub_uri`).
pub(crate) fn scrub_uri(uri: &axum::http::Uri) -> String {
    let Some(query) = uri.query() else {
        return uri.to_string();
    };
    let scrubbed: Vec<String> = query
        .split('&')
        .map(|pair| match pair.split_once('=') {
            Some(("token", _)) => "token=[secret]".to_string(),
            _ => pair.to_string(),
        })
        .collect();
    format!("{}?{}", uri.path(), scrubbed.join("&"))
}

/// `?token=`, else `Authorization: token <t>` (or `bearer`).
fn sent_token(headers: &HeaderMap, query: Option<&str>) -> Option<String> {
    query_param(query, "token")
        .filter(|t| !t.is_empty())
        .or_else(|| {
            let v = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
            let (scheme, rest) = v.split_once(char::is_whitespace)?;
            (scheme.eq_ignore_ascii_case("token") || scheme.eq_ignore_ascii_case("bearer"))
                .then(|| rest.trim().to_string())
        })
}

/// Whether the request sends `expected` as its token.
pub(crate) fn sends_token(expected: &str, headers: &HeaderMap, query: Option<&str>) -> bool {
    token_matches(expected, sent_token(headers, query).as_deref())
}

/// A correct token wins over the cookie, as in `jupyter_server`, and the
/// cookie over a tailnet login, which is considered only when `tailnet`
/// gives the request's method and extensions (for the peer address);
/// `None` when none authenticates. Only meaningful when auth is on.
pub fn identify(
    state: &AppState,
    headers: &HeaderMap,
    query: Option<&str>,
    tailnet: Option<(&Method, &Extensions)>,
) -> Option<Via> {
    let expected = state.token.as_deref()?;
    if sends_token(expected, headers, query) {
        return Some(Via::Token);
    }
    if has_login_cookie(state, headers) {
        return Some(Via::Cookie);
    }
    let (method, ext) = tailnet?;
    tailnet_login(state, method, headers, ext).then_some(Via::Tailnet)
}

/// Whether the request comes from an allowed tailnet identity, and may
/// use it: a login named by `tailscale serve`, or a login or tag that
/// `tailscale whois` gave for the peer address ([`add_whois_peer`]). The
/// identity rides on every request from the device, so:
///
/// - Not with the `Host` check off, where a DNS-rebinding page could reach
///   the server through `tailscale serve` as its visitor. `run_with`
///   refuses that combination; this keeps it refused for embedders.
/// - Not on another site's subresource requests (`<script>`, `<img>`,
///   no-cors `fetch`), which send no `Origin`: `Sec-Fetch-Site` must be
///   `same-origin` or `none`, except for a top-level navigation, which
///   the SameSite=Lax login cookie also goes with (GET and HEAD only).
/// - A request without `Sec-Fetch-Site` (plain HTTP, where browsers don't
///   send it, or a non-browser client) gets it only as a same-origin
///   HTTPS websocket handshake, or as a [`tailnet_client`] request.
pub(crate) fn tailnet_login(
    state: &AppState,
    method: &Method,
    headers: &HeaderMap,
    ext: &Extensions,
) -> bool {
    tailnet_user(state, method, headers, ext).is_some()
}

/// The name [`tailnet_login`] lets in: the login, or for a tagged device
/// its allowed tags.
pub(crate) fn tailnet_user(
    state: &AppState,
    method: &Method,
    headers: &HeaderMap,
    ext: &Extensions,
) -> Option<String> {
    if state.allow_remote_access {
        return None;
    }
    let fetch = |name: &str| headers.get(name).and_then(|v| v.to_str().ok());
    let site_ok = match fetch("sec-fetch-site") {
        Some("same-origin" | "none") => true,
        // Browsers send Fetch Metadata only to HTTPS origins, and without
        // it another site's `<script>` or `<img>` looks like ours. Only
        // `tailscale serve` over HTTPS, then; other clients use the token.
        // A websocket handshake always carries `Origin`, which some
        // browsers send there instead, so a same-origin HTTPS one will do.
        // A program's handshake may carry a same-origin `Origin` of either
        // scheme (some libraries add one) with the client header, which a
        // browser's `WebSocket` can't set.
        None => {
            tailnet_client(headers)
                || (is_websocket_upgrade(headers)
                    && same_origin(headers)
                    && headers
                        .get(header::ORIGIN)
                        .and_then(|v| v.to_str().ok())
                        .is_some_and(|o| {
                            o.starts_with("https://")
                                || (o.starts_with("http://") && has_client_header(headers))
                        }))
        }
        Some(_) => {
            safe_method(method)
                && fetch("sec-fetch-mode") == Some("navigate")
                && fetch("sec-fetch-dest") == Some("document")
        }
    };
    if !site_ok {
        return None;
    }
    if crate::tailscale::allowed_login(&state.tailnet_allow, headers, ext) {
        let login = headers.get(crate::tailscale::USER_LOGIN)?.to_str().ok()?;
        return Some(login.trim().to_string());
    }
    ext.get::<crate::tailscale::Peer>()
        .filter(|p| p.allowed(&state.tailnet_allow))
        .map(|p| p.name(&state.tailnet_allow))
}

/// Who a request let in by tailnet identity is, as a request extension:
/// `/api/me` answers with it, and document rooms credit edits to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailnetUser(pub String);

/// Adds the [`TailnetUser`] extension to a request from an allowed tailnet
/// identity ([`tailnet_user`]), however it authenticated, so a browser
/// that also holds the login cookie is still named by its identity.
/// Records the name on the request's log span (debug level) and logs it at
/// info level the first time it is seen.
fn add_tailnet_user(state: &AppState, req: &mut Request<Body>) {
    let Some(name) = tailnet_user(state, req.method(), req.headers(), req.extensions()) else {
        return;
    };
    tracing::Span::current().record("who", name.as_str());
    let mut seen = state.tailnet_seen.lock().unwrap_or_else(|e| e.into_inner());
    if !seen.contains(&name) {
        if seen.len() >= 1024 {
            seen.clear();
        }
        tracing::info!("named by tailnet identity: {name}");
        seen.insert(name.clone());
    }
    drop(seen);
    req.extensions_mut().insert(TailnetUser(name));
}

/// The header an app or other program sends to use a tailnet identity
/// without Fetch Metadata. Any non-empty value, such as its name.
pub const CLIENT_HEADER: &str = "ganymede-client";

/// A request from a program rather than a web page: it sends
/// [`CLIENT_HEADER`] and no `Origin` or `Sec-Fetch-Site`. A page on
/// another site can't send it: a custom header makes the browser send
/// `Origin` and ask first (CORS), and `<script>`, `<img>` and forms can't
/// set headers. So it also stands in for the XSRF token.
fn tailnet_client(headers: &HeaderMap) -> bool {
    !headers.contains_key(header::ORIGIN)
        && !headers.contains_key("sec-fetch-site")
        && has_client_header(headers)
}

fn has_client_header(headers: &HeaderMap) -> bool {
    headers
        .get(CLIENT_HEADER)
        .is_some_and(|v| !v.as_bytes().iter().all(u8::is_ascii_whitespace))
}

/// With `[tailscale] whois` on, looks up who owns the peer address of a
/// request from the tailnet, and adds the answer as a
/// [`crate::tailscale::Peer`] extension for [`tailnet_login`]. Also for a
/// request with the token or login cookie, so it is named
/// ([`TailnetUser`]) like one let in by identity.
pub(crate) async fn add_whois_peer(state: &AppState, req: &mut Request<Body>) {
    let Some(whois) = &state.tailnet_whois else {
        return;
    };
    if state.token.is_none() || state.allow_remote_access {
        return;
    }
    let Some(axum::extract::ConnectInfo(peer)) = req
        .extensions()
        .get::<axum::extract::ConnectInfo<std::net::SocketAddr>>()
    else {
        return;
    };
    let ip = peer.ip();
    // Skip the lookup for requests that couldn't use an identity anyway,
    // such as a browser's over plain HTTP ([`tailnet_login`] decides).
    let headers = req.headers();
    let could_use = headers.contains_key("sec-fetch-site")
        || has_client_header(headers)
        || is_websocket_upgrade(headers);
    if !could_use || !crate::tailscale::is_tailnet_addr(ip) {
        return;
    }
    // A request the token or cookie already lets in waits on a lookup only
    // when its answer is used: from the server's own origin.
    if !same_origin(headers) {
        if let Some(expected) = state.token.as_deref() {
            if sends_token(expected, headers, req.uri().query()) || has_login_cookie(state, headers)
            {
                return;
            }
        }
    }
    if let Some(p) = whois.lookup(ip).await {
        req.extensions_mut().insert(p);
    }
}

fn is_websocket_upgrade(headers: &HeaderMap) -> bool {
    headers
        .get(header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
}

/// No `Origin`, or one whose host and port are the request's `Host`.
fn same_origin(headers: &HeaderMap) -> bool {
    let Some(origin) = headers.get(header::ORIGIN) else {
        return true;
    };
    let host = headers.get(header::HOST).and_then(|v| v.to_str().ok());
    match (origin.to_str().ok(), host) {
        (Some(o), Some(h)) => o.split_once("://").is_some_and(|(_, oh)| oh == h),
        _ => false,
    }
}

fn safe_method(m: &Method) -> bool {
    matches!(*m, Method::GET | Method::HEAD | Method::OPTIONS)
}

// ----- middleware ---------------------------------------------------------------

/// For a generic `--static-dir` app: its HTML pages get an `_xsrf` cookie
/// when the browser has none, as JupyterLab's page does, so an app signed
/// in by the login cookie can pass the XSRF check on requests that change
/// state. A request that carries no usable cookie is answered in full: its
/// `If-None-Match` and `If-Modified-Since` are dropped, because a 304 has
/// no `Content-Type` and would leave the page without the cookie once the
/// old one expired. An HTML page gets `Cache-Control: no-cache`, since
/// `ServeDir` sends no `Cache-Control` and a browser may then reuse the
/// page by heuristic freshness without asking, so the cookie would never
/// come back; every load revalidates instead. A `Cache-Control` from
/// `static_headers` still wins: that layer runs after this one and
/// replaces the header. Other files are left as `ServeDir` sends them.
pub(crate) async fn static_page(
    State(state): State<AppState>,
    mut req: Request<Body>,
    next: Next,
) -> Response {
    let cookie = xsrf_cookie(&state, req.headers());
    if cookie.is_some() {
        req.headers_mut().remove(header::IF_NONE_MATCH);
        req.headers_mut().remove(header::IF_MODIFIED_SINCE);
    }
    let mut resp = next.run(req).await;
    let html = resp
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|t| t.starts_with("text/html"));
    if html {
        resp.headers_mut()
            .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
        if let Some(c) = cookie {
            resp.headers_mut().append(header::SET_COOKIE, c);
        }
    }
    resp
}

/// For the REST API and websockets: 403 without a token or login cookie.
/// Requests that change state and did not send the token must pass the
/// XSRF check, which `jupyter_server` runs before deciding who the user
/// is. A token-authenticated request without a login cookie gets one.
pub(crate) async fn api(State(state): State<AppState>, req: Request<Body>, next: Next) -> Response {
    api_with(state, req, next, true).await
}

/// [`api`], letting in an allowed tailnet login only when `tailnet` is
/// true: `/mcp` passes false, so agents need a token there.
pub(crate) async fn api_with(
    state: AppState,
    mut req: Request<Body>,
    next: Next,
    tailnet: bool,
) -> Response {
    if state.token.is_none() {
        // As in `jupyter_server`, a request that is not token-authenticated
        // still needs the XSRF token to change state, so other sites
        // cannot drive a server with auth off.
        if !safe_method(req.method()) {
            if let Err(e) = check_xsrf(&state, req.headers(), req.uri().query(), None) {
                return e.into_response();
            }
        }
        return next.run(req).await;
    }
    if tailnet {
        add_whois_peer(&state, &mut req).await;
    }
    let headers = req.headers();
    let via = identify(
        &state,
        headers,
        req.uri().query(),
        tailnet.then(|| (req.method(), req.extensions())),
    );
    let xsrf_exempt =
        via == Some(Via::Token) || (via == Some(Via::Tailnet) && tailnet_client(headers));
    if !xsrf_exempt && !safe_method(req.method()) {
        if let Err(e) = check_xsrf(&state, headers, req.uri().query(), None) {
            return e.into_response();
        }
    }
    match via {
        None => {
            let name = login_cookie_name(headers);
            let mut resp = HttpError(403, "Forbidden".into()).into_response();
            if request_cookie(headers, &name).is_some() {
                resp.headers_mut()
                    .append(header::SET_COOKIE, clear_cookie(&name, &state.base_url));
            }
            resp
        }
        // `tailscale serve` adds the identity to every request from the
        // device, credentials or not, so `allow_origins` (meant for the
        // cookie, which needs `allow_credentials`) doesn't apply: only the
        // server's own pages may use it.
        Some(Via::Tailnet) => {
            if !same_origin(headers) {
                return HttpError(404, "Not Found".into()).into_response();
            }
            add_tailnet_user(&state, &mut req);
            next.run(req).await
        }
        Some(Via::Cookie) => {
            if !origin_allowed(&state, headers) {
                return HttpError(404, "Not Found".into()).into_response();
            }
            if tailnet && same_origin(headers) {
                add_tailnet_user(&state, &mut req);
            }
            next.run(req).await
        }
        Some(Via::Token) => {
            let set = (!has_login_cookie(&state, headers)).then(|| login_cookie(&state, headers));
            if tailnet && same_origin(req.headers()) {
                add_tailnet_user(&state, &mut req);
            }
            let mut resp = next.run(req).await;
            if let Some(c) = set {
                resp.headers_mut().append(header::SET_COOKIE, c);
            }
            resp
        }
    }
}

/// For `/machines/{id}/`: the mount attaches a machine's credential, so
/// it serves only this server's own page session ([`Via::Token`] or
/// [`Via::Cookie`], from a loopback peer only), checked as [`api`] checks them.
/// Never a tailnet identity, and never the MCP token, which is not this
/// server's token. With auth off nobody is the page's own session, so
/// the mount is refused.
#[cfg(feature = "gateway")]
pub(crate) async fn mount(
    State(state): State<AppState>,
    req: Request<Body>,
    next: Next,
) -> Response {
    if state.token.is_none() {
        return HttpError(403, "Forbidden".into()).into_response();
    }
    // Only from a loopback peer, whichever credential it holds: a login
    // cookie is easy to get with the token (any token request is given
    // one), so it can't be allowed from where the token is not. A peer
    // that isn't known counts as not loopback. No tailnet identity is
    // considered, so `identify` is `Token`, `Cookie` or nothing.
    let loopback = req
        .extensions()
        .get::<axum::extract::ConnectInfo<std::net::SocketAddr>>()
        .is_some_and(|axum::extract::ConnectInfo(peer)| peer.ip().to_canonical().is_loopback());
    if !loopback {
        return HttpError(403, "Forbidden".into()).into_response();
    }
    api_with(state, req, next, false).await
}

/// For every route: 403 when `Host` is not a loopback address or a name in
/// `local_hostnames`, unless remote access is allowed. This is
/// `jupyter_server`'s `check_host`, which stops DNS rebinding: a page whose
/// name resolves to 127.0.0.1 is same-origin with itself, so only the
/// `Host` header shows the request is not meant for this server.
pub(crate) async fn check_host(
    State(state): State<AppState>,
    req: Request<Body>,
    next: Next,
) -> Response {
    if host_allowed(&state, req.headers()) {
        next.run(req).await
    } else {
        HttpError(403, "Forbidden".into()).into_response()
    }
}

fn host_allowed(state: &AppState, headers: &HeaderMap) -> bool {
    if state.allow_remote_access {
        return true;
    }
    let Some(host) = headers.get(header::HOST) else {
        return true;
    };
    let Ok(host) = host.to_str() else {
        return false;
    };
    let name = match host.strip_prefix('[') {
        Some(rest) => match rest.split_once(']') {
            Some((name, "")) => name,
            Some((name, port)) if port.strip_prefix(':').is_some_and(is_port) => name,
            _ => return false,
        },
        None => match host.rsplit_once(':') {
            Some((name, port)) if is_port(port) => name,
            _ => host,
        },
    };
    // An address can't be rebound the way a name can, so a listed one
    // (the server's own tailnet address, say) is safe to accept.
    let listed = || {
        state
            .local_hostnames
            .iter()
            .any(|h| h.eq_ignore_ascii_case(name))
    };
    match name.parse::<std::net::IpAddr>() {
        Ok(addr) => {
            addr.is_loopback()
                || state
                    .local_hostnames
                    .iter()
                    .any(|h| h.parse::<std::net::IpAddr>() == Ok(addr))
        }
        Err(_) => listed(),
    }
}

fn is_port(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// For HTML pages: unauthenticated GETs go to the login page with a
/// `next` back here, and anything else gets 403.
/// The page sees how the request authenticated as a [`Via`] extension.
pub(crate) async fn page(
    State(state): State<AppState>,
    mut req: Request<Body>,
    next: Next,
) -> Response {
    if state.token.is_none() {
        return next.run(req).await;
    }
    add_whois_peer(&state, &mut req).await;
    if let Some(via) = identify(
        &state,
        req.headers(),
        req.uri().query(),
        Some((req.method(), req.extensions())),
    ) {
        req.extensions_mut().insert(via);
        add_tailnet_user(&state, &mut req);
        return next.run(req).await;
    }
    if !matches!(*req.method(), Method::GET | Method::HEAD) {
        return HttpError(403, "Forbidden".into()).into_response();
    }
    let uri = original_uri(&req);
    let next_url: String = form_urlencoded::Serializer::new(String::new())
        .append_pair("next", &uri)
        .finish();
    redirect(&format!("{}login?{next_url}", state.base_url))
}

/// A page URL with a correct `?token=` sets the login cookie and redirects
/// to the same URL without the token, so it does not stay in the address
/// bar or history. API paths, `/files/` and `/nbconvert/` downloads and
/// websocket upgrades
/// keep the parameter: a client without a cookie jar, such as `curl`,
/// would lose its token to the redirect.
pub(crate) async fn strip_token(
    State(state): State<AppState>,
    req: Request<Body>,
    next: Next,
) -> Response {
    let Some(expected) = state.token.as_deref() else {
        return next.run(req).await;
    };
    let path = req.uri().path();
    let api = path == "/api"
        || path.starts_with("/api/")
        || path.starts_with("/lab/api/")
        || path.starts_with("/files/")
        || path.starts_with("/nbconvert/")
        || path.starts_with("/machines/");
    if api
        || !matches!(*req.method(), Method::GET | Method::HEAD)
        || req.headers().contains_key(header::UPGRADE)
        || !token_matches(expected, query_param(req.uri().query(), "token").as_deref())
    {
        return next.run(req).await;
    }
    let uri = original_uri(&req);
    let (path, query) = uri.split_once('?').unwrap_or((&uri, ""));
    let kept: Vec<(String, String)> = form_urlencoded::parse(query.as_bytes())
        .filter(|(k, _)| k != "token")
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    let location = if kept.is_empty() {
        path.to_string()
    } else {
        let q = form_urlencoded::Serializer::new(String::new())
            .extend_pairs(kept)
            .finish();
        format!("{path}?{q}")
    };
    let mut resp = redirect(&location);
    if !has_login_cookie(&state, req.headers()) {
        resp.headers_mut()
            .append(header::SET_COOKIE, login_cookie(&state, req.headers()));
    }
    resp
}

/// The request's path and query before any `base_url` nesting stripped it.
fn original_uri(req: &Request<Body>) -> String {
    let uri = req
        .extensions()
        .get::<OriginalUri>()
        .map(|o| &o.0)
        .unwrap_or(req.uri());
    uri.path_and_query()
        .map(|p| p.as_str().to_string())
        .unwrap_or_else(|| "/".into())
}

fn redirect(location: &str) -> Response {
    (
        StatusCode::FOUND,
        [(header::LOCATION, header_value(location.to_string()))],
    )
        .into_response()
}

// ----- login and logout pages ---------------------------------------------------

/// Largest `/login` form body. It holds a token, `_xsrf` and `next`, and
/// is read before the XSRF check, so it gets this or `max_body_size`,
/// whichever is smaller.
const LOGIN_BODY_LIMIT: usize = 64 * 1024;

pub fn router(state: AppState) -> Router {
    let login_limit = LOGIN_BODY_LIMIT.min(state.max_body_size);
    Router::new()
        .route(
            "/login",
            get(login_form)
                .post(login)
                .layer(axum::extract::DefaultBodyLimit::max(login_limit)),
        )
        .route("/logout", get(logout))
        .with_state(state)
}

#[derive(Deserialize, Default)]
struct NextQuery {
    next: Option<String>,
}

#[derive(Deserialize, Default)]
struct LoginForm {
    password: Option<String>,
    next: Option<String>,
    _xsrf: Option<String>,
}

/// `next` if it is a path under `base_url`, else `base_url`. Unlike
/// `jupyter_server`, full URLs are never followed, even to allowed origins.
/// Browsers drop tabs and newlines from a URL before parsing it, so
/// `/\t/evil.example` would become `//evil.example`: control characters
/// and whitespace are refused outright (CVE-2023-39968 in jupyter_server).
fn safe_next(state: &AppState, next: Option<&str>) -> String {
    let base = &state.base_url;
    match next {
        Some(n)
            if !n.chars().any(|c| c.is_control() || c.is_whitespace())
                && !n.contains(':')
                && !n.contains('\\')
                && !n.starts_with("//")
                && format!("{n}/").starts_with(base.as_str()) =>
        {
            n.to_string()
        }
        Some(n) => {
            tracing::warn!("not allowing login redirect to {n:?}");
            base.clone()
        }
        None => base.clone(),
    }
}

async fn login_form(
    State(state): State<AppState>,
    Query(q): Query<NextQuery>,
    headers: HeaderMap,
) -> Response {
    // A tailnet login still gets the form, so it can sign in with the
    // token when it wants the token's reach (`allow_origins`, `/mcp`).
    if state.token.is_none() || identify(&state, &headers, None, None).is_some() {
        return redirect(&safe_next(&state, q.next.as_deref()));
    }
    render_login(&state, &headers, q.next.as_deref(), StatusCode::OK, None)
}

async fn login(
    State(state): State<AppState>,
    Query(q): Query<NextQuery>,
    headers: HeaderMap,
    Form(form): Form<LoginForm>,
) -> Response {
    let next = form.next.as_deref().or(q.next.as_deref());
    let Some(token) = state.token.as_deref() else {
        return redirect(&safe_next(&state, next));
    };
    if let Err(e) = check_xsrf(&state, &headers, None, form._xsrf.as_deref()) {
        return (StatusCode::from_u16(e.0).unwrap(), e.1).into_response();
    }
    if !token_matches(token, form.password.as_deref()) {
        return render_login(
            &state,
            &headers,
            next,
            StatusCode::UNAUTHORIZED,
            Some("Invalid credentials"),
        );
    }
    tracing::info!("browser logged in");
    let mut resp = redirect(&safe_next(&state, next));
    resp.headers_mut()
        .append(header::SET_COOKIE, login_cookie(&state, &headers));
    resp
}

fn render_login(
    state: &AppState,
    headers: &HeaderMap,
    next: Option<&str>,
    status: StatusCode,
    error: Option<&str>,
) -> Response {
    let (xsrf, set) = xsrf_for_page(state, headers);
    let next = next.unwrap_or(&state.base_url);
    let query = form_urlencoded::Serializer::new(String::new())
        .append_pair("next", next)
        .finish();
    let action = format!("{}login?{query}", state.base_url);
    let esc = crate::lab::html_escape;
    let error = error
        .map(|e| format!("<p class=\"error\">{}</p>", esc(e)))
        .unwrap_or_default();
    let html = format!(
        "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>Ganymede login</title>\
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\
<style>body{{font-family:system-ui,sans-serif;max-width:24rem;margin:4rem auto;padding:0 1rem}}\
input{{font:inherit;padding:.4rem;margin:.3rem 0;width:100%;box-sizing:border-box}}.error{{color:#b00}}</style>\
</head><body><h1>Ganymede</h1>{error}<form action=\"{}\" method=\"post\">\
<input type=\"hidden\" name=\"_xsrf\" value=\"{}\"/>\
<label for=\"password_input\">Token</label>\
<input type=\"password\" name=\"password\" id=\"password_input\" autofocus>\
<input type=\"submit\" value=\"Log in\"></form>\
<p>The token is in the URL the server printed when it started.</p></body></html>\n",
        esc(&action),
        esc(&xsrf),
    );
    let mut resp = (status, Html(html)).into_response();
    if let Some(c) = set {
        resp.headers_mut().append(header::SET_COOKIE, c);
    }
    resp
}

async fn logout(State(state): State<AppState>, ext: Extensions, headers: HeaderMap) -> Response {
    let name = login_cookie_name(&headers);
    let message = if state.token.is_some() && tailnet_login(&state, &Method::GET, &headers, &ext) {
        "Logged out, but your tailnet login is allowed in, so you are still signed in. \
         Remove it from [tailscale] allow and restart the server to keep it out."
    } else if state.token.is_some() {
        "Successfully logged out."
    } else {
        "Cannot log out. Authentication is disabled."
    };
    let html = format!(
        "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>Ganymede</title></head>\
<body><p>{message}</p><p><a href=\"{}login\">Log in again</a></p></body></html>\n",
        crate::lab::html_escape(&state.base_url)
    );
    let mut resp = Html(html).into_response();
    resp.headers_mut()
        .append(header::SET_COOKIE, clear_cookie(&name, &state.base_url));
    if let Some(c) = xsrf_cookie(&state, &headers) {
        resp.headers_mut().append(header::SET_COOKIE, c);
    }
    if state.base_url != "/" {
        resp.headers_mut()
            .append(header::SET_COOKIE, clear_cookie(&name, "/"));
    }
    resp
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The cookie `Expires` format, as chrono wrote it before the port to
    /// jiff: English names, a zero-padded day, GMT.
    #[test]
    fn expires_is_an_imf_fixdate() {
        let at = |s: &str| s.parse::<jiff::Timestamp>().unwrap();
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), 0),
            "Fri, 02 Jan 2026 03:04:05 GMT"
        );
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), 30),
            "Sun, 01 Feb 2026 03:04:05 GMT"
        );
        assert_eq!(
            expires_at(at("2026-11-17T23:59:59Z"), 30),
            "Thu, 17 Dec 2026 23:59:59 GMT"
        );
        assert_eq!(
            expires_at(at("2027-03-09T00:00:00Z"), 30),
            "Thu, 08 Apr 2027 00:00:00 GMT"
        );
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), -365),
            "Thu, 02 Jan 2025 03:04:05 GMT"
        );
        // A silly number of days clamps, not panics.
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), i64::MAX),
            jiff::Timestamp::MAX
                .strftime("%a, %d %b %Y %H:%M:%S GMT")
                .to_string()
        );
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), i64::MIN),
            jiff::Timestamp::MIN
                .strftime("%a, %d %b %Y %H:%M:%S GMT")
                .to_string()
        );
        // In range for hours, out of range for the date.
        assert_eq!(
            expires_at(at("2026-01-02T03:04:05Z"), 10_000_000),
            jiff::Timestamp::MAX
                .strftime("%a, %d %b %Y %H:%M:%S GMT")
                .to_string()
        );
    }

    #[test]
    fn now_is_unix_seconds() {
        let before = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let t = now();
        assert!(t >= before && t <= before + 5, "{t} vs {before}");
    }

    #[test]
    fn request_logs_hide_the_token() {
        let scrub = |u: &str| scrub_uri(&u.parse().unwrap());
        assert_eq!(
            scrub("/api/kernels?token=abc&x=1"),
            "/api/kernels?token=[secret]&x=1"
        );
        assert_eq!(scrub("/lab?a=b&token=abc"), "/lab?a=b&token=[secret]");
        assert_eq!(scrub("/lab?tokens=abc"), "/lab?tokens=abc");
        assert_eq!(scrub("/api/status"), "/api/status");
    }

    #[test]
    fn token_compare() {
        assert!(token_matches("abc", Some("abc")));
        assert!(!token_matches("abc", Some("abd")));
        assert!(!token_matches("abc", Some("ab")));
        assert!(!token_matches("abc", None));
    }

    #[test]
    fn signed_values_round_trip_and_reject_tampering() {
        let s = sign(b"secret", "username-h", "{\"u\":1}", 1_000_000);
        assert!(s.starts_with("2|1:0|7:1000000|10:username-h|"), "{s}");
        assert_eq!(
            verify(b"secret", "username-h", &s, 1_000_000).as_deref(),
            Some("{\"u\":1}")
        );
        assert_eq!(verify(b"other", "username-h", &s, 1_000_000), None);
        assert_eq!(verify(b"secret", "username-x", &s, 1_000_000), None);
        assert_eq!(
            verify(b"secret", "username-h", &s, 1_000_000 + 32 * 86400),
            None
        );
        let tampered = s.replacen("7:1000000", "7:1000001", 1);
        assert_eq!(verify(b"secret", "username-h", &tampered, 1_000_000), None);
    }

    #[test]
    fn cookie_secret_is_created_once_and_reused() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("runtime/jupyter_cookie_secret");
        let first = load_cookie_secret(&file);
        let on_disk = std::fs::read(&file).unwrap();
        assert_eq!(on_disk.len(), 45);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&file).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        assert_eq!(load_cookie_secret(&file), first);
        // No temp files are left behind.
        assert_eq!(
            std::fs::read_dir(file.parent().unwrap()).unwrap().count(),
            1
        );

        // An empty file is replaced.
        std::fs::write(&file, b"").unwrap();
        let replaced = load_cookie_secret(&file);
        assert_ne!(replaced, first);
        assert_eq!(std::fs::read(&file).unwrap().len(), 45);
    }

    #[cfg(unix)]
    #[test]
    fn cookie_secret_is_not_written_through_a_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("target");
        std::fs::write(&target, b"").unwrap();
        let file = dir.path().join("jupyter_cookie_secret");
        std::os::unix::fs::symlink(&target, &file).unwrap();
        load_cookie_secret(&file);
        assert_eq!(std::fs::read(&target).unwrap(), b"");
        assert!(!std::fs::symlink_metadata(&file).unwrap().is_symlink());
        assert_eq!(std::fs::read(&file).unwrap().len(), 45);
    }

    #[test]
    fn concurrent_starts_agree_on_one_cookie_secret() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("jupyter_cookie_secret");
        let keys: Vec<Vec<u8>> = std::thread::scope(|s| {
            let handles: Vec<_> = (0..8)
                .map(|_| s.spawn(|| load_cookie_secret(&file)))
                .collect();
            handles.into_iter().map(|h| h.join().unwrap()).collect()
        });
        let on_disk = hmac_sha256(&std::fs::read(&file).unwrap(), b"").to_vec();
        assert!(keys.iter().all(|k| *k == on_disk));
    }

    #[test]
    fn signs_and_verifies_like_tornado() {
        // Made by tornado 6.5's `create_signed_value` with the key derived
        // from a secret file of 44 `0`s and a newline, as jupyter_server
        // 2.21 derives it.
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("jupyter_cookie_secret");
        std::fs::write(&file, format!("{}\n", "0".repeat(44))).unwrap();
        let secret = load_cookie_secret(&file);
        let theirs = "2|1:0|10:1700000000|10:username-h|24:eyJ1c2VybmFtZSI6ICJ1In0=|7ec2193852bd40061d43f81e9a5e318e863cecbe39869a7a24e20f8173d2123e";
        assert_eq!(
            verify(&secret, "username-h", theirs, 1_700_000_000).as_deref(),
            Some("{\"username\": \"u\"}")
        );
        assert_eq!(
            sign(
                &secret,
                "username-h",
                "{\"username\": \"u\"}",
                1_700_000_000
            ),
            theirs
        );
    }

    #[test]
    fn xsrf_tokens_unmask() {
        let v = new_xsrf();
        let raw = decode_xsrf(&v).unwrap();
        assert_eq!(raw.len(), 16);
        // Re-masked with a different mask, still the same token.
        let mask = [1u8, 2, 3, 4];
        let masked: Vec<u8> = raw
            .iter()
            .zip(mask.iter().cycle())
            .map(|(t, m)| t ^ m)
            .collect();
        let other = format!("2|{}|{}|0", hex::encode(mask), hex::encode(masked));
        assert_eq!(decode_xsrf(&other).unwrap(), raw);
        assert_eq!(decode_xsrf(&hex::encode(&raw)).unwrap(), raw);
        assert_eq!(decode_xsrf("plain").unwrap(), b"plain");
        for bad in [
            "2|00|00|0",
            "2|00000000||0",
            "2|00000000|00|x",
            "3|a|b|c",
            "",
        ] {
            assert_eq!(decode_xsrf(bad), None, "{bad}");
        }
    }

    #[test]
    fn cookie_names_follow_the_host() {
        let mut h = HeaderMap::new();
        h.insert(header::HOST, "127.0.0.1:8888".parse().unwrap());
        assert_eq!(login_cookie_name(&h), "username-127-0-0-1-8888");
        h.insert(
            header::COOKIE,
            "a=1; username-127-0-0-1-8888=\"2|x\"".parse().unwrap(),
        );
        assert_eq!(
            request_cookie(&h, "username-127-0-0-1-8888").as_deref(),
            Some("2|x")
        );
    }
}
