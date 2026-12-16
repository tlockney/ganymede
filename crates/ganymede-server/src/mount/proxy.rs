//! The router for `/machines/{id}/{*rest}`; see [`super`].

use crate::routes::HttpError;
use crate::routes::{FILES_CSP, PAGE_CSP};
use crate::AppState;
use axum::body::Body;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{FromRequest, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, Method};
use axum::response::{IntoResponse, Response};
use axum::routing::any;
use axum::Router;
use futures::SinkExt;
use futures::StreamExt;
use ganymede_gateway::mount::{route, ForwardError, Frame, Kind, Refused, Upstream};

pub(crate) fn router(state: AppState) -> Router {
    Router::new()
        .route("/machines/{id}/{*rest}", any(forward))
        .route_layer(axum::middleware::from_fn_with_state(
            state.clone(),
            crate::auth::mount,
        ))
        .with_state(state)
}

/// What follows `/machines/` in a request path, split at the id: the id and
/// the path after it, both as sent.
fn split(path: &str) -> Option<(&str, &str)> {
    path.strip_prefix("/machines/")?.split_once('/')
}

fn is_websocket(headers: &HeaderMap) -> bool {
    headers
        .get(header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
}

async fn forward(State(state): State<AppState>, req: Request) -> Response {
    let path = req.uri().path().to_string();
    let Some((id, rest)) = split(&path) else {
        return HttpError(404, "Not Found".into()).into_response();
    };
    let Some(machine) = state.machines.get(id) else {
        return HttpError(404, format!("No machine {id:?} is mounted")).into_response();
    };
    let kind = match route(rest) {
        Ok(k) => k,
        Err(Refused::Malformed) => return HttpError(400, "Bad path".into()).into_response(),
        Err(Refused::NotAllowed) => return HttpError(404, "Not Found".into()).into_response(),
    };
    let query = req.uri().query().map(String::from);
    // `base_url` ends in `/`.
    let prefix = format!("{}machines/{id}", state.base_url);
    if is_websocket(req.headers()) {
        let guard = state.conns.open(crate::connections::request_is_remote(
            req.extensions(),
            req.headers(),
            state.trust_xheaders,
        ));
        return proxy_socket(machine, rest, query.as_deref(), req, guard).await;
    }
    let (parts, body) = req.into_parts();
    if !matches!(
        parts.method,
        Method::GET | Method::HEAD | Method::PUT | Method::POST | Method::PATCH | Method::DELETE
    ) {
        return HttpError(405, "Method Not Allowed".into()).into_response();
    }
    let body = match axum::body::to_bytes(body, state.max_body_size).await {
        Ok(b) => b,
        Err(_) => return HttpError(413, "Request Entity Too Large".into()).into_response(),
    };
    let forwarded = match machine
        .forward(
            parts.method,
            rest,
            query.as_deref(),
            &parts.headers,
            body,
            &prefix,
        )
        .await
    {
        Ok(f) => f,
        Err(ForwardError::Unreachable(e)) => return HttpError(502, e).into_response(),
        Err(ForwardError::TimedOut(e)) => return HttpError(504, e).into_response(),
    };
    let (status, mut headers) = (forwarded.status, forwarded.headers.clone());
    // A machine's HTML lands on this origin: whatever the route, run it in
    // an opaque one, as this server's own `/files` does, in place of any
    // policy the machine sent (websockets, which are not documents, return
    // above). `files/...` gets `PAGE_CSP` only when the machine's own
    // response carried the published-page sandbox, never anything wider (#899).
    let csp = match kind {
        Kind::Page => PAGE_CSP,
        Kind::Files if forwarded.upstream_page_csp => PAGE_CSP,
        Kind::Files | Kind::Other => FILES_CSP,
    };
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(csp),
    );
    let mut resp = Response::new(Body::from_stream(forwarded.into_stream()));
    *resp.status_mut() = status;
    *resp.headers_mut() = headers;
    resp
}

/// The subprotocols a handshake offers, in the client's order.
fn offered(headers: &HeaderMap) -> Vec<String> {
    headers
        .get_all(header::SEC_WEBSOCKET_PROTOCOL)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(|p| p.trim().to_string())
        .filter(|p| !p.is_empty())
        .collect()
}

/// Opens the machine's socket first, so a machine that is down is a 502 and
/// not a socket that opens and closes, then accepts the page's with the
/// subprotocol the machine chose.
async fn proxy_socket(
    machine: std::sync::Arc<ganymede_gateway::mount::Machine>,
    rest: &str,
    query: Option<&str>,
    req: Request,
    guard: crate::connections::ConnGuard,
) -> Response {
    let protocols = offered(req.headers());
    let ws = match WebSocketUpgrade::from_request(req, &()).await {
        Ok(ws) => ws,
        Err(e) => return e.into_response(),
    };
    let upstream = match machine.connect(rest, query, &protocols).await {
        Ok(u) => u,
        Err(e) => return HttpError(502, e).into_response(),
    };
    let chosen: Vec<String> = upstream
        .protocol()
        .filter(|p| protocols.iter().any(|o| o == p))
        .map(String::from)
        .into_iter()
        .collect();
    ws.protocols(chosen)
        .on_upgrade(move |socket| pump(socket, upstream, guard))
}

fn to_frame(msg: Message) -> Option<Frame> {
    match msg {
        Message::Text(t) => Some(Frame::Text(t.as_str().to_string())),
        Message::Binary(b) => Some(Frame::Binary(b.to_vec())),
        Message::Close(c) => Some(Frame::Close(
            c.map(|c| (c.code, c.reason.as_str().to_string())),
        )),
        Message::Ping(_) | Message::Pong(_) => None,
    }
}

fn from_frame(frame: Frame) -> Message {
    match frame {
        Frame::Text(t) => Message::Text(t.into()),
        Frame::Binary(b) => Message::Binary(b.into()),
        // Codes that must not go on the wire (1005, 1006) are left off.
        Frame::Close(c) => Message::Close(
            c.filter(|(code, _)| !matches!(code, 0..=999 | 1004..=1006 | 1015..=2999))
                .map(|(code, reason)| CloseFrame {
                    code,
                    reason: reason.into(),
                }),
        ),
    }
}

/// Frames both ways until either side ends or the machine is removed; then
/// both are closed. Each direction runs on its own, so one that is blocked
/// sending (its peer not reading) never stops the other from being read.
async fn pump(socket: WebSocket, upstream: Upstream, mut guard: crate::connections::ConnGuard) {
    let (mut page_tx, mut page_rx) = socket.split();
    let (mut machine_tx, mut machine_rx, mut removed) = upstream.split();
    let to_machine = async {
        while let Some(Ok(msg)) = page_rx.next().await {
            let Some(frame) = to_frame(msg) else { continue };
            let closing = matches!(frame, Frame::Close(_));
            if machine_tx.send(frame).await.is_err() || closing {
                break;
            }
        }
    };
    let to_page = async {
        while let Some(frame) = machine_rx.recv().await {
            let closing = matches!(frame, Frame::Close(_));
            if page_tx.send(from_frame(frame)).await.is_err() || closing {
                break;
            }
        }
    };
    let gone = tokio::select! {
        () = to_machine => None,
        () = to_page => None,
        () = removed.wait() => Some("machine removed"),
        () = guard.stopping() => Some(crate::connections::SHUTTING_DOWN),
    };
    // Best effort: either side may be gone already.
    if let Some(reason) = gone {
        let wait = crate::connections::GO_AWAY_WAIT;
        let to_page = tokio::time::timeout(
            wait,
            page_tx.send(Message::Close(Some(CloseFrame {
                code: 1001,
                reason: reason.into(),
            }))),
        );
        let to_machine = tokio::time::timeout(
            wait,
            machine_tx.send(Frame::Close(Some((1001, reason.into())))),
        );
        let _ = tokio::join!(to_page, to_machine);
    }
    machine_tx.close().await;
    let _ = page_tx.close().await;
}
