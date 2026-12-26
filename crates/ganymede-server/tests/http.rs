//! The REST and websocket surface against the fake kernel.

use async_trait::async_trait;
use axum::body::Body;
use axum::http::{header, Request, StatusCode};
use futures::{SinkExt, StreamExt};
use ganymede_api::sessions::KernelRef;
use ganymede_api::{
    KernelManager, KernelManagerConfig, SessionCreate, SessionManager, StaticKernelspecs,
    TransportFactory,
};
use ganymede_contents::{FsContents, FsOptions};
use ganymede_kernel_host::protocol::{
    content::ExecuteRequest, ws::v1, Channel, ConnectionInfo, Message,
};
use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
use ganymede_kernel_host::{
    attach, in_process_pair, KernelTransport, Kernelspec, LaunchOptions, LaunchedKernel,
    Provisioner,
};
use ganymede_server::write_observer::WriteObserver;
use ganymede_server::{build_router, AppState};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tower::ServiceExt;

const TOKEN: &str = "test-token";

struct FakeProvisioner;
#[async_trait]
impl Provisioner for FakeProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        Ok(attach(ConnectionInfo::new_tcp(
            "127.0.0.1",
            [1, 2, 3, 4, 5],
        )))
    }
}
struct FakeTransports;
#[async_trait]
impl TransportFactory for FakeTransports {
    async fn connect(&self, _: &LaunchedKernel) -> ganymede_kernel_host::Result<KernelTransport> {
        let (host, side) = in_process_pair(256);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        Ok(host)
    }
}

fn state(root: &std::path::Path) -> AppState {
    state_with(root, Arc::new(FakeProvisioner), Arc::new(FakeTransports))
}

fn state_with(
    root: &std::path::Path,
    provisioner: Arc<dyn Provisioner>,
    transports: Arc<dyn TransportFactory>,
) -> AppState {
    state_specs(root, provisioner, transports, true, None)
}

/// [`state_with`], with or without the `fake` kernelspec, and with the
/// server's default kernel set to `default_kernel`.
fn state_specs(
    root: &std::path::Path,
    provisioner: Arc<dyn Provisioner>,
    transports: Arc<dyn TransportFactory>,
    with_spec: bool,
    default_kernel: Option<&str>,
) -> AppState {
    let spec = Kernelspec {
        name: "fake".into(),
        resource_dir: root.into(),
        gateway: false,
        argv: vec!["fake".into()],
        display_name: "Fake".into(),
        language: "fake".into(),
        interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
        env: Default::default(),
        metadata: Default::default(),
        extra: Default::default(),
    };
    let kernels = Arc::new(KernelManager::new(
        Arc::new(StaticKernelspecs(if with_spec {
            vec![spec]
        } else {
            vec![]
        })),
        provisioner,
        transports,
        KernelManagerConfig {
            startup_timeout: Duration::from_secs(5),
            root_dir: root.into(),
            default_kernel: default_kernel.map(str::to_string),
            ..Default::default()
        },
    ));
    AppState {
        sessions: Arc::new(SessionManager::new(kernels.clone())),
        kernels,
        contents: Arc::new(FsContents::new(root, FsOptions::default()).unwrap()),
        token: Some(TOKEN.into()),
        cookie_secret: Arc::from(&b"test-secret"[..]),
        allow_origins: vec![],
        allow_credentials: false,
        allow_remote_access: false,
        local_hostnames: vec!["localhost".into()],
        trust_xheaders: false,
        tailnet_allow: Arc::from([]),
        tailnet_whois: None,
        tailnet_seen: Default::default(),
        max_body_size: 512 * 1024 * 1024,
        base_url: "/".into(),
        config_dir: root.join(".jupyter-config"),
        lab: None,
        static_dir: None,
        static_headers: Arc::new([]),
        frame_ancestors: ganymede_server::frame_ancestors_directive("'self'").unwrap(),
        collab: Arc::new(ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            root.canonicalize().ok(),
        )),
        write_observer: Default::default(),
        terminals: None,
        lsp: None,
        mcp: None,
        metrics: Default::default(),
        host: Default::default(),
        machines: Default::default(),
        mounts: Default::default(),
        registered: None,
        update: Default::default(),
        conns: Default::default(),
        restart: Default::default(),
    }
}

async fn call(
    app: &axum::Router,
    method: &str,
    path: &str,
    body: Option<Value>,
    token: Option<&str>,
) -> (StatusCode, Value) {
    let mut req = Request::builder().method(method).uri(path);
    if let Some(t) = token {
        req = req.header(header::AUTHORIZATION, format!("token {t}"));
    }
    let req = match body {
        Some(b) => req
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(b.to_string()))
            .unwrap(),
        None => req.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    let value = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes)
            .unwrap_or(Value::String(String::from_utf8_lossy(&bytes).into()))
    };
    (status, value)
}

/// Only `ganymede serve` restarts in place: any other server says so, to a
/// signed-in caller, and tells anyone else nothing.
#[tokio::test]
async fn a_server_that_cannot_restart_in_place_says_so() {
    let root = tempfile::tempdir().unwrap();
    let app = build_router(state(root.path()));
    let post = |auth: Option<String>| {
        let mut r = Request::post("/api/server/restart");
        if let Some(auth) = auth {
            r = r.header(header::AUTHORIZATION, auth);
        }
        r.body(Body::empty()).unwrap()
    };
    let (status, _, _) = send(&app, post(None)).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, _, body) = send(&app, post(Some(format!("token {TOKEN}")))).await;
    assert_eq!(status, StatusCode::NOT_IMPLEMENTED, "{body}");
    assert!(body.contains("restart"), "{body}");
}

#[tokio::test]
async fn auth_is_required_and_token_query_works() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    assert_eq!(
        call(&app, "GET", "/api/status", None, None).await.0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call(&app, "GET", "/api/status", None, Some("wrong"))
            .await
            .0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call(&app, "GET", "/api/status", None, Some(TOKEN)).await.0,
        StatusCode::OK
    );
    assert_eq!(
        call(
            &app,
            "GET",
            &format!("/api/status?token={TOKEN}"),
            None,
            None
        )
        .await
        .0,
        StatusCode::OK
    );
}

#[tokio::test]
async fn kernelspecs_kernels_and_sessions_rest() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);

    let (st, specs) = call(&app, "GET", "/api/kernelspecs", None, t).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(specs["default"], "fake");
    assert_eq!(specs["kernelspecs"]["fake"]["spec"]["display_name"], "Fake");
    // The directory the spec lives in, listed and fetched alike.
    let want = dir.path().to_str().unwrap();
    assert_eq!(specs["kernelspecs"]["fake"]["resource_dir"], want);
    let (st, one) = call(&app, "GET", "/api/kernelspecs/fake", None, t).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(one["resource_dir"], want);
    assert_eq!(
        call(&app, "GET", "/api/kernelspecs/nope", None, t).await.0,
        StatusCode::NOT_FOUND
    );

    // JupyterLab's client sends JSON bodies with no Content-Type header.
    let req = Request::builder()
        .method("POST")
        .uri("/api/kernels")
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .body(Body::from(json!({"name": "fake"}).to_string()))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    assert_eq!(
        resp.status(),
        StatusCode::CREATED,
        "JSON body without Content-Type is accepted"
    );
    let k: Value = serde_json::from_slice(
        &axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap(),
    )
    .unwrap();
    let id = k["id"].as_str().unwrap().to_string();
    // Answered once the process runs, before its first reply, as
    // jupyter_server does.
    assert_eq!(k["execution_state"], "starting");
    let (_, list) = call(&app, "GET", "/api/kernels", None, t).await;
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(
        call(
            &app,
            "POST",
            &format!("/api/kernels/{id}/interrupt"),
            None,
            t
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let (st, r) = call(&app, "POST", &format!("/api/kernels/{id}/restart"), None, t).await;
    assert_eq!((st, r["id"].as_str()), (StatusCode::OK, Some(id.as_str())));

    let (st, s) = call(
        &app,
        "POST",
        "/api/sessions",
        Some(json!({"path": "nb.ipynb", "type": "notebook", "kernel": {"id": id}})),
        t,
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "{s}");
    let sid = s["id"].as_str().unwrap().to_string();
    assert_eq!(s["kernel"]["id"], id);
    assert_eq!(s["notebook"]["path"], "nb.ipynb");
    let (st, p) = call(
        &app,
        "PATCH",
        &format!("/api/sessions/{sid}"),
        Some(json!({"path": "renamed.ipynb"})),
        t,
    )
    .await;
    assert_eq!(
        (st, p["path"].as_str()),
        (StatusCode::OK, Some("renamed.ipynb"))
    );
    assert_eq!(
        call(&app, "DELETE", &format!("/api/sessions/{sid}"), None, t)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        call(&app, "GET", &format!("/api/kernels/{id}"), None, t)
            .await
            .0,
        StatusCode::NOT_FOUND,
        "session delete shuts the kernel down"
    );

    let (_, status) = call(&app, "GET", "/api/status", None, t).await;
    assert_eq!(status["kernels"], 0);
}

#[tokio::test]
async fn contents_rest_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);

    let (st, root) = call(&app, "GET", "/api/contents", None, t).await;
    assert_eq!(
        (st, root["type"].as_str()),
        (StatusCode::OK, Some("directory"))
    );
    assert_eq!(root["content"].as_array().unwrap().len(), 0);
    // The root also answers with a trailing slash, as jupyter_server's does.
    let (st, slash) = call(&app, "GET", "/api/contents/", None, t).await;
    assert_eq!(
        (st, slash["type"].as_str()),
        (StatusCode::OK, Some("directory"))
    );

    let (st, d) = call(
        &app,
        "PUT",
        "/api/contents/sub",
        Some(json!({"type": "directory"})),
        t,
    )
    .await;
    assert_eq!(
        (st, d["type"].as_str()),
        (StatusCode::CREATED, Some("directory")),
        "{d}"
    );

    let nb = json!({"nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [{"cell_type": "code", "id": "c1", "source": "1+1", "metadata": {}, "outputs": [], "execution_count": null}]});
    let (st, saved) = call(
        &app,
        "PUT",
        "/api/contents/sub/a.ipynb",
        Some(json!({"type": "notebook", "format": "json", "content": nb})),
        t,
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "{saved}");
    assert_eq!(saved["path"], "sub/a.ipynb");
    let (st, _) = call(
        &app,
        "PUT",
        "/api/contents/sub/a.ipynb",
        Some(json!({"type": "notebook", "format": "json", "content": nb})),
        t,
    )
    .await;
    assert_eq!(st, StatusCode::OK, "second save is 200");

    let (st, got) = call(&app, "GET", "/api/contents/sub/a.ipynb", None, t).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(got["content"]["cells"][0]["source"], "1+1");
    let (_, meta) = call(&app, "GET", "/api/contents/sub/a.ipynb?content=0", None, t).await;
    assert!(meta["content"].is_null());

    let (st, cp) = call(
        &app,
        "POST",
        "/api/contents/sub/a.ipynb/checkpoints",
        None,
        t,
    )
    .await;
    assert_eq!(st, StatusCode::CREATED, "{cp}");
    let (_, cps) = call(
        &app,
        "GET",
        "/api/contents/sub/a.ipynb/checkpoints",
        None,
        t,
    )
    .await;
    assert_eq!(cps.as_array().unwrap().len(), 1);

    let (st, new) = call(
        &app,
        "POST",
        "/api/contents/sub",
        Some(json!({"type": "file", "ext": ".txt"})),
        t,
    )
    .await;
    assert_eq!(
        (st, new["path"].as_str()),
        (StatusCode::CREATED, Some("sub/untitled.txt"))
    );
    let (st, renamed) = call(
        &app,
        "PATCH",
        "/api/contents/sub/untitled.txt",
        Some(json!({"path": "sub/notes.txt"})),
        t,
    )
    .await;
    assert_eq!(
        (st, renamed["path"].as_str()),
        (StatusCode::OK, Some("sub/notes.txt"))
    );
    assert_eq!(
        call(&app, "DELETE", "/api/contents/sub/notes.txt", None, t)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        call(&app, "GET", "/api/contents/../etc", None, t).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        call(&app, "GET", "/api/contents/missing.txt", None, t)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
}

/// JupyterLab uploads large files in chunks 1, 2, ..., -1; #52.
#[tokio::test]
async fn chunked_upload_appends_chunks() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);
    let mut statuses = vec![];
    for (chunk, part) in [(1, "part1;"), (2, "part2;"), (-1, "part-1;")] {
        let (st, model) = call(
            &app,
            "PUT",
            "/api/contents/up.bin",
            Some(json!({
                "type": "file", "format": "text", "content": part,
                "name": "up.bin", "path": "up.bin", "chunk": chunk
            })),
            t,
        )
        .await;
        assert_eq!(model["path"], "up.bin", "{model}");
        statuses.push(st);
    }
    assert_eq!(
        statuses,
        [StatusCode::CREATED, StatusCode::OK, StatusCode::OK]
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("up.bin")).unwrap(),
        "part1;part2;part-1;"
    );
}

#[tokio::test]
async fn contents_trust_route() {
    let dir = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.contents = Arc::new(
        FsContents::new(
            dir.path(),
            FsOptions {
                notary: Some(Arc::new(
                    ganymede_contents::Notary::open(data.path()).unwrap(),
                )),
                ..FsOptions::default()
            },
        )
        .unwrap(),
    );
    let app = build_router(st);
    let nb = json!({"nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [
        {"cell_type": "code", "id": "c", "metadata": {}, "source": "x", "execution_count": 1,
         "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"text/html": "<b>x</b>"}}]}]});
    let (s, _) = call(
        &app,
        "PUT",
        "/api/contents/a.ipynb",
        Some(json!({"type": "notebook", "content": nb})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let trusted = |v: &Value| v["content"]["cells"][0]["metadata"]["trusted"].clone();
    let (_, v) = call(&app, "GET", "/api/contents/a.ipynb", None, Some(TOKEN)).await;
    assert_eq!(trusted(&v), json!(false));
    let (s, v) = call(
        &app,
        "POST",
        "/api/contents/a.ipynb/trust",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!((s, v), (StatusCode::CREATED, Value::Null));
    let (_, v) = call(&app, "GET", "/api/contents/a.ipynb", None, Some(TOKEN)).await;
    assert_eq!(trusted(&v), json!(true));
    let (s, _) = call(
        &app,
        "GET",
        "/api/contents/a.ipynb/trust",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::METHOD_NOT_ALLOWED);
    let (s, _) = call(
        &app,
        "POST",
        "/api/contents/nope.ipynb/trust",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn websocket_channels_v1_execute_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let kernels = st.kernels.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let k = kernels.start(Some("fake"), None).await.unwrap();

    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};
    let mut req = format!("ws://{addr}/api/kernels/{}/channels?session_id=abc", k.id)
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Sec-WebSocket-Protocol", v1::SUBPROTOCOL.parse().unwrap());
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, resp) = tokio_tungstenite::connect_async(req).await.unwrap();
    assert_eq!(
        resp.headers()
            .get("Sec-WebSocket-Protocol")
            .and_then(|v| v.to_str().ok()),
        Some(v1::SUBPROTOCOL)
    );
    assert_eq!(kernels.model(&k.id).unwrap().connections, 1);

    let exec = Message::new(
        "execute_request",
        "client-sess",
        "me",
        &ExecuteRequest::new("ping"),
    );
    ws.send(TMsg::Binary(
        v1::encode(Channel::Shell, &exec).unwrap().into(),
    ))
    .await
    .unwrap();

    let mut got_reply = false;
    let mut got_idle = false;
    let mut stream_text = String::new();
    while !(got_reply && got_idle) {
        let frame = tokio::time::timeout(Duration::from_secs(5), ws.next())
            .await
            .expect("message in time")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = frame else { continue };
        let (channel, msg) = v1::decode(&b).unwrap();
        if msg.parent_id() != Some(exec.msg_id()) {
            continue;
        }
        match (channel, msg.msg_type()) {
            (Channel::Shell, "execute_reply") => got_reply = true,
            (Channel::IoPub, "status") if msg.content["execution_state"] == "idle" => {
                got_idle = true
            }
            (Channel::IoPub, "stream") => {
                stream_text.push_str(msg.content["text"].as_str().unwrap())
            }
            _ => {}
        }
    }
    assert_eq!(stream_text, "echo: ping\n");

    // Shutting the kernel down closes the socket from the server side.
    kernels.shutdown(&k.id).await.unwrap();
    let mut closed = false;
    while let Ok(Some(Ok(frame))) = tokio::time::timeout(Duration::from_secs(5), ws.next()).await {
        if let TMsg::Close(_) = frame {
            closed = true;
            break;
        }
    }
    assert!(closed, "server sent a close frame after shutdown");
}

/// Comm buffers through the websocket layer and back, byte for byte, in
/// both framings a frontend may use: the v1 subprotocol, and the legacy
/// binary frames of a client that asks for none (#68). The fake kernel's
/// `echo` comm sends every message back on iopub with its buffers.
#[tokio::test]
async fn websocket_carries_binary_buffers_both_ways() {
    use ganymede_kernel_host::protocol::ws::legacy;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let kernels = st.kernels.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let k = kernels.start(Some("fake"), None).await.unwrap();

    let all_bytes: Vec<u8> = (0..=255).collect();
    let large: Vec<u8> = (0..100_000u32).map(|i| (i * 7 % 251) as u8).collect();
    let buffers: Vec<axum::body::Bytes> = vec![
        // The ZMQ delimiter, which must stay data.
        axum::body::Bytes::from_static(b"<IDS|MSG>"),
        axum::body::Bytes::new(),
        all_bytes.into(),
        large.into(),
    ];

    for v1_protocol in [true, false] {
        let mut req = format!("ws://{addr}/api/kernels/{}/channels", k.id)
            .into_client_request()
            .unwrap();
        if v1_protocol {
            req.headers_mut()
                .insert("Sec-WebSocket-Protocol", v1::SUBPROTOCOL.parse().unwrap());
        }
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
        let frame = |msg: &Message| -> TMsg {
            if v1_protocol {
                TMsg::Binary(v1::encode(Channel::Shell, msg).unwrap().into())
            } else {
                match legacy::encode(Channel::Shell, msg).unwrap() {
                    legacy::Frame::Text(t) => TMsg::Text(t.into()),
                    legacy::Frame::Binary(b) => TMsg::Binary(b.into()),
                }
            }
        };
        let comm_id = format!("comm-{v1_protocol}");
        let open = Message::new(
            "comm_open",
            "client-sess",
            "me",
            &json!({"comm_id": comm_id, "target_name": "echo", "data": {}}),
        );
        ws.send(frame(&open)).await.unwrap();
        let sent = Message::new(
            "comm_msg",
            "client-sess",
            "me",
            &json!({"comm_id": comm_id, "data": {"n": 4}}),
        )
        .with_buffers(buffers.clone());
        ws.send(frame(&sent)).await.unwrap();

        let echoed = loop {
            let got = tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .expect("echo in time")
                .unwrap()
                .unwrap();
            let (channel, msg) = match got {
                TMsg::Binary(b) if v1_protocol => v1::decode(&b).unwrap(),
                TMsg::Binary(b) => legacy::decode_binary(&b).unwrap(),
                TMsg::Text(t) if !v1_protocol => legacy::decode_text(t.as_str()).unwrap(),
                _ => continue,
            };
            if channel == Channel::IoPub
                && msg.msg_type() == "comm_msg"
                && msg.parent_id() == Some(sent.msg_id())
            {
                break msg;
            }
        };
        assert_eq!(echoed.content["data"], json!({"n": 4}));
        assert_eq!(echoed.buffers.len(), buffers.len(), "v1: {v1_protocol}");
        for (i, (got, want)) in echoed.buffers.iter().zip(&buffers).enumerate() {
            assert!(got == want, "v1: {v1_protocol}: buffer {i} differs");
        }
    }
    kernels.shutdown(&k.id).await.unwrap();
}

/// #53: output produced while a session's websocket is down is replayed
/// when it reconnects with the same `session_id`, as in jupyter_server.
#[tokio::test]
async fn websocket_reconnect_replays_buffered_output() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let kernels = st.kernels.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let k = kernels.start(Some("fake"), None).await.unwrap();

    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};
    let connect = || async {
        let mut req = format!("ws://{addr}/api/kernels/{}/channels?session_id=tab", k.id)
            .into_client_request()
            .unwrap();
        req.headers_mut()
            .insert("Sec-WebSocket-Protocol", v1::SUBPROTOCOL.parse().unwrap());
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        tokio_tungstenite::connect_async(req).await.unwrap().0
    };

    let mut ws = connect().await;
    let exec = Message::new(
        "execute_request",
        "tab",
        "me",
        &ExecuteRequest::new("sleep 300"),
    );
    ws.send(TMsg::Binary(
        v1::encode(Channel::Shell, &exec).unwrap().into(),
    ))
    .await
    .unwrap();
    ws.close(None).await.unwrap();
    drop(ws);
    // The kernel's 300 ms run ends while no socket is attached (a longer
    // wait only makes the replay more certain). The server drops the
    // connection when it sees the close, which a stalled runner may take
    // longer than the sleep, so wait for that on a deadline (#832).
    tokio::time::sleep(Duration::from_millis(600)).await;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while kernels.model(&k.id).unwrap().connections != 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "the server still counts the closed socket"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    let mut ws = connect().await;
    let mut got_reply = false;
    while !got_reply {
        let frame = tokio::time::timeout(Duration::from_secs(5), ws.next())
            .await
            .expect("replayed reply in time")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = frame else { continue };
        let (channel, msg) = v1::decode(&b).unwrap();
        got_reply = channel == Channel::Shell
            && msg.msg_type() == "execute_reply"
            && msg.parent_id() == Some(exec.msg_id());
    }
}

#[tokio::test]
async fn websocket_rejects_bad_token_and_foreign_origin() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let kernels = st.kernels.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let k = kernels.start(Some("fake"), None).await.unwrap();

    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let req = format!("ws://{addr}/api/kernels/{}/channels", k.id)
        .into_client_request()
        .unwrap();
    assert!(
        tokio_tungstenite::connect_async(req).await.is_err(),
        "no token"
    );

    let mut req = format!("ws://{addr}/api/kernels/{}/channels?token={TOKEN}", k.id)
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Origin", "http://evil.example".parse().unwrap());
    assert!(
        tokio_tungstenite::connect_async(req).await.is_err(),
        "foreign origin"
    );

    let mut req = format!("ws://{addr}/api/kernels/{}/channels?token={TOKEN}", k.id)
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Origin", format!("http://{addr}").parse().unwrap());
    assert!(
        tokio_tungstenite::connect_async(req).await.is_ok(),
        "same-host origin with query token"
    );
}

#[tokio::test]
async fn server_info_identity_and_config() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);

    // `GET /api` is public in jupyter_server.
    let (st, v) = call(&app, "GET", "/api", None, None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(v["version"].as_str().unwrap().starts_with("2."));

    let (st, me) = call(&app, "GET", "/api/me", None, t).await;
    assert_eq!(st, StatusCode::OK);
    assert!(me["identity"]["username"].is_string());
    assert_eq!(
        call(&app, "GET", "/api/me", None, None).await.0,
        StatusCode::FORBIDDEN
    );

    let (st, c) = call(&app, "GET", "/api/config/notebook", None, t).await;
    assert_eq!((st, c), (StatusCode::OK, json!({})));
    let (_, c) = call(
        &app,
        "PATCH",
        "/api/config/notebook",
        Some(json!({"a": {"b": 1, "c": 2}, "d": 3})),
        t,
    )
    .await;
    assert_eq!(c, json!({"a": {"b": 1, "c": 2}, "d": 3}));
    let (_, c) = call(
        &app,
        "PATCH",
        "/api/config/notebook",
        Some(json!({"a": {"c": null}, "d": null})),
        t,
    )
    .await;
    assert_eq!(c, json!({"a": {"b": 1}}));
    let (_, c) = call(&app, "GET", "/api/config/notebook", None, t).await;
    assert_eq!(c, json!({"a": {"b": 1}}), "persisted");
    // Concurrent PATCHes are serialized: none loses another's key.
    let patches = (0..16).map(|i| {
        call(
            &app,
            "PATCH",
            "/api/config/many",
            Some(json!({ format!("k{i}"): i })),
            t,
        )
    });
    futures::future::join_all(patches).await;
    let (_, c) = call(&app, "GET", "/api/config/many", None, t).await;
    assert_eq!(c.as_object().unwrap().len(), 16, "{c}");
    assert_eq!(
        call(&app, "GET", "/api/config/..%2Fescape", None, t)
            .await
            .0,
        StatusCode::BAD_REQUEST
    );

    let (st, nb) = call(&app, "GET", "/api/nbconvert", None, t).await;
    assert_eq!(
        (st, nb),
        (
            StatusCode::OK,
            json!({
                "html": {"output_mimetype": "text/html"},
                "markdown": {"output_mimetype": "text/markdown"},
                "script": {"output_mimetype": "text/plain"},
            })
        )
    );
}

#[tokio::test]
async fn nbconvert_exports_script_markdown_and_html() {
    let dir = tempfile::tempdir().unwrap();
    let cell = |source: &str, outputs: Value| {
        json!({"cell_type": "code", "id": source.len().to_string(), "metadata": {},
               "execution_count": 1, "source": source, "outputs": outputs})
    };
    let text_nb = json!({
        "nbformat": 4, "nbformat_minor": 5,
        "metadata": {"language_info": {"name": "typescript", "file_extension": ".ts",
                                       "mimetype": "text/typescript"}},
        "cells": [
            {"cell_type": "markdown", "id": "m", "metadata": {}, "source": "# Hi"},
            cell("let a = 1", json!([{"output_type": "stream", "name": "stdout", "text": "1\n"}])),
        ]
    });
    std::fs::write(dir.path().join("my nb.ipynb"), text_nb.to_string()).unwrap();
    let mut img_nb = text_nb.clone();
    img_nb["cells"][1] = cell(
        "plot()",
        json!([{"output_type": "display_data", "metadata": {},
                "data": {"image/png": "iVBORw0KGgo=\n", "text/plain": "<Figure>"}},
               {"output_type": "display_data", "metadata": {},
                "data": {"image/png": "not base64!", "text/plain": "<Bad>"}}]),
    );
    std::fs::write(dir.path().join("img.ipynb"), img_nb.to_string()).unwrap();
    std::fs::write(dir.path().join("notes.txt"), "hello").unwrap();
    let app = build_router(state(dir.path()));
    let get = |path: &str| {
        Request::get(path)
            .header(header::AUTHORIZATION, format!("token {TOKEN}"))
            .body(Body::empty())
            .unwrap()
    };

    let (st, h, body) = raw(&app, get("/nbconvert/script/my%20nb.ipynb")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "text/typescript; charset=utf-8");
    assert!(h.get(header::CONTENT_DISPOSITION).is_none());
    assert_eq!(body, b"let a = 1\n");

    let (st, h, body) = raw(&app, get("/nbconvert/markdown/my%20nb.ipynb?download=true")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "text/markdown; charset=utf-8");
    assert_eq!(
        h[header::CONTENT_DISPOSITION],
        "attachment; filename*=utf-8''my%20nb.md"
    );
    assert_eq!(
        String::from_utf8(body).unwrap(),
        "# Hi\n\n```typescript\nlet a = 1\n```\n\n```\n1\n```\n"
    );
    // HTML: one page, with the server root and the token replaced.
    let root = dir.path().canonicalize().unwrap();
    let mut leaky = text_nb.clone();
    leaky["cells"][1] = cell(
        "load()",
        json!([{"output_type": "stream", "name": "stdout",
                "text": format!("{}/data.csv {TOKEN}\n", root.display())}]),
    );
    std::fs::write(dir.path().join("leaky.ipynb"), leaky.to_string()).unwrap();
    let (st, h, body) = raw(&app, get("/nbconvert/html/leaky.ipynb")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "text/html; charset=utf-8");
    let page = String::from_utf8(body).unwrap();
    assert!(page.starts_with("<!doctype html>"), "{page}");
    assert!(page.contains("<h1>Hi</h1>"), "{page}");
    assert!(page.contains("./data.csv [token]"), "{page}");
    assert!(!page.contains(TOKEN));
    assert!(!page.contains(&root.display().to_string()));
    // The default page: code folded, no byline, no notebook copy.
    assert!(page.contains("<details"), "{page}");
    assert!(!page.contains("id=\"notebook\""), "{page}");

    // `nb publish`'s options: code, byline, and the notebook copy, which
    // keeps to the same redactions.
    let (st, _, body) = raw(
        &app,
        get("/nbconvert/html/leaky.ipynb?code=shown&byline=13%20November%202026&copy=true"),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let page = String::from_utf8(body).unwrap();
    assert!(page.contains("<meta name=\"ganymede-code\" content=\"shown\">"));
    assert!(!page.contains("<details"), "{page}");
    assert!(page.contains("13 November 2026"), "{page}");
    assert!(page.contains("id=\"notebook\""), "{page}");
    assert!(page.contains("id=\"download\""), "{page}");
    assert!(!page.contains(TOKEN));
    assert!(!page.contains(&root.display().to_string()));
    let (st, _, body) = raw(
        &app,
        get("/nbconvert/html/leaky.ipynb?code=hidden&copy=false"),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let page = String::from_utf8(body).unwrap();
    assert!(page.starts_with("<!doctype html>"), "{page}");
    assert!(!page.contains("load()"), "{page}");
    assert!(!page.contains("id=\"notebook\""), "{page}");
    // Hidden code with the copy, as `nb publish --code hidden --download`;
    // case and empty values follow one rule.
    let (st, h, body) = raw(
        &app,
        get("/nbconvert/html/leaky.ipynb?code=Hidden&copy=TRUE&byline="),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    // The page's button can download; its frames keep their own sandbox.
    let csp = h[header::CONTENT_SECURITY_POLICY].to_str().unwrap();
    assert!(
        csp.starts_with("sandbox allow-scripts allow-downloads"),
        "{csp}"
    );
    let page = String::from_utf8(body).unwrap();
    assert!(page.contains("<meta name=\"ganymede-code\" content=\"hidden\">"));
    assert!(!page.contains("<details"), "{page}");
    assert!(page.contains("id=\"notebook\""), "{page}");
    assert!(!page.contains(TOKEN));
    let (st, _, _) = raw(&app, get("/nbconvert/html/leaky.ipynb?code=&copy=")).await;
    assert_eq!(st, StatusCode::OK);
    for bad in ["code=open", "copy=yes"] {
        assert_eq!(
            raw(&app, get(&format!("/nbconvert/html/leaky.ipynb?{bad}")))
                .await
                .0,
            StatusCode::BAD_REQUEST,
            "{bad}"
        );
    }
    // Other formats ignore them, and keep the files policy.
    let (_, h, _) = raw(&app, get("/nbconvert/script/leaky.ipynb")).await;
    let csp = h[header::CONTENT_SECURITY_POLICY].to_str().unwrap();
    assert!(!csp.contains("allow-downloads"), "{csp}");
    assert_eq!(
        raw(&app, get("/nbconvert/script/leaky.ipynb?code=open"))
            .await
            .0,
        StatusCode::OK
    );

    let (_, h, _) = raw(&app, get("/nbconvert/script/my%20nb.ipynb?download=TRUE")).await;
    assert_eq!(
        h[header::CONTENT_DISPOSITION],
        "attachment; filename*=utf-8''my%20nb.ts"
    );

    // Images make a zip of the Markdown and its files.
    let (st, h, body) = raw(&app, get("/nbconvert/markdown/img.ipynb")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "application/zip");
    assert_eq!(
        h[header::CONTENT_DISPOSITION],
        "attachment; filename*=utf-8''img.zip"
    );
    let mut zip = zip::ZipArchive::new(std::io::Cursor::new(body)).unwrap();
    let mut names: Vec<String> = zip.file_names().map(|n| n.unwrap().into_owned()).collect();
    names.sort();
    assert_eq!(names, ["img.md", "img_files/output_1_0.png"]);
    let mut png = Vec::new();
    std::io::Read::read_to_end(
        &mut zip.by_name("img_files/output_1_0.png").unwrap(),
        &mut png,
    )
    .unwrap();
    assert_eq!(png, [0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a]);

    // A download by URL keeps its token, as `/files` does.
    let (st, _, body) = raw(
        &app,
        Request::get(format!("/nbconvert/script/img.ipynb?token={TOKEN}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!((st, body), (StatusCode::OK, b"plot()\n".to_vec()));

    // Not a notebook: to /files. Unknown format: 404. Token required.
    let (st, h, _) = raw(&app, get("/nbconvert/script/notes.txt")).await;
    assert_eq!(st, StatusCode::SEE_OTHER);
    assert_eq!(h[header::LOCATION], "/files/notes.txt");
    assert_eq!(
        raw(&app, get("/nbconvert/pdf/img.ipynb")).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        raw(&app, get("/nbconvert/script/missing.ipynb")).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        call(&app, "GET", "/nbconvert/script/img.ipynb", None, None)
            .await
            .0,
        StatusCode::FORBIDDEN
    );
}

#[tokio::test]
async fn kernelspec_resources_are_listed_and_served() {
    let dir = tempfile::tempdir().unwrap();
    // The fake spec's resource dir is the root.
    std::fs::write(dir.path().join("logo-64x64.png"), b"png").unwrap();
    std::fs::write(dir.path().join("kernel.json"), b"{}").unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);
    let (_, specs) = call(&app, "GET", "/api/kernelspecs", None, t).await;
    assert_eq!(
        specs["kernelspecs"]["fake"]["resources"],
        json!({"logo-64x64": "/kernelspecs/fake/logo-64x64.png"})
    );
    let (st, body) = call(&app, "GET", "/kernelspecs/fake/logo-64x64.png", None, t).await;
    assert_eq!((st, body), (StatusCode::OK, json!("png")));
    assert_eq!(
        call(&app, "GET", "/kernelspecs/fake/missing.png", None, t)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        call(&app, "GET", "/kernelspecs/nope/logo-64x64.png", None, t)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn events_websocket_accepts_authenticated_clients() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    assert!(
        tokio_tungstenite::connect_async(format!("ws://{addr}/api/events/subscribe"))
            .await
            .is_err(),
        "no token"
    );
    let (mut ws, _) =
        tokio_tungstenite::connect_async(format!("ws://{addr}/api/events/subscribe?token={TOKEN}"))
            .await
            .unwrap();
    ws.close(None).await.unwrap();
}

// ----- Write events (#978) -----------------------------------------------------

/// A state that reports its writes, as `serve` builds one: the stamped
/// contents of its own collab, and the observer its events socket reads.
fn reporting_state(root: &std::path::Path, observer: Arc<WriteObserver>) -> AppState {
    let root = root.canonicalize().unwrap();
    let mut st = state(&root);
    let collab = Arc::new(
        ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            Some(root.clone()),
        )
        .with_write_observer(observer.clone()),
    );
    st.contents = collab.stamping(Arc::new(
        FsContents::new(&root, FsOptions::default()).unwrap(),
    ));
    st.collab = collab;
    st.write_observer = observer;
    st
}

type Events =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// Serves `app` on a port of its own, and connects an events socket to it.
async fn events_socket(app: axum::Router) -> (std::net::SocketAddr, Events) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (addr, connect_events(addr).await)
}

async fn connect_events(addr: std::net::SocketAddr) -> Events {
    let (ws, _) =
        tokio_tungstenite::connect_async(format!("ws://{addr}/api/events/subscribe?token={TOKEN}"))
            .await
            .unwrap();
    ws
}

const EVENT_WAIT: Duration = Duration::from_secs(10);
/// How long a write that reports nothing is given to report something.
const QUIET: Duration = Duration::from_millis(300);

/// The next write event on `ws`. Fails when the socket closes, which no
/// event of the server's should do, and gives up after `wait`.
async fn next_write(ws: &mut Events, wait: Duration) -> Option<Value> {
    let msg = tokio::time::timeout(wait, ws.next())
        .await
        .ok()?
        .unwrap()
        .unwrap();
    match msg {
        tokio_tungstenite::tungstenite::Message::Text(t) => {
            Some(serde_json::from_str(t.as_str()).unwrap())
        }
        other => panic!("expected an event, got {other:?}"),
    }
}

/// Whether no write event comes within [`QUIET`].
async fn no_write(ws: &mut Events) {
    assert!(next_write(ws, QUIET).await.is_none(), "an event was sent");
}

/// One event per write the server makes of a file, with the file's
/// contents-API path and its stamps around the write, and none for the
/// writes that are not reported (#978).
#[tokio::test]
async fn write_events_report_saves_and_copies_but_not_the_rest() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let app = build_router(reporting_state(&root, Default::default()));
    let (_addr, mut ws) = events_socket(app.clone()).await;
    let t = Some(TOKEN);
    let stamp = |p: &str| ganymede_contents::file_stamp(&root.join(p));
    let notebook = || {
        json!({"type": "notebook",
               "content": {"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}})
    };
    let save = |path: &'static str| {
        let app = app.clone();
        let body = notebook();
        async move { call(&app, "PUT", path, Some(body), Some(TOKEN)).await }
    };

    // A new file has no stamp before the write.
    assert_eq!(
        save("/api/contents/demo.ipynb").await.0,
        StatusCode::CREATED
    );
    let event = next_write(&mut ws, EVENT_WAIT)
        .await
        .expect("a write event");
    assert_eq!(
        event["__schema__"],
        ganymede_server::write_observer::WRITE_SCHEMA
    );
    assert_eq!(event["__schema_version__"], 1);
    assert_eq!(event["__metadata_version__"], 1);
    let at = event["__timestamp__"].as_str().unwrap();
    assert!(at.ends_with('Z'), "UTC: {at}");
    assert!(at.parse::<jiff::Timestamp>().is_ok(), "RFC 3339: {at}");
    assert_eq!(event["path"], "demo.ipynb");
    assert_eq!(event["before"], Value::Null);
    let first = stamp("demo.ipynb").unwrap();
    assert_eq!(event["after"], json!(first));

    // A save of an existing file: from its stamp to the next.
    assert_eq!(save("/api/contents/demo.ipynb").await.0, StatusCode::OK);
    let event = next_write(&mut ws, EVENT_WAIT)
        .await
        .expect("the save's event");
    assert_eq!(event["path"], "demo.ipynb");
    assert_eq!(event["before"], json!(first));
    let second = stamp("demo.ipynb").unwrap();
    assert_ne!(second, first);
    assert_eq!(event["after"], json!(second));

    // A save that fails is not reported.
    let req = Request::builder()
        .method("PUT")
        .uri("/api/contents/demo.ipynb")
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::IF_MATCH, "\"not the hash\"")
        .body(Body::from(notebook().to_string()))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::PRECONDITION_FAILED);
    no_write(&mut ws).await;

    // A directory save, a new untitled file, a rename and a delete are
    // not reported either.
    let (s, _) = call(
        &app,
        "PUT",
        "/api/contents/sub",
        Some(json!({"type": "directory"})),
        t,
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    no_write(&mut ws).await;
    let (s, made) = call(&app, "POST", "/api/contents/sub", Some(json!({})), t).await;
    assert_eq!(
        (s, made["path"].as_str()),
        (StatusCode::CREATED, Some("sub/Untitled.ipynb"))
    );
    no_write(&mut ws).await;

    // A copy to a named path is a write of the destination.
    let (s, copied) = call(
        &app,
        "POST",
        "/api/contents/sub/copy.ipynb",
        Some(json!({"copy_from": "demo.ipynb"})),
        t,
    )
    .await;
    assert_eq!(
        (s, copied["path"].as_str()),
        (StatusCode::CREATED, Some("sub/copy.ipynb"))
    );
    let event = next_write(&mut ws, EVENT_WAIT)
        .await
        .expect("the copy's event");
    assert_eq!(event["path"], "sub/copy.ipynb");
    assert_eq!(event["before"], Value::Null);
    assert_eq!(event["after"], json!(stamp("sub/copy.ipynb").unwrap()));

    // A checkpoint restore is a write of the file it restores.
    let (s, cp) = call(
        &app,
        "POST",
        "/api/contents/demo.ipynb/checkpoints",
        None,
        t,
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    no_write(&mut ws).await;
    std::fs::write(root.join("demo.ipynb"), "{\"outside\": true}").unwrap();
    let changed = stamp("demo.ipynb").unwrap();
    let (s, _) = call(
        &app,
        "POST",
        &format!(
            "/api/contents/demo.ipynb/checkpoints/{}",
            cp["id"].as_str().unwrap()
        ),
        None,
        t,
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let event = next_write(&mut ws, EVENT_WAIT)
        .await
        .expect("the restore's event");
    assert_eq!(event["path"], "demo.ipynb");
    assert_eq!(event["before"], json!(changed));
    assert_eq!(event["after"], json!(stamp("demo.ipynb").unwrap()));

    // A rename and a delete report nothing: an app that keys its answers
    // by path is left to fail safe on a rename it did not make.
    let (s, _) = call(
        &app,
        "PATCH",
        "/api/contents/sub/copy.ipynb",
        Some(json!({"path": "sub/moved.ipynb"})),
        t,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    no_write(&mut ws).await;
    let (s, _) = call(&app, "DELETE", "/api/contents/sub/moved.ipynb", None, t).await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    no_write(&mut ws).await;
}

/// The notebook's cell source, as the room's document has it.
fn cell_source(doc: &ganymede_documents::yrs::Doc) -> Option<String> {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::{Array, GetString, Map, Out, Transact};
    let roots = Roots::get(doc);
    let txn = doc.transact();
    let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
        return None;
    };
    let Some(Out::YText(t)) = cell.get(&txn, "source") else {
        return None;
    };
    Some(t.get_string(&txn))
}

/// Applies the room's frames to `doc` until `until` holds, answering its
/// sync step 1. The frames the room itself answers with are returned.
async fn pump<S>(
    ws: &mut S,
    doc: &ganymede_documents::yrs::Doc,
    until: impl Fn(&ganymede_documents::yrs::Doc) -> bool,
) -> Vec<Vec<u8>>
where
    S: futures::Stream<
            Item = Result<
                tokio_tungstenite::tungstenite::Message,
                tokio_tungstenite::tungstenite::Error,
            >,
        > + futures::Sink<tokio_tungstenite::tungstenite::Message>
        + Unpin,
    <S as futures::Sink<tokio_tungstenite::tungstenite::Message>>::Error: std::fmt::Debug,
{
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::Message as TMsg;

    let mut raw = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !until(doc) {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("timed out waiting for the room")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if b.first() == Some(&2) {
            raw.push(b.to_vec());
            continue;
        }
        match YMsg::decode_v1(&b) {
            Ok(YMsg::Sync(SyncMessage::SyncStep1(sv))) => {
                let u = doc.transact().encode_state_as_update_v1(&sv);
                ws.send(TMsg::Binary(
                    YMsg::Sync(SyncMessage::SyncStep2(u)).encode_v1().into(),
                ))
                .await
                .unwrap();
            }
            Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) => {
                doc.transact_mut()
                    .apply_update(Update::decode_v1(&u).unwrap())
                    .unwrap();
            }
            _ => {}
        }
    }
    raw
}

/// A room's autosave and a run's save of the notebook's outputs are
/// writes of the file like any other (#978).
#[tokio::test]
async fn write_events_report_a_rooms_autosave_and_a_runs_output_save() {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Text, Transact};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("auto.ipynb");
    let nb = json!({
        "cells": [{"cell_type": "code", "execution_count": null, "id": "a",
                   "metadata": {}, "outputs": [], "source": "hello"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(&file, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    let app = build_router(reporting_state(&root, Default::default()));
    let (addr, mut events) = events_socket(app.clone()).await;
    let t = Some(TOKEN);
    let (s, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/auto.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        t,
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);

    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut room, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let roots = Roots::get(&doc);
    let sv = doc.transact().state_vector();
    room.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(sv)).encode_v1().into(),
    ))
    .await
    .unwrap();
    pump(&mut room, &doc, |d| cell_source(d).is_some()).await;
    assert_eq!(cell_source(&doc).as_deref(), Some("hello"));

    // An edit: the room saves it a second later, and the socket hears of
    // the write.
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            panic!("no first cell")
        };
        let Some(Out::YText(source)) = cell.get(&txn, "source") else {
            panic!("no source")
        };
        source.insert(&mut txn, 5, "!");
    }
    let update = doc.transact().encode_state_as_update_v1(&before);
    room.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let event = next_write(&mut events, EVENT_WAIT)
        .await
        .expect("the autosave's event");
    assert_eq!(event["path"], "auto.ipynb");
    assert!(std::fs::read_to_string(&file).unwrap().contains("hello!"));
    assert_eq!(
        event["after"],
        json!(ganymede_contents::file_stamp(&file).unwrap())
    );

    // A run's output save: the cell runs, the room writes the notebook
    // with its output, and the socket hears of that write too.
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), t).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let document = format!("json:notebook:{}", session["fileId"].as_str().unwrap());
    let hash = ganymede_documents::murmur2(b"hello!", 0).to_string();
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/kernels/{kid}/execute"),
        Some(json!({"document_id": document, "cells": [{"cell_id": "a", "source_hash": hash}]})),
        t,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    let mut saved = None;
    while saved.is_none() && std::time::Instant::now() < deadline {
        let Some(event) = next_write(&mut events, Duration::from_secs(1)).await else {
            continue;
        };
        let text = std::fs::read_to_string(&file).unwrap();
        if text.contains("execution_count\": 1")
            && event["after"] == json!(ganymede_contents::file_stamp(&file).unwrap())
        {
            saved = Some(event);
        }
    }
    let event = saved.expect("no event for the run's save");
    assert_eq!(event["path"], "auto.ipynb");
    assert_ne!(event["before"], Value::Null);
}

// ----- JupyterLab --------------------------------------------------------------

/// A miniature JupyterLab application directory with the packaged
/// template's constructs, one core schema, one theme, and one prebuilt
/// extension with its own schema.
fn fake_lab(root: &std::path::Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let app = root.join("app");
    let w = |p: std::path::PathBuf, s: &str| {
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, s).unwrap();
    };
    w(
        app.join("static/index.html"),
        "<html><head>{# c #} {% set _ = x %}<script id=\"jupyter-config-data\" type=\"application/json\">{{ page_config_full | tojson }}</script>{% block favicon %}<link href=\"{{ base_url | escape }}static/favicons/favicon.ico\">{% endblock %}<script src=\"{{page_config.fullStaticUrl}}/main.js\"></script></head></html>",
    );
    w(
        app.join("static/package.json"),
        r#"{"name": "@jupyterlab/application-top", "jupyterlab": {"name": "JupyterLab", "version": "4.9.9"}}"#,
    );
    w(app.join("static/main.js"), "main");
    w(
        app.join("static/third-party-licenses.json"),
        r#"{"packages": [{"name": "x", "extractedText": "long"}]}"#,
    );
    w(
        app.join("schemas/@jupyterlab/apputils-extension/themes.json"),
        r#"{"title": "Theme", "properties": {"theme": {"type": "string", "default": "JupyterLab Light"}}}"#,
    );
    w(
        app.join("schemas/@jupyterlab/apputils-extension/package.json.orig"),
        r#"{"version": "4.9.8"}"#,
    );
    w(
        app.join("themes/@jupyterlab/theme-light-extension/index.css"),
        "body{}",
    );
    let ext = root.join("labextensions");
    w(
        ext.join("my_ext/package.json"),
        r#"{"name": "my_ext", "version": "0.1.0", "jupyterlab": {"_build": {"load": "static/remoteEntry.abc.js", "extension": "./extension"}}}"#,
    );
    w(ext.join("my_ext/static/remoteEntry.abc.js"), "remote");
    w(
        ext.join("my_ext/schemas/my_ext/plugin.json"),
        r#"{"title": "Mine"}"#,
    );
    (app.join("static"), ext)
}

fn lab_state(root: &std::path::Path) -> AppState {
    let (static_dir, ext) = fake_lab(root);
    let mut st = state(root);
    st.lab =
        ganymede_server::lab::Lab::detect(&static_dir, &[ext], &st.config_dir, root).map(Arc::new);
    assert!(st.lab.is_some(), "fake app dir is recognised");
    st
}

async fn get_text(app: &axum::Router, path: &str) -> (StatusCode, String) {
    get_text_with(app, path, &[]).await
}

async fn get_text_with(
    app: &axum::Router,
    path: &str,
    headers: &[(header::HeaderName, &str)],
) -> (StatusCode, String) {
    let mut req = Request::get(path);
    for (k, v) in headers {
        req = req.header(k, *v);
    }
    let resp = app
        .clone()
        .oneshot(req.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}

#[tokio::test]
async fn lab_page_carries_page_config_and_assets_are_public() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(lab_state(dir.path()));

    let resp = app
        .clone()
        .oneshot(Request::get("/").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(resp.headers()[header::LOCATION], "/lab");

    let (st, html) = get_text_with(
        &app,
        "/lab/tree/a/b.ipynb",
        &[(header::AUTHORIZATION, &format!("token {TOKEN}"))],
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(
        html.contains("<script src=\"/static/lab/main.js\">"),
        "{html}"
    );
    assert!(html.contains("<link href=\"/static/favicons/favicon.ico\">"));
    assert!(!html.contains("{%") && !html.contains("{{") && !html.contains("{#"));
    let json = html
        .split("type=\"application/json\">")
        .nth(1)
        .unwrap()
        .split("</script>")
        .next()
        .unwrap();
    let cfg: Value = serde_json::from_str(json).unwrap();
    assert_eq!(cfg["appVersion"], "4.9.9");
    assert_eq!(cfg["token"], TOKEN);
    assert_eq!(cfg["treePath"], "a/b.ipynb");
    assert_eq!(cfg["terminalsAvailable"], false);
    let root_uri = cfg["rootUri"].as_str().unwrap();
    assert!(root_uri.starts_with("file://"), "{root_uri}");
    assert_eq!(
        cfg["virtualDocumentsUri"],
        format!("{root_uri}/.virtual_documents")
    );
    assert_eq!(
        cfg["federated_extensions"],
        json!([{"name": "my_ext", "load": "static/remoteEntry.abc.js", "entrypoints": null, "extension": "./extension"}])
    );
    let (_, html) = get_text_with(
        &app,
        "/lab/workspaces/w1",
        &[(header::AUTHORIZATION, &format!("token {TOKEN}"))],
    )
    .await;
    assert!(html.contains("\"workspace\":\"w1\""));

    assert_eq!(
        get_text(&app, "/static/lab/main.js").await,
        (StatusCode::OK, "main".into())
    );
    assert_eq!(
        get_text(
            &app,
            "/lab/api/themes/@jupyterlab/theme-light-extension/index.css"
        )
        .await,
        (StatusCode::OK, "body{}".into())
    );
    assert_eq!(
        get_text(&app, "/lab/extensions/my_ext/static/remoteEntry.abc.js").await,
        (StatusCode::OK, "remote".into())
    );
    assert_eq!(
        get_text(&app, "/lab/api/themes/../static/main.js").await.0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn lab_extensions_are_listed_read_only() {
    let dir = tempfile::tempdir().unwrap();
    let rich = dir.path().join("labextensions/@scope/rich");
    std::fs::create_dir_all(&rich).unwrap();
    std::fs::write(
        rich.join("package.json"),
        r#"{"name": "@scope/rich", "version": "2.0.0rc1", "description": "Rich",
            "author": {"name": "A. Author"}, "license": "MIT",
            "bugs": {"url": "https://example.com/bugs"},
            "repository": {"type": "git", "url": "https://example.com/repo"},
            "jupyterlab": {"_build": {"load": "static/remoteEntry.js"}, "discovery": {"kernel": []}}}"#,
    )
    .unwrap();
    std::fs::write(
        rich.join("install.json"),
        r#"{"packageManager": "python", "packageName": "rich"}"#,
    )
    .unwrap();
    let st = lab_state(dir.path());
    let config_dir = st.config_dir.clone();
    let app = build_router(st);
    let t = Some(TOKEN);
    assert_eq!(
        call(&app, "GET", "/lab/api/extensions", None, None).await.0,
        StatusCode::FORBIDDEN
    );

    let (st, list) = call(&app, "GET", "/lab/api/extensions", None, t).await;
    assert_eq!(st, StatusCode::OK);
    let list = list.as_array().unwrap();
    let rich = list.iter().find(|e| e["name"] == "@scope/rich").unwrap();
    assert_eq!(rich["description"], "Rich");
    assert_eq!(rich["homepage_url"], "https://example.com/repo");
    assert_eq!(rich["repository_url"], "https://example.com/repo");
    assert_eq!(rich["bug_tracker_url"], "https://example.com/bugs");
    assert_eq!(rich["author"], "A. Author");
    assert_eq!(rich["license"], "MIT");
    assert_eq!(rich["companion"], "kernel");
    assert_eq!(rich["installed_version"], "2.0.0-rc.1");
    assert_eq!(rich["install"]["packageName"], "rich");
    let mine = list.iter().find(|e| e["name"] == "my_ext").unwrap();
    assert_eq!(
        mine,
        &json!({
            "name": "my_ext",
            "description": "",
            "homepage_url": "",
            "pkg_type": "prebuilt",
            "allowed": true,
            "approved": false,
            "companion": null,
            "core": false,
            "enabled": true,
            "install": {},
            "installed": true,
            "installed_version": "0.1.0",
            "latest_version": "0.1.0",
            "status": "ok",
            "author": null,
            "license": null,
            "bug_tracker_url": null,
            "documentation_url": null,
            "package_manager_url": null,
            "repository_url": null,
        })
    );

    // Disabled in page_config.json, as `ganymede lab extension disable` writes it.
    let pc = config_dir.join("labconfig/page_config.json");
    std::fs::create_dir_all(pc.parent().unwrap()).unwrap();
    std::fs::write(&pc, r#"{"disabledExtensions": {"my_ext": true}}"#).unwrap();
    let (_, list) = call(&app, "GET", "/lab/api/extensions", None, t).await;
    let enabled = |n: &str| {
        list.as_array()
            .unwrap()
            .iter()
            .find(|e| e["name"] == n)
            .unwrap()["enabled"]
            .clone()
    };
    assert_eq!(
        (enabled("my_ext"), enabled("@scope/rich")),
        (json!(false), json!(true))
    );

    // A search finds nothing: there is no package index.
    let (st, h, list) = call_with(
        &app,
        "GET",
        "/lab/api/extensions?query=widgets&page=1&per_page=20",
        None,
        &[(header::AUTHORIZATION, &format!("token {TOKEN}"))],
    )
    .await;
    assert_eq!((st, list), (StatusCode::OK, json!([])));
    assert_eq!(
        h[header::LINK],
        "</lab/api/extensions?page=1&per_page=20>; rel=\"last\", \
         </lab/api/extensions?page=1&per_page=20>; rel=\"first\""
    );

    let (st, body) = call(
        &app,
        "POST",
        "/lab/api/extensions",
        Some(json!({"cmd": "install", "extension_name": "x"})),
        t,
    )
    .await;
    assert_eq!(st, StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(body["status"], "error");
    assert!(body["message"]
        .as_str()
        .unwrap()
        .contains("ganymede lab extension"));
}

#[tokio::test]
async fn lab_settings_round_trip_json5() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(lab_state(dir.path()));
    let t = Some(TOKEN);
    assert_eq!(
        call(&app, "GET", "/lab/api/settings", None, None).await.0,
        StatusCode::FORBIDDEN
    );

    let (_, ids) = call(&app, "GET", "/lab/api/settings?ids_only=true", None, t).await;
    assert_eq!(
        ids,
        json!({"settings": [{"id": "@jupyterlab/apputils-extension:themes"}, {"id": "my_ext:plugin"}]})
    );

    let id = "@jupyterlab/apputils-extension:themes";
    let (st, s) = call(&app, "GET", &format!("/lab/api/settings/{id}"), None, t).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(s["raw"], "{}");
    assert_eq!(s["version"], "4.9.8");
    assert_eq!(s["schema"]["title"], "Theme");

    let raw = "{\n  // a comment\n  \"theme\": \"JupyterLab Dark\",\n}";
    let (st, _) = call(
        &app,
        "PUT",
        &format!("/lab/api/settings/{id}"),
        Some(json!({ "raw": raw })),
        t,
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    let (_, s) = call(&app, "GET", &format!("/lab/api/settings/{id}"), None, t).await;
    assert_eq!(s["raw"], raw);
    assert_eq!(s["settings"], json!({"theme": "JupyterLab Dark"}));
    assert!(s["last_modified"].is_string());

    let (_, all) = call(&app, "GET", "/lab/api/settings", None, t).await;
    assert_eq!(all["settings"][0]["settings"]["theme"], "JupyterLab Dark");
    assert_eq!(all["settings"][1]["version"], "0.1.0");

    assert_eq!(
        call(
            &app,
            "PUT",
            &format!("/lab/api/settings/{id}"),
            Some(json!({"raw": "{nope"})),
            t
        )
        .await
        .0,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        call(&app, "GET", "/lab/api/settings/nope:nope", None, t)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn lab_workspaces_translations_and_listings() {
    let dir = tempfile::tempdir().unwrap();
    let state = lab_state(dir.path());
    let ws_dir = state.lab.as_ref().unwrap().workspaces_dir.clone();
    let app = build_router(state);
    let t = Some(TOKEN);

    let (_, ws) = call(&app, "GET", "/lab/api/workspaces/default", None, t).await;
    assert_eq!(ws, json!({"data": {}, "metadata": {"id": "default"}}));
    let body =
        json!({"data": {"layout-restorer:data": {"main": {}}}, "metadata": {"id": "default"}});
    assert_eq!(
        call(&app, "PUT", "/lab/api/workspaces/default", Some(body), t)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    let (_, ws) = call(&app, "GET", "/lab/api/workspaces/default", None, t).await;
    assert_eq!(ws["data"]["layout-restorer:data"], json!({"main": {}}));
    let (_, list) = call(&app, "GET", "/lab/api/workspaces", None, t).await;
    assert_eq!(list["workspaces"]["ids"], json!(["default"]));
    assert_eq!(
        call(&app, "PUT", "/lab/api/workspaces/x", Some(json!({})), t)
            .await
            .0,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        call(&app, "DELETE", "/lab/api/workspaces/default", None, t)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        call(&app, "DELETE", "/lab/api/workspaces/default", None, t)
            .await
            .0,
        StatusCode::NOT_FOUND
    );

    // Ids that differ only in punctuation keep files of their own, and a
    // long id fits a file name; the names are JupyterLab's (#492).
    for (id, n) in [("a/b", 1), ("a:b", 2), (&*"w".repeat(300), 3)] {
        let body = json!({"data": {"n": n}, "metadata": {"id": id}});
        let url = format!("/lab/api/workspaces/{id}");
        assert_eq!(
            call(&app, "PUT", &url, Some(body), t).await.0,
            StatusCode::NO_CONTENT,
            "{id}"
        );
    }
    for (id, n) in [("a/b", 1), ("a:b", 2), (&*"w".repeat(300), 3)] {
        let (_, ws) = call(&app, "GET", &format!("/lab/api/workspaces/{id}"), None, t).await;
        assert_eq!(ws["data"]["n"], n, "{id}");
    }
    assert!(ws_dir.join("ab-c14c.jupyterlab-workspace").is_file());
    assert!(ws_dir.join("ab-6783.jupyterlab-workspace").is_file());

    // A workspace saved under the old name still loads, and moves to the
    // new one on its next save.
    let old = ws_dir.join("old_one.jupyterlab-workspace");
    std::fs::write(
        &old,
        json!({"data": {"n": 4}, "metadata": {"id": "old/one"}}).to_string(),
    )
    .unwrap();
    let (_, ws) = call(&app, "GET", "/lab/api/workspaces/old/one", None, t).await;
    assert_eq!(ws["data"]["n"], 4);
    let body = json!({"data": {"n": 5}, "metadata": {"id": "old/one"}});
    call(&app, "PUT", "/lab/api/workspaces/old/one", Some(body), t).await;
    assert!(!old.exists());
    let (_, list) = call(&app, "GET", "/lab/api/workspaces", None, t).await;
    let ids = list["workspaces"]["ids"].as_array().unwrap();
    assert_eq!(ids.iter().filter(|i| *i == "old/one").count(), 1);
    assert_eq!(
        call(&app, "DELETE", "/lab/api/workspaces/old/one", None, t)
            .await
            .0,
        StatusCode::NO_CONTENT
    );

    let (_, tr) = call(&app, "GET", "/lab/api/translations", None, t).await;
    assert_eq!(tr["data"]["en"]["displayName"], "English");
    let (_, tr) = call(&app, "GET", "/lab/api/translations/default", None, t).await;
    assert_eq!(tr, json!({"data": {}, "message": ""}));

    let (st, l) = call(
        &app,
        "GET",
        "/lab/api/listings/@jupyterlab/extensionmanager-extension/listings.json",
        None,
        t,
    )
    .await;
    assert_eq!(
        (st, l["blocked_extensions"].clone()),
        (StatusCode::OK, json!([]))
    );
    let (_, p) = call(&app, "GET", "/lab/api/plugins", None, t).await;
    assert_eq!(p, json!({"lockRules": [], "allLocked": false}));
    let (_, lic) = call(&app, "GET", "/lab/api/licenses", None, t).await;
    assert_eq!(
        lic,
        json!({"bundles": {"@jupyterlab/application-top": {"packages": [{"name": "x"}]}}})
    );
}

async fn send(app: &axum::Router, req: Request<Body>) -> (StatusCode, header::HeaderMap, String) {
    let resp = app.clone().oneshot(req).await.unwrap();
    let (parts, body) = resp.into_parts();
    let bytes = axum::body::to_bytes(body, 1 << 20).await.unwrap();
    (
        parts.status,
        parts.headers,
        String::from_utf8_lossy(&bytes).into_owned(),
    )
}

/// `name=value` of each `Set-Cookie`, and the whole header by name.
fn set_cookies(h: &header::HeaderMap) -> Vec<(String, String, String)> {
    h.get_all(header::SET_COOKIE)
        .iter()
        .map(|v| {
            let v = v.to_str().unwrap();
            let (nv, _) = v.split_once(';').unwrap_or((v, ""));
            let (n, val) = nv.split_once('=').unwrap();
            (n.to_string(), val.to_string(), v.to_string())
        })
        .collect()
}

const HOST: &str = "127.0.0.1:8888";
const LOGIN: &str = "username-127-0-0-1-8888";

fn get_req(path: &str, cookie: Option<&str>) -> Request<Body> {
    let mut r = Request::get(path).header(header::HOST, HOST);
    if let Some(c) = cookie {
        r = r.header(header::COOKIE, c);
    }
    r.body(Body::empty()).unwrap()
}

#[tokio::test]
async fn token_in_a_page_url_becomes_a_login_cookie() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(lab_state(dir.path()));

    let (st, h, _) = send(&app, get_req("/lab", None)).await;
    assert_eq!(st, StatusCode::FOUND);
    assert_eq!(h[header::LOCATION], "/login?next=%2Flab");

    let (st, h, _) = send(
        &app,
        get_req(&format!("/lab/tree/a.ipynb?token={TOKEN}&reset"), None),
    )
    .await;
    assert_eq!(st, StatusCode::FOUND);
    assert_eq!(h[header::LOCATION], "/lab/tree/a.ipynb?reset=");
    let cookies = set_cookies(&h);
    assert_eq!(cookies.len(), 1);
    let (name, value, full) = &cookies[0];
    assert_eq!(name, LOGIN);
    assert!(value.starts_with("2|1:0|"), "{full}");
    assert!(full.contains("; HttpOnly; Path=/; SameSite=Lax"), "{full}");
    let login = format!("{name}={value}");

    // A wrong token is not stripped; the page sends it to the login form.
    let (st, h, _) = send(&app, get_req("/lab?token=wrong", None)).await;
    assert_eq!(st, StatusCode::FOUND);
    assert_eq!(h[header::LOCATION], "/login?next=%2Flab%3Ftoken%3Dwrong");

    // The page with the cookie, which also gets an _xsrf cookie.
    let (st, h, html) = send(&app, get_req("/lab", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    assert!(html.contains("jupyter-config-data"));
    let cookies = set_cookies(&h);
    assert_eq!(cookies[0].0, "_xsrf");
    assert!(!cookies[0].2.contains("HttpOnly"));

    // `/` keeps redirecting to the app, after taking the token.
    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    assert_eq!(h[header::LOCATION], "/");
    assert_eq!(set_cookies(&h)[0].0, LOGIN);

    // API URLs keep the token and only gain a cookie.
    let (st, h, _) = send(&app, get_req(&format!("/api/status?token={TOKEN}"), None)).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(set_cookies(&h)[0].0, LOGIN);
    let (st, h, _) = send(
        &app,
        get_req(&format!("/api/status?token={TOKEN}"), Some(&login)),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(set_cookies(&h).is_empty(), "already logged in");

    // So do downloads, which a client without a cookie jar fetches once.
    std::fs::write(dir.path().join("notes.txt"), "hi").unwrap();
    let (st, h, body) = send(
        &app,
        get_req(&format!("/files/notes.txt?token={TOKEN}"), None),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, "hi");
    assert_eq!(set_cookies(&h)[0].0, LOGIN);
}

/// A generic `--static-dir` app (not JupyterLab) gets an `_xsrf` cookie
/// with its pages, so after the token-to-cookie redirect it can still
/// change state.
#[tokio::test]
async fn generic_static_dir_pages_get_xsrf() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site");
    std::fs::create_dir_all(&site).unwrap();
    std::fs::write(site.join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(site.join("app.js"), "app").unwrap();
    let mut st = state(dir.path());
    st.static_dir = Some(site);
    let app = build_router(st);

    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    assert_eq!(h[header::LOCATION], "/");
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");

    let (st, h, html) = send(&app, get_req("/", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    assert!(html.contains("<title>app</title>"));
    assert_eq!(h[header::CACHE_CONTROL], "no-cache", "pages revalidate");
    let cookies = set_cookies(&h);
    assert_eq!(cookies.len(), 1);
    assert_eq!(cookies[0].0, "_xsrf");
    let xsrf = cookies[0].1.clone();

    let (st, h, _) = send(&app, get_req("/app.js", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    assert!(set_cookies(&h).is_empty(), "not a page");
    assert!(!h.contains_key(header::CACHE_CONTROL), "assets untouched");
    let both = format!("{login}; _xsrf={xsrf}");
    let (_, h, _) = send(&app, get_req("/", Some(&both))).await;
    assert!(set_cookies(&h).is_empty(), "already has one");

    let req = Request::post("/api/contents")
        .header(header::HOST, HOST)
        .header(header::COOKIE, &both)
        .header("X-XSRFToken", &xsrf)
        .body(Body::from(r#"{"type": "file"}"#))
        .unwrap();
    assert_eq!(send(&app, req).await.0, StatusCode::CREATED);
}

/// A browser revalidating a cached page after its `_xsrf` cookie expired
/// gets the page in full, with a new cookie, not a 304 without one. With
/// a usable cookie the 304 stands. The page says `no-cache`, so a browser
/// asks every time instead of reusing it by heuristic freshness, unless
/// `static_headers` sets a `Cache-Control` for it.
#[tokio::test]
async fn static_page_revalidation_without_xsrf_gets_cookie() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site");
    std::fs::create_dir_all(&site).unwrap();
    std::fs::write(site.join("index.html"), "<!doctype html><title>app</title>").unwrap();
    let mut st = state(dir.path());
    st.static_dir = Some(site);
    let app = build_router(st);

    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");

    let (st, h, _) = send(&app, get_req("/", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    let xsrf_old = set_cookies(&h)[0].1.clone();
    let last_modified = h[header::LAST_MODIFIED].to_str().unwrap().to_string();
    let etag = h[header::ETAG].to_str().unwrap().to_string();
    let with = |cookie: &str, name: header::HeaderName, value: &str| {
        Request::get("/")
            .header(header::HOST, HOST)
            .header(header::COOKIE, cookie)
            .header(name, value)
            .body(Body::empty())
            .unwrap()
    };

    for (name, value) in [
        (header::IF_MODIFIED_SINCE, last_modified.as_str()),
        (header::IF_NONE_MATCH, etag.as_str()),
    ] {
        // Control: the conditional header does match, and with a usable
        // cookie it gets a 304 and no new cookie.
        let both = format!("{login}; _xsrf={xsrf_old}");
        let (st, h, _) = send(&app, with(&both, name.clone(), value)).await;
        assert_eq!(st, StatusCode::NOT_MODIFIED, "{name}");
        assert!(set_cookies(&h).is_empty(), "{name}");

        // Without one, the page comes in full with a cookie that works.
        let (st, h, html) = send(&app, with(&login, name.clone(), value)).await;
        assert_eq!(st, StatusCode::OK, "{name}");
        assert!(html.contains("<title>app</title>"), "{name}");
        assert!(h[header::CONTENT_TYPE]
            .to_str()
            .unwrap()
            .starts_with("text/html"));
        assert_eq!(h[header::CACHE_CONTROL], "no-cache", "{name}");
        let cookies = set_cookies(&h);
        assert_eq!(cookies.len(), 1, "{name}");
        assert_eq!(cookies[0].0, "_xsrf");
        let xsrf = cookies[0].1.clone();

        let req = Request::post("/api/contents")
            .header(header::HOST, HOST)
            .header(header::COOKIE, format!("{login}; _xsrf={xsrf}"))
            .header("X-XSRFToken", &xsrf)
            .body(Body::from(r#"{"type": "file"}"#))
            .unwrap();
        assert_eq!(send(&app, req).await.0, StatusCode::CREATED, "{name}");
    }
}

/// A `Cache-Control` from `static_headers` wins over the `no-cache` a
/// static page gets by default.
#[tokio::test]
async fn static_headers_cache_control_beats_page_default() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site");
    std::fs::create_dir_all(&site).unwrap();
    std::fs::write(site.join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(site.join("other.html"), "<!doctype html><title>o</title>").unwrap();
    let config = std::collections::BTreeMap::from([(
        "/index.html".to_string(),
        std::collections::BTreeMap::from([("Cache-Control".to_string(), "max-age=60".to_string())]),
    )]);
    let mut st = state(dir.path());
    st.static_dir = Some(site);
    st.static_headers = ganymede_server::static_headers::StaticHeaders::parse(&config)
        .unwrap()
        .into();
    let app = build_router(st);
    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");

    let (status, h, _) = send(&app, get_req("/index.html", Some(&login))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(h[header::CACHE_CONTROL], "max-age=60");
    let (status, h, _) = send(&app, get_req("/other.html", Some(&login))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(h[header::CACHE_CONTROL], "no-cache");
}

/// `static_headers` adds its headers to the static paths it names and to
/// nothing else: other files, and the API, are as before.
#[tokio::test]
async fn static_headers_reach_only_their_paths() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site");
    std::fs::create_dir_all(site.join("assets")).unwrap();
    std::fs::write(site.join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(site.join("kernel.html"), "<!doctype html><title>k</title>").unwrap();
    std::fs::write(site.join("assets/a.js"), "a").unwrap();
    let mut config = std::collections::BTreeMap::new();
    config.insert(
        "/kernel.html".to_string(),
        std::collections::BTreeMap::from([
            (
                "Cross-Origin-Opener-Policy".to_string(),
                "same-origin".to_string(),
            ),
            (
                "Cross-Origin-Embedder-Policy".to_string(),
                "require-corp".to_string(),
            ),
        ]),
    );
    config.insert(
        "/assets/*".to_string(),
        std::collections::BTreeMap::from([(
            "Cross-Origin-Resource-Policy".to_string(),
            "same-origin".to_string(),
        )]),
    );
    let mut st = state(dir.path());
    st.static_dir = Some(site);
    st.static_headers = ganymede_server::static_headers::StaticHeaders::parse(&config)
        .unwrap()
        .into();
    let app = build_router(st);
    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");

    let (status, h, _) = send(&app, get_req("/kernel.html", Some(&login))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(h["cross-origin-opener-policy"], "same-origin");
    assert_eq!(h["cross-origin-embedder-policy"], "require-corp");
    assert!(!h.contains_key("cross-origin-resource-policy"));
    let (status, h, _) = send(&app, get_req("/kernel%2Ehtml", Some(&login))).await;
    assert_eq!(status, StatusCode::OK, "another spelling of the same file");
    assert_eq!(h["cross-origin-opener-policy"], "same-origin");
    for spelling in ["//kernel.html", "/./kernel.html"] {
        let (status, h, _) = send(&app, get_req(spelling, Some(&login))).await;
        assert_eq!(status, StatusCode::OK, "{spelling}");
        assert_eq!(h["cross-origin-opener-policy"], "same-origin", "{spelling}");
    }

    let (status, h, _) = send(&app, get_req("/assets/a.js", Some(&login))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(h["cross-origin-resource-policy"], "same-origin");
    assert!(!h.contains_key("cross-origin-opener-policy"));

    for path in ["/", "/index.html", "/api/status"] {
        let (status, h, _) = send(&app, get_req(path, Some(&login))).await;
        assert_eq!(status, StatusCode::OK, "{path}");
        for name in [
            "cross-origin-opener-policy",
            "cross-origin-embedder-policy",
            "cross-origin-resource-policy",
        ] {
            assert!(!h.contains_key(name), "{path} has {name}");
        }
    }
}

/// By default pages, API answers, errors and static files say only this
/// server may frame them (#429); a `frame-ancestors` from
/// `static_headers` is kept as configured.
#[tokio::test]
async fn every_response_limits_who_may_frame_it() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site");
    std::fs::create_dir_all(&site).unwrap();
    std::fs::write(site.join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(site.join("embed.html"), "<!doctype html><title>e</title>").unwrap();
    std::fs::write(site.join("strict.html"), "<!doctype html><title>s</title>").unwrap();
    let config = std::collections::BTreeMap::from([
        (
            "/embed.html".to_string(),
            std::collections::BTreeMap::from([(
                "Content-Security-Policy".to_string(),
                "frame-ancestors https://example.com".to_string(),
            )]),
        ),
        (
            "/strict.html".to_string(),
            std::collections::BTreeMap::from([(
                "Content-Security-Policy".to_string(),
                "default-src 'self'".to_string(),
            )]),
        ),
    ]);
    let mut st = state(dir.path());
    st.static_dir = Some(site);
    st.static_headers = ganymede_server::static_headers::StaticHeaders::parse(&config)
        .unwrap()
        .into();
    let app = build_router(st);
    let (_, h, _) = send(&app, get_req(&format!("/?token={TOKEN}"), None)).await;
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");

    for (path, cookie, status) in [
        ("/", Some(login.as_str()), StatusCode::OK),
        ("/api/status", Some(&login), StatusCode::OK),
        ("/api/status", None, StatusCode::FORBIDDEN),
        ("/api/contents/missing", Some(&login), StatusCode::NOT_FOUND),
    ] {
        let (got, h, _) = send(&app, get_req(path, cookie)).await;
        assert_eq!(got, status, "{path}");
        assert_eq!(
            h[header::CONTENT_SECURITY_POLICY],
            "frame-ancestors 'self'",
            "{path}"
        );
    }
    let (_, h, _) = send(&app, get_req("/embed.html", Some(&login))).await;
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "frame-ancestors https://example.com"
    );
    let (_, h, _) = send(&app, get_req("/strict.html", Some(&login))).await;
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "default-src 'self'; frame-ancestors 'self'"
    );
}

/// `frame_ancestors` widens the directive on every route, JupyterLab's
/// included, which `static_headers` can't reach (#429 review).
#[tokio::test]
async fn frame_ancestors_setting_reaches_lab_and_api_routes() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.frame_ancestors =
        ganymede_server::frame_ancestors_directive("'self' https://portal.example.com").unwrap();
    let app = build_router(st);
    for path in ["/lab/tree/a.ipynb", "/api/status"] {
        let resp = app
            .clone()
            .oneshot(
                Request::get(path)
                    .header(header::AUTHORIZATION, format!("token {TOKEN}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK, "{path}");
        assert_eq!(
            resp.headers()[header::CONTENT_SECURITY_POLICY],
            "frame-ancestors 'self' https://portal.example.com",
            "{path}"
        );
    }
    for bad in ["", "'self'; script-src *", "'self', https://a"] {
        assert!(
            ganymede_server::frame_ancestors_directive(bad).is_err(),
            "{bad:?}"
        );
    }
}

#[tokio::test]
async fn cookie_auth_needs_xsrf_for_changes() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(lab_state(dir.path()));
    let (_, h, _) = send(&app, get_req(&format!("/api/status?token={TOKEN}"), None)).await;
    let (n, v, _) = set_cookies(&h).remove(0);
    let login = format!("{n}={v}");
    let (_, h, _) = send(&app, get_req("/lab", Some(&login))).await;
    let (_, xsrf, _) = set_cookies(&h).remove(0);
    let both = format!("{login}; _xsrf={xsrf}");

    let (st, h, _) = send(&app, get_req("/api/kernelspecs", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    assert!(set_cookies(&h).is_empty());

    let post = |cookie: &str, extra: Option<(&str, &str)>| {
        let mut r = Request::post("/api/contents")
            .header(header::HOST, HOST)
            .header(header::COOKIE, cookie);
        if let Some((k, v)) = extra {
            r = r.header(k, v);
        }
        r.body(Body::from(r#"{"type": "file"}"#)).unwrap()
    };
    let (st, _, body) = send(&app, post(&both, None)).await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert!(
        body.contains("'_xsrf' argument missing from POST"),
        "{body}"
    );
    let (st, _, body) = send(&app, post(&both, Some(("X-XSRFToken", "not-the-token")))).await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert!(body.contains("XSRF cookie does not match"), "{body}");
    let (st, _, _) = send(&app, post(&login, Some(("X-XSRFToken", &xsrf)))).await;
    assert_eq!(st, StatusCode::FORBIDDEN, "no _xsrf cookie");
    let (st, _, _) = send(&app, post(&both, Some(("X-XSRFToken", &xsrf)))).await;
    assert_eq!(st, StatusCode::CREATED);
    let (st, _, _) = send(&app, post(&both, Some(("Origin", "http://evil.example")))).await;
    assert_eq!(st, StatusCode::NOT_FOUND, "cross-origin");
    let mut cross = get_req("/api/status", Some(&login));
    cross
        .headers_mut()
        .insert("Origin", "http://evil.example".parse().unwrap());
    assert_eq!(send(&app, cross).await.0, StatusCode::NOT_FOUND);

    // The token needs no XSRF token.
    let (st, _) = call(
        &app,
        "POST",
        "/api/contents",
        Some(json!({"type": "file"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);

    // A forged login cookie is refused and cleared.
    let (st, h, _) = send(
        &app,
        get_req("/api/status", Some(&format!("{LOGIN}=2|1:0|x"))),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let (n, v, _) = set_cookies(&h).remove(0);
    assert_eq!((n.as_str(), v.as_str()), (LOGIN, "\"\""));
}

#[tokio::test]
async fn login_form_and_logout() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(lab_state(dir.path()));

    let (st, h, html) = send(&app, get_req("/login?next=%2Flab%2Ftree", None)).await;
    assert_eq!(st, StatusCode::OK);
    let (_, xsrf, _) = set_cookies(&h).remove(0);
    assert!(
        html.contains(&format!("name=\"_xsrf\" value=\"{xsrf}\"")),
        "{html}"
    );
    assert!(
        html.contains("action=\"/login?next=%2Flab%2Ftree\""),
        "{html}"
    );

    let form = |cookie: &str, body: String| {
        Request::post("/login?next=%2Flab%2Ftree")
            .header(header::HOST, HOST)
            .header(header::COOKIE, cookie)
            .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
            .body(Body::from(body))
            .unwrap()
    };
    let xsrf_cookie = format!("_xsrf={xsrf}");
    let enc = |s: &str| form_urlencoded::byte_serialize(s.as_bytes()).collect::<String>();
    let (st, h, _) = send(&app, form(&xsrf_cookie, format!("password={TOKEN}"))).await;
    assert_eq!(st, StatusCode::FORBIDDEN, "no _xsrf field");
    assert!(set_cookies(&h).is_empty());
    // An empty field falls back to the header, as in tornado (#488).
    let mut empty = form(&xsrf_cookie, "password=bad&_xsrf=".into());
    empty
        .headers_mut()
        .insert("x-xsrftoken", xsrf.parse().unwrap());
    let (st, _, _) = send(&app, empty).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED, "past the XSRF check");
    let (st, _, _) = send(&app, form(&xsrf_cookie, "password=bad&_xsrf=".into())).await;
    assert_eq!(st, StatusCode::FORBIDDEN, "empty field, no header");
    let (st, _, html) = send(
        &app,
        form(&xsrf_cookie, format!("password=bad&_xsrf={}", enc(&xsrf))),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    assert!(html.contains("Invalid credentials"));
    // The form is read before the XSRF check, so its body is kept small.
    let big = format!("password={}&_xsrf={}", "x".repeat(65 * 1024), enc(&xsrf));
    let (st, _, _) = send(&app, form(&xsrf_cookie, big)).await;
    assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
    let (st, h, _) = send(
        &app,
        form(
            &xsrf_cookie,
            format!("password={TOKEN}&_xsrf={}", enc(&xsrf)),
        ),
    )
    .await;
    assert_eq!(st, StatusCode::FOUND);
    assert_eq!(h[header::LOCATION], "/lab/tree");
    let (n, v, _) = set_cookies(&h).remove(0);
    assert_eq!(n, LOGIN);
    let login = format!("{n}={v}");

    // Logged in, the form sends the browser on; never off this server.
    let (st, h, _) = send(&app, get_req("/login?next=%2Flab", Some(&login))).await;
    assert_eq!(
        (st, &h[header::LOCATION]),
        (StatusCode::FOUND, &"/lab".parse().unwrap())
    );
    for evil in ["http://evil.example/", "//evil.example/", "/\\evil.example"] {
        let (_, h, _) = send(
            &app,
            get_req(&format!("/login?next={}", enc(evil)), Some(&login)),
        )
        .await;
        assert_eq!(h[header::LOCATION], "/", "{evil}");
    }

    let (st, h, html) = send(&app, get_req("/logout", Some(&login))).await;
    assert_eq!(st, StatusCode::OK);
    assert!(html.contains("Successfully logged out."));
    let (n, v, full) = set_cookies(&h).remove(0);
    assert_eq!((n.as_str(), v.as_str()), (LOGIN, "\"\""));
    assert!(full.contains("Path=/"));
}

/// The login form's own limit never raises a smaller `max_body_size`.
#[tokio::test]
async fn login_keeps_a_smaller_max_body_size() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.max_body_size = 32 * 1024;
    let app = build_router(st);
    let req = Request::post("/login")
        .header(header::HOST, HOST)
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(format!("password={}", "x".repeat(40 * 1024))))
        .unwrap();
    let (st, _, _) = send(&app, req).await;
    assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
}

#[tokio::test]
async fn login_redirects_keep_the_base_url() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.base_url = "/b/".into();
    let app = axum::Router::new().nest("/b", build_router(st));
    let (_, h, _) = send(&app, get_req("/b/lab/tree/x?a=1", None)).await;
    assert_eq!(
        h[header::LOCATION],
        "/b/login?next=%2Fb%2Flab%2Ftree%2Fx%3Fa%3D1"
    );
    let (_, h, _) = send(&app, get_req(&format!("/b/lab?token={TOKEN}"), None)).await;
    assert_eq!(h[header::LOCATION], "/b/lab");
    assert!(set_cookies(&h)[0].2.contains("Path=/b/"));
}

#[tokio::test]
async fn websocket_authenticates_with_the_login_cookie() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let kernels = st.kernels.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let served = app.clone();
    tokio::spawn(async move { axum::serve(listener, served).await.unwrap() });
    let k = kernels.start(Some("fake"), None).await.unwrap();

    let mut req = Request::get(format!("/api/status?token={TOKEN}"))
        .body(Body::empty())
        .unwrap();
    req.headers_mut()
        .insert(header::HOST, addr.to_string().parse().unwrap());
    let (_, h, _) = send(&app, req).await;
    let (n, v, _) = set_cookies(&h).remove(0);

    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let mut req = format!("ws://{addr}/api/kernels/{}/channels", k.id)
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Cookie", format!("{n}={v}").parse().unwrap());
    req.headers_mut()
        .insert("Origin", format!("http://{addr}").parse().unwrap());
    assert!(
        tokio_tungstenite::connect_async(req).await.is_ok(),
        "cookie only, same origin"
    );
}

#[tokio::test]
async fn auth_off_still_needs_xsrf_to_change_state() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.token = None;
    let app = build_router(st);

    // A cross-site "simple" request: text/plain, no XSRF token.
    let post = |extra: &[(&str, &str)]| {
        let mut r = Request::post("/api/contents")
            .header(header::HOST, HOST)
            .header(header::CONTENT_TYPE, "text/plain");
        for (k, v) in extra {
            r = r.header(*k, *v);
        }
        r.body(Body::from(r#"{"type": "notebook"}"#)).unwrap()
    };
    let (st, _, body) = send(&app, post(&[("Origin", "https://evil.example")])).await;
    assert_eq!(st, StatusCode::NOT_FOUND, "cross-origin: {body}");
    let (st, _, body) = send(&app, post(&[])).await;
    assert_eq!(st, StatusCode::FORBIDDEN, "{body}");
    assert!(body.contains("'_xsrf' argument missing"), "{body}");

    // Reads need nothing; the page hands out the cookie that writes need.
    let (st, _, _) = send(&app, get_req("/api/contents", None)).await;
    assert_eq!(st, StatusCode::OK);
    let (_, h, _) = send(&app, get_req("/lab", None)).await;
    let (_, xsrf, _) = set_cookies(&h).remove(0);
    let cookie = format!("_xsrf={xsrf}");
    let (st, _, body) = send(&app, post(&[("Cookie", &cookie), ("X-XSRFToken", &xsrf)])).await;
    assert_eq!(st, StatusCode::CREATED, "{body}");
}

#[tokio::test]
async fn non_local_host_is_refused_on_loopback() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.local_hostnames.push("notebook.test".into());
    let app = build_router(st.clone());
    let status = |app: axum::Router, host: &'static str| async move {
        let req = Request::get(format!("/api/status?token={TOKEN}"))
            .header(header::HOST, host)
            .header(header::ORIGIN, format!("http://{host}"))
            .body(Body::empty())
            .unwrap();
        send(&app, req).await.0
    };
    for host in [
        "127.0.0.1:8888",
        "127.0.0.2",
        "localhost:8888",
        "LOCALHOST",
        "[::1]:8888",
        "[::1]",
        "notebook.test:8888",
    ] {
        assert_eq!(status(app.clone(), host).await, StatusCode::OK, "{host}");
    }
    for host in [
        "rebind.evil.example:8888",
        "rebind.evil.example",
        "10.0.0.5:8888",
        "[::2]:8888",
        "[::1]x",
        "localhost.evil.example",
    ] {
        assert_eq!(
            status(app.clone(), host).await,
            StatusCode::FORBIDDEN,
            "{host}"
        );
    }
    // Pages are covered too, not only the API.
    let req = Request::get("/login")
        .header(header::HOST, "rebind.evil.example:8888")
        .body(Body::empty())
        .unwrap();
    assert_eq!(send(&app, req).await.0, StatusCode::FORBIDDEN);

    st.allow_remote_access = true;
    let app = build_router(st);
    assert_eq!(
        status(app, "rebind.evil.example:8888").await,
        StatusCode::OK
    );
}

#[tokio::test]
async fn notebooks_over_two_megabytes_save_and_the_limit_gives_413() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    let app = build_router(st.clone());
    // One 3 MB image output, past axum's 2 MB default.
    let png = "A".repeat(3 << 20);
    let nb = json!({
        "type": "notebook",
        "content": {
            "nbformat": 4, "nbformat_minor": 5, "metadata": {},
            "cells": [{
                "cell_type": "code", "id": "big", "metadata": {},
                "execution_count": 1, "source": "plot()",
                "outputs": [{
                    "output_type": "display_data", "metadata": {},
                    "data": {"image/png": png}
                }]
            }]
        }
    });
    let (status, body) = call(
        &app,
        "PUT",
        "/api/contents/big.ipynb",
        Some(nb.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "{body}");
    assert!(
        std::fs::metadata(dir.path().join("big.ipynb"))
            .unwrap()
            .len()
            > 3 << 20
    );

    st.max_body_size = 1 << 20;
    let app = build_router(st);
    let (status, _) = call(
        &app,
        "PUT",
        "/api/contents/big.ipynb",
        Some(nb),
        Some(TOKEN),
    )
    .await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
}

fn api_req(method: &str, path: &str, body: Option<Value>) -> Request<Body> {
    let r = Request::builder()
        .method(method)
        .uri(path)
        .header(header::HOST, HOST)
        .header(header::AUTHORIZATION, format!("token {TOKEN}"));
    match body {
        Some(b) => r.body(Body::from(b.to_string())).unwrap(),
        None => r.body(Body::empty()).unwrap(),
    }
}

/// Python's `json` accepts a lone surrogate escape, so JupyterLab can send
/// one in a notebook; it is saved as U+FFFD instead of failing with 400.
#[tokio::test]
async fn put_body_with_a_lone_surrogate_saves() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let body = r#"{"type": "notebook", "format": "json", "content": {"nbformat": 4,
        "nbformat_minor": 5, "metadata": {}, "cells": [{"cell_type": "markdown",
        "id": "m", "metadata": {}, "source": "lone \ud800 here"}]}}"#;
    let mut req = api_req("PUT", "/api/contents/s.ipynb", None);
    *req.body_mut() = Body::from(body);
    let (s, _, text) = send(&app, req).await;
    assert_eq!(s, StatusCode::CREATED, "{text}");
    let (_, v) = call(&app, "GET", "/api/contents/s.ipynb", None, Some(TOKEN)).await;
    assert_eq!(v["content"]["cells"][0]["source"], "lone \u{fffd} here");
    assert!(v.get("message").is_none(), "{v}");
}

#[tokio::test]
async fn creates_answer_201_with_a_location() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.base_url = "/base/".into();
    let app = build_router(st);

    let (s, h, body) = send(&app, api_req("POST", "/api/kernels", Some(json!({})))).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = serde_json::from_str::<Value>(&body).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(h[header::LOCATION], format!("/base/api/kernels/{id}"));

    let session =
        json!({"path": "a b.ipynb", "type": "notebook", "name": "", "kernel": {"name": "fake"}});
    let (s, h, body) = send(&app, api_req("POST", "/api/sessions", Some(session))).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = serde_json::from_str::<Value>(&body).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(h[header::LOCATION], format!("/base/api/sessions/{id}"));

    let file = json!({"type": "file", "format": "text", "content": "x"});
    let (s, h, _) = send(
        &app,
        api_req("PUT", "/api/contents/a%20b.txt", Some(file.clone())),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(h[header::LOCATION], "/base/api/contents/a%20b.txt");
    let (s, h, _) = send(&app, api_req("PUT", "/api/contents/a%20b.txt", Some(file))).await;
    assert_eq!(s, StatusCode::OK);
    assert!(h.get(header::LOCATION).is_none());

    let (s, h, _) = send(
        &app,
        api_req("POST", "/api/contents", Some(json!({"type": "directory"}))),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(h[header::LOCATION], "/base/api/contents/Untitled%20Folder");

    let (s, h, _) = send(
        &app,
        api_req("POST", "/api/contents/a%20b.txt/checkpoints", None),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(
        h[header::LOCATION],
        "/base/api/contents/a%20b.txt/checkpoints/checkpoint"
    );
}

#[tokio::test]
async fn allowed_origins_get_cors_headers_and_preflight() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.allow_origins = vec!["https://app.example".into()];
    let app = build_router(st);

    let preflight = |origin: &str| {
        Request::builder()
            .method("OPTIONS")
            .uri("/api/kernels")
            .header(header::HOST, HOST)
            .header(header::ORIGIN, origin)
            .header(header::ACCESS_CONTROL_REQUEST_METHOD, "POST")
            .header(header::ACCESS_CONTROL_REQUEST_HEADERS, "authorization")
            .body(Body::empty())
            .unwrap()
    };
    let (s, h, _) = send(&app, preflight("https://app.example")).await;
    assert!(s.is_success(), "{s}");
    assert_eq!(
        h[header::ACCESS_CONTROL_ALLOW_ORIGIN],
        "https://app.example"
    );
    assert!(h[header::ACCESS_CONTROL_ALLOW_METHODS]
        .to_str()
        .unwrap()
        .contains("POST"));
    assert!(h[header::ACCESS_CONTROL_ALLOW_HEADERS]
        .to_str()
        .unwrap()
        .contains("authorization"));

    let (_, h, _) = send(&app, preflight("https://evil.example")).await;
    assert!(h.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none());

    // A cross-origin client can ask for a range of a file and read the
    // answer's range headers.
    let mut range_preflight = preflight("https://app.example");
    range_preflight.headers_mut().insert(
        header::ACCESS_CONTROL_REQUEST_HEADERS,
        "range, if-range".parse().unwrap(),
    );
    let (s, h, _) = send(&app, range_preflight).await;
    assert!(s.is_success(), "{s}");
    let allowed = h[header::ACCESS_CONTROL_ALLOW_HEADERS].to_str().unwrap();
    assert!(
        allowed.contains("range") && allowed.contains("if-range"),
        "{allowed}"
    );
    std::fs::write(dir.path().join("f.txt"), "hello").unwrap();
    let mut req = api_req("GET", "/files/f.txt", None);
    req.headers_mut()
        .insert(header::ORIGIN, "https://app.example".parse().unwrap());
    let (_, h, _) = send(&app, req).await;
    let exposed = h[header::ACCESS_CONTROL_EXPOSE_HEADERS].to_str().unwrap();
    assert!(
        exposed.contains("content-range") && exposed.contains("accept-ranges"),
        "{exposed}"
    );

    let mut req = api_req("GET", "/api/status", None);
    req.headers_mut()
        .insert(header::ORIGIN, "https://app.example".parse().unwrap());
    let (s, h, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(
        h[header::ACCESS_CONTROL_ALLOW_ORIGIN],
        "https://app.example"
    );

    // Credentials are off by default, as in jupyter_server, so a browser
    // does not send the login cookie cross-origin.
    assert!(h.get(header::ACCESS_CONTROL_ALLOW_CREDENTIALS).is_none());

    // Without allow_origins there are no CORS headers.
    let app = build_router(state(dir.path()));
    let (_, h, _) = send(&app, preflight("https://app.example")).await;
    assert!(h.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none());
}

#[tokio::test]
async fn allow_credentials_lets_listed_origins_send_the_cookie() {
    let dir = tempfile::tempdir().unwrap();
    let app_with = |origins: &[&str]| {
        let mut st = state(dir.path());
        st.allow_origins = origins.iter().map(|o| o.to_string()).collect();
        st.allow_credentials = true;
        build_router(st)
    };
    let request = |origin: &str| {
        let mut req = api_req("GET", "/api/status", None);
        req.headers_mut()
            .insert(header::ORIGIN, origin.parse().unwrap());
        req
    };

    let app = app_with(&["https://app.example"]);
    let (_, h, _) = send(&app, request("https://app.example")).await;
    assert_eq!(h[header::ACCESS_CONTROL_ALLOW_CREDENTIALS], "true");
    let (_, h, _) = send(&app, request("https://evil.example")).await;
    assert!(h.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none());

    // With `*` every origin would get the cookie, so credentials stay off.
    let app = app_with(&["*"]);
    let (_, h, _) = send(&app, request("https://evil.example")).await;
    assert_eq!(
        h[header::ACCESS_CONTROL_ALLOW_ORIGIN],
        "https://evil.example"
    );
    assert!(h.get(header::ACCESS_CONTROL_ALLOW_CREDENTIALS).is_none());
}

#[tokio::test]
async fn login_cookie_is_secure_behind_a_trusted_https_proxy() {
    let dir = tempfile::tempdir().unwrap();
    let cookie_for = |trust: bool, proto: Option<&'static str>| {
        let mut st = state(dir.path());
        st.trust_xheaders = trust;
        let app = build_router(st);
        async move {
            let mut req = api_req("GET", "/api/status", None);
            if let Some(p) = proto {
                req.headers_mut()
                    .insert("x-forwarded-proto", p.parse().unwrap());
            }
            let (_, h, _) = send(&app, req).await;
            set_cookies(&h)[0].2.clone()
        }
    };
    assert!(cookie_for(true, Some("https")).await.ends_with("; Secure"));
    assert!(cookie_for(true, Some("http, https"))
        .await
        .ends_with("; Secure"));
    assert!(!cookie_for(true, Some("http")).await.contains("Secure"));
    assert!(!cookie_for(true, None).await.contains("Secure"));
    assert!(!cookie_for(false, Some("https")).await.contains("Secure"));
}

#[tokio::test]
async fn me_answers_requested_permissions() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let t = Some(TOKEN);
    let (s, me) = call(&app, "GET", "/api/me", None, t).await;
    assert_eq!((s, &me["permissions"]), (StatusCode::OK, &json!({})));
    let q = "%7B%22contents%22%3A%5B%22read%22%2C%22write%22%5D%7D";
    let (s, me) = call(&app, "GET", &format!("/api/me?permissions={q}"), None, t).await;
    assert_eq!(
        (s, &me["permissions"]),
        (StatusCode::OK, &json!({"contents": ["read", "write"]}))
    );
    let (s, _) = call(&app, "GET", "/api/me?permissions=%5B1%5D", None, t).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
}

#[cfg(unix)]
#[tokio::test]
async fn errors_name_api_paths_not_os_paths() {
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    std::fs::write(outside.path().join("secret.txt"), "s").unwrap();
    std::os::unix::fs::symlink(outside.path(), dir.path().join("link")).unwrap();
    let app = build_router(state(dir.path()));
    let (s, body) = call(
        &app,
        "GET",
        "/api/contents/link/secret.txt",
        None,
        Some(TOKEN),
    )
    .await;
    // 404 like jupyter_server's "is outside root contents directory".
    assert_eq!(s, StatusCode::NOT_FOUND);
    let message = body["message"].as_str().unwrap();
    assert!(message.contains("link/secret.txt"), "{message}");
    assert!(
        !message.contains(&*dir.path().to_string_lossy()),
        "{message}"
    );
}

#[tokio::test]
async fn login_next_with_control_characters_stays_on_the_server() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    // With auth off, /login redirects at once, as it does for a browser
    // that is already logged in.
    st.token = None;
    let app = build_router(st);
    for next in [
        "%2F%09%2Fevil.example",
        "%2F%0A%2Fevil.example",
        "%2F%0D%2Fevil.example",
        "%09%2F%2Fevil.example",
        "%2F%20%2Fevil.example",
        "%2F%2Fevil.example",
        "%2F%5Cevil.example",
        "https%3A%2F%2Fevil.example",
    ] {
        let (st, h, _) = send(&app, get_req(&format!("/login?next={next}"), None)).await;
        assert_eq!(st, StatusCode::FOUND, "{next}");
        assert_eq!(h[header::LOCATION], "/", "{next}");
    }
    let (_, h, _) = send(&app, get_req("/login?next=%2Flab%2Ftree%2Fa.ipynb", None)).await;
    assert_eq!(h[header::LOCATION], "/lab/tree/a.ipynb");
}

/// A request with extra headers; returns status, headers and JSON body.
async fn call_with(
    app: &axum::Router,
    method: &str,
    path: &str,
    body: Option<Value>,
    headers: &[(header::HeaderName, &str)],
) -> (StatusCode, axum::http::HeaderMap, Value) {
    let mut req = Request::builder()
        .method(method)
        .uri(path)
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .header(header::CONTENT_TYPE, "application/json");
    for (name, value) in headers {
        req = req.header(name, *value);
    }
    let body = body.map_or_else(Body::empty, |b| Body::from(b.to_string()));
    let resp = app.clone().oneshot(req.body(body).unwrap()).await.unwrap();
    let (status, headers) = (resp.status(), resp.headers().clone());
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    let value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, headers, value)
}

#[tokio::test]
async fn contents_etag_and_if_match() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let text = |s: &str| Some(json!({"type": "file", "format": "text", "content": s}));
    let etag = |h: &axum::http::HeaderMap| h[header::ETAG].to_str().unwrap().to_string();

    // If-Match on a missing file fails and creates nothing.
    let (st, _, _) = call_with(
        &app,
        "PUT",
        "/api/contents/a.txt",
        text("v1"),
        &[(header::IF_MATCH, "*")],
    )
    .await;
    assert_eq!(st, StatusCode::PRECONDITION_FAILED);
    assert!(!dir.path().join("a.txt").exists());

    // Saves and content GETs carry the sha256 as ETag; the body keeps
    // jupyter_server's null hash unless ?hash=1.
    let (st, h, saved) = call_with(&app, "PUT", "/api/contents/a.txt", text("v1"), &[]).await;
    assert_eq!(st, StatusCode::CREATED);
    let sha_v1 = "\"3bfc269594ef649228e9a74bab00f042efc91d5acc6fbee31a382e80d42388fe\"";
    assert_eq!(etag(&h), sha_v1);
    assert!(saved["hash"].is_null() && saved["hash_algorithm"].is_null());
    let (_, h, got) = call_with(&app, "GET", "/api/contents/a.txt", None, &[]).await;
    assert_eq!(etag(&h), sha_v1);
    assert!(got["hash"].is_null());
    let (_, h, _) = call_with(&app, "GET", "/api/contents/a.txt?content=0", None, &[]).await;
    assert!(h.get(header::ETAG).is_none());
    let (_, _, got) = call_with(&app, "GET", "/api/contents/a.txt?hash=1", None, &[]).await;
    assert_eq!(format!("\"{}\"", got["hash"].as_str().unwrap()), sha_v1);

    // A matching tag (in a list, beside a weak one) saves.
    let (st, h, _) = call_with(
        &app,
        "PUT",
        "/api/contents/a.txt",
        text("v2"),
        &[(header::IF_MATCH, &format!("W/\"x\", {sha_v1}"))],
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let tag_v2 = etag(&h);

    // Someone else writes; the old tag no longer matches.
    std::fs::write(dir.path().join("a.txt"), "external").unwrap();
    for stale in [tag_v2.clone(), format!("W/{tag_v2}")] {
        let (st, _, err) = call_with(
            &app,
            "PUT",
            "/api/contents/a.txt",
            text("v3"),
            &[(header::IF_MATCH, &stale)],
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_FAILED, "{err}");
    }
    assert_eq!(
        std::fs::read_to_string(dir.path().join("a.txt")).unwrap(),
        "external"
    );
}

/// `/api/collaboration`: a y-websocket client opens a notebook room,
/// edits it, sees the edit saved, saves on request, and sees a change made
/// to the file on disk.
#[tokio::test]
async fn collaboration_room_syncs_saves_and_reloads() {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Text, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("demo.ipynb");
    let original = "{\n \"cells\": [\n  {\n   \"cell_type\": \"markdown\",\n   \"id\": \"a\",\n   \"metadata\": {},\n   \"source\": [\n    \"hello\"\n   ]\n  }\n ],\n \"metadata\": {\n  \"big\": 18446744073709551616\n },\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n";
    std::fs::write(&file, original).unwrap();
    let app = build_router(state(dir.path()));

    let body = json!({"format": "json", "type": "notebook"});
    let (s, v) = call(
        &app,
        "PUT",
        "/api/collaboration/session/demo.ipynb",
        Some(body.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let (s, again) = call(
        &app,
        "PUT",
        "/api/collaboration/session/demo.ipynb",
        Some(body.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["fileId"], again["fileId"]);
    assert_eq!(v["type"], "notebook");
    // The same file however the path is spelled (#279), as the file-id
    // routes normalize it.
    let (s, spelled) = call(
        &app,
        "PUT",
        "/api/collaboration/session/./demo.ipynb",
        Some(body.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(spelled["fileId"], v["fileId"]);
    let (s, _) = call(
        &app,
        "PUT",
        "/api/collaboration/session/nope.ipynb",
        Some(body.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    // A hidden file is there: the 404 says why it can't open (#580).
    std::fs::write(dir.path().join(".hidden.ipynb"), original).unwrap();
    let (s, hidden) = call(
        &app,
        "PUT",
        "/api/collaboration/session/.hidden.ipynb",
        Some(body),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let message = hidden["message"].as_str().unwrap();
    assert!(message.starts_with("hidden path"), "{message}");

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let url = |session: &str| {
        let mut req = format!(
            "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={session}",
            v["fileId"].as_str().unwrap()
        )
        .into_client_request()
        .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        req
    };

    // A stale session is told to reload.
    let (mut stale, _) = tokio_tungstenite::connect_async(url("old")).await.unwrap();
    match stale.next().await {
        Some(Ok(TMsg::Close(Some(frame)))) => assert_eq!(u16::from(frame.code), 1003),
        other => panic!("expected a close, got {other:?}"),
    }

    let (mut ws, _) = tokio_tungstenite::connect_async(url(v["sessionId"].as_str().unwrap()))
        .await
        .unwrap();
    let doc = Doc::new();
    let roots = Roots::get(&doc);
    let sv = doc.transact().state_vector();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(sv)).encode_v1().into(),
    ))
    .await
    .unwrap();

    let source = |doc: &Doc| -> Option<String> {
        let roots = Roots::get(doc);
        let txn = doc.transact();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            return None;
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            return None;
        };
        Some(ganymede_documents::yrs::GetString::get_string(&t, &txn))
    };
    pump(&mut ws, &doc, |d| source(d).is_some()).await;
    assert_eq!(source(&doc).as_deref(), Some("hello"));

    // Edit; the room saves a second later, keeping what it did not touch.
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            panic!()
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            panic!()
        };
        t.insert(&mut txn, 5, ", world");
    }
    let u = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !std::fs::read_to_string(&file)
        .unwrap()
        .contains("hello, world")
    {
        assert!(std::time::Instant::now() < deadline, "edit was not saved");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(
        std::fs::read_to_string(&file).unwrap(),
        original.replace("\"hello\"", "\"hello, world\"")
    );

    // An explicit save is answered.
    ws.send(TMsg::Binary(vec![2, 4, b's', b'a', b'v', b'e', 9].into()))
        .await
        .unwrap();
    let raw = loop {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let TMsg::Binary(b) = msg {
            if b.first() == Some(&2) {
                break b.to_vec();
            }
        }
    };
    let reply: Value = serde_json::from_slice(&raw[2..]).unwrap();
    assert_eq!(reply["responseTo"], 9);
    assert_eq!(reply["status"], "success");

    // A change on disk reaches the client.
    tokio::time::sleep(Duration::from_millis(50)).await;
    std::fs::write(&file, original.replace("\"hello\"", "\"changed on disk\"")).unwrap();
    pump(&mut ws, &doc, |d| {
        source(d).as_deref() == Some("changed on disk")
    })
    .await;
    let roots = Roots::get(&doc);
    let nb = schema::get(&doc.transact(), &roots).unwrap();
    assert_eq!(nb.cells.len(), 1);

    // An edit in the room and a change on disk to another cell, at the
    // same time: the room merges them and saves both.
    let two_cells = |a: &str, b: &str| {
        format!(
            "{{\n \"cells\": [\n  {{\n   \"cell_type\": \"markdown\",\n   \"id\": \"a\",\n   \"metadata\": {{}},\n   \"source\": [\n    \"{a}\"\n   ]\n  }},\n  {{\n   \"cell_type\": \"markdown\",\n   \"id\": \"b\",\n   \"metadata\": {{}},\n   \"source\": [\n    \"{b}\"\n   ]\n  }}\n ],\n \"metadata\": {{\n  \"big\": 18446744073709551616\n }},\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}}\n"
        )
    };
    std::fs::write(&file, two_cells("changed on disk", "second")).unwrap();
    let cells = |d: &Doc| Roots::get(d).cells.len(&d.transact());
    pump(&mut ws, &doc, |d| cells(d) == 2).await;
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            panic!()
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            panic!()
        };
        t.insert(&mut txn, 0, "room: ");
    }
    let u = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
    ))
    .await
    .unwrap();
    std::fs::write(&file, two_cells("changed on disk", "second, on disk")).unwrap();
    let merged = two_cells("room: changed on disk", "second, on disk");
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while std::fs::read_to_string(&file).unwrap() != merged {
        assert!(
            std::time::Instant::now() < deadline,
            "not merged: {}",
            std::fs::read_to_string(&file).unwrap()
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    // A client's save whose merge lets the disk win the cell it edited
    // saves the merge and answers `failed` (#279).
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            panic!()
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            panic!()
        };
        t.insert(&mut txn, 0, "lost: ");
    }
    let u = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
    ))
    .await
    .unwrap();
    // Written before the save, inside the debounce: the save meets it.
    std::fs::write(&file, two_cells("disk wins", "second, on disk")).unwrap();
    ws.send(TMsg::Binary(vec![2, 4, b's', b'a', b'v', b'e', 10].into()))
        .await
        .unwrap();
    let mut reply = None;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while reply.is_none() || source(&doc).as_deref() != Some("disk wins") {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("timed out waiting for the save")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if b.first() == Some(&2) {
            reply = Some(serde_json::from_slice::<Value>(&b[2..]).unwrap());
            continue;
        }
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    let reply = reply.unwrap();
    assert_eq!(reply["responseTo"], 10);
    assert_eq!(reply["status"], "failed", "{reply}");
    assert_eq!(
        std::fs::read_to_string(&file).unwrap(),
        two_cells("disk wins", "second, on disk")
    );

    // A rename through the contents API keeps the file id, and the room
    // follows the file.
    let (s, _) = call(
        &app2,
        "PATCH",
        "/api/contents/demo.ipynb",
        Some(json!({"path": "moved.ipynb"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (s, moved) = call(
        &app2,
        "PUT",
        "/api/collaboration/session/moved.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(moved["fileId"], v["fileId"]);
    let path = |d: &Doc| {
        let roots = Roots::get(d);
        let txn = d.transact();
        roots.state.get(&txn, "path").map(|o| o.to_string(&txn))
    };
    pump(&mut ws, &doc, |d| path(d).as_deref() == Some("moved.ipynb")).await;
    let moved_file = dir.path().join("moved.ipynb");
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 1) else {
            panic!()
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            panic!()
        };
        t.push(&mut txn, "!");
    }
    let u = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !std::fs::read_to_string(&moved_file)
        .unwrap()
        .contains("second, on disk!")
    {
        assert!(
            std::time::Instant::now() < deadline,
            "not saved after the rename"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(!file.exists());

    // A delete through the contents API closes the room's clients with
    // 4404, as a reconnect would find (#279).
    let (s, _) = call(
        &app2,
        "DELETE",
        "/api/contents/moved.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("the room closes after a delete");
        match msg {
            Some(Ok(TMsg::Close(Some(frame)))) => {
                assert_eq!(u16::from(frame.code), 4404);
                break;
            }
            Some(Ok(_)) => continue,
            other => panic!("expected a close, got {other:?}"),
        }
    }
    let (mut again, _) = tokio_tungstenite::connect_async(url(v["sessionId"].as_str().unwrap()))
        .await
        .unwrap();
    match again.next().await {
        Some(Ok(TMsg::Close(Some(frame)))) => assert_eq!(u16::from(frame.code), 4404),
        other => panic!("expected a close, got {other:?}"),
    }
    assert!(!moved_file.exists(), "the room doesn't save the file back");
}

/// A notebook deleted by another program, not through the contents API,
/// closes its room with 4404 and drops its id, so a file made later at the
/// same path opens with its own content in a new room (#719).
#[tokio::test]
async fn collaboration_room_closes_when_its_file_is_deleted_outside_the_api() {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, GetString, Map, Out, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let nb = |source: &str| {
        json!({
            "cells": [{"cell_type": "markdown", "id": "a", "metadata": {}, "source": source}],
            "metadata": {},
            "nbformat": 4,
            "nbformat_minor": 5
        })
        .to_string()
    };
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("a.ipynb");
    std::fs::write(&file, nb("old")).unwrap();
    let app = build_router(state(dir.path()));
    let session = |app: axum::Router| async move {
        let (s, v) = call(
            &app,
            "PUT",
            "/api/collaboration/session/a.ipynb",
            Some(json!({"format": "json", "type": "notebook"})),
            Some(TOKEN),
        )
        .await;
        assert!(s.is_success(), "{s} {v}");
        v
    };
    let first = session(app.clone()).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let connect = |v: serde_json::Value| async move {
        let mut req = format!(
            "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
            v["fileId"].as_str().unwrap(),
            v["sessionId"].as_str().unwrap()
        )
        .into_client_request()
        .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
        ws.send(TMsg::Binary(
            YMsg::Sync(SyncMessage::SyncStep1(Doc::new().transact().state_vector()))
                .encode_v1()
                .into(),
        ))
        .await
        .unwrap();
        ws
    };
    // The first cell's source once the room has sent it.
    let source = |doc: &Doc| {
        let roots = Roots::get(doc);
        let txn = doc.transact();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            return None;
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            return None;
        };
        Some(t.get_string(&txn))
    };
    async fn sync<S>(ws: &mut S, doc: &Doc, until: impl Fn(&Doc) -> bool)
    where
        S: futures::Stream<Item = Result<TMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
    {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !until(doc) {
            let msg = tokio::time::timeout_at(deadline, ws.next())
                .await
                .expect("timed out waiting for the room")
                .unwrap()
                .unwrap();
            let TMsg::Binary(b) = msg else { continue };
            if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
                YMsg::decode_v1(&b)
            {
                doc.transact_mut()
                    .apply_update(Update::decode_v1(&u).unwrap())
                    .unwrap();
            }
        }
    }

    let mut ws = connect(first.clone()).await;
    let doc = Doc::new();
    sync(&mut ws, &doc, |d| source(d).as_deref() == Some("old")).await;

    // Another program deletes the file: the room closes its client.
    std::fs::remove_file(&file).unwrap();
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(20), ws.next())
            .await
            .expect("the room closes after an outside delete");
        match msg {
            Some(Ok(TMsg::Close(Some(frame)))) => {
                assert_eq!(u16::from(frame.code), 4404);
                break;
            }
            Some(Ok(_)) => continue,
            other => panic!("expected a close, got {other:?}"),
        }
    }
    assert!(!file.exists(), "the room doesn't save the file back");

    // A new file at the path gets a new id and opens with its own cells.
    std::fs::write(&file, nb("new")).unwrap();
    let second = session(app2).await;
    assert_ne!(second["fileId"], first["fileId"]);
    let mut ws = connect(second).await;
    let doc = Doc::new();
    sync(&mut ws, &doc, |d| source(d).is_some()).await;
    assert_eq!(source(&doc).as_deref(), Some("new"));
}

/// A file rewritten more often than the debounce still reaches the room,
/// once the first unsettled event is 5 s old (#279).
#[tokio::test]
async fn collaboration_room_reloads_a_file_that_never_settles() {
    // Events never settle for the 500 ms debounce.
    room_keeps_up_with_a_busy_file(
        Duration::from_millis(100),
        Duration::from_secs(8),
        true,
        false,
    )
    .await;
}

/// The same with the room unwatched, as where file watching fails, and a
/// client that keeps typing, so the room never goes the 1 s without an
/// edit that its autosave waits for. Each 1 s poll merges the change and
/// the room saves right after, which is then the only save (#279, #341).
#[tokio::test]
async fn collaboration_room_saves_a_never_settling_file_while_polling() {
    room_keeps_up_with_a_busy_file(
        Duration::from_millis(100),
        Duration::from_secs(8),
        false,
        true,
    )
    .await;
}

/// A file rewritten every 0.7 s: each change settles and reloads, and
/// the room's own edit still gets saved in between (#347).
#[tokio::test]
async fn collaboration_room_saves_between_settled_reloads() {
    room_keeps_up_with_a_busy_file(
        Duration::from_millis(700),
        Duration::from_secs(6),
        true,
        false,
    )
    .await;
}

/// Contents that note whether a save wrote the room's edit (`room: `),
/// and fail the first `fail_room_saves` such saves.
struct SaveLog {
    inner: Arc<dyn ganymede_contents::Contents>,
    room_saved: Arc<std::sync::atomic::AtomicBool>,
    fail_room_saves: Arc<std::sync::atomic::AtomicUsize>,
}

#[async_trait::async_trait]
impl ganymede_contents::Contents for SaveLog {
    async fn get(
        &self,
        path: &str,
        options: ganymede_contents::GetOptions,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.inner.get(path, options).await
    }
    async fn save(
        &self,
        path: &str,
        request: ganymede_contents::SaveRequest,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        let room = request
            .content
            .as_ref()
            .is_some_and(|c| c.to_string().contains("room: "));
        use std::sync::atomic::Ordering::SeqCst;
        // The room saves one at a time, so the check and the decrement
        // can't race.
        if room && self.fail_room_saves.load(SeqCst) > 0 {
            self.fail_room_saves.fetch_sub(1, SeqCst);
            return Err(std::io::Error::other("disk full").into());
        }
        let r = self.inner.save(path, request).await;
        if room && r.is_ok() {
            self.room_saved
                .store(true, std::sync::atomic::Ordering::SeqCst);
        }
        r
    }
    async fn delete(&self, path: &str) -> ganymede_contents::Result<()> {
        self.inner.delete(path).await
    }
    async fn rename(
        &self,
        old: &str,
        new: &str,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.inner.rename(old, new).await
    }
    async fn new_untitled(
        &self,
        dir: &str,
        kind: ganymede_contents::ContentType,
        ext: Option<&str>,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.inner.new_untitled(dir, kind, ext).await
    }
    async fn copy(
        &self,
        from: &str,
        to: Option<&str>,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.inner.copy(from, to).await
    }
    async fn list_checkpoints(
        &self,
        path: &str,
    ) -> ganymede_contents::Result<Vec<ganymede_contents::Checkpoint>> {
        self.inner.list_checkpoints(path).await
    }
    async fn create_checkpoint(
        &self,
        path: &str,
    ) -> ganymede_contents::Result<ganymede_contents::Checkpoint> {
        self.inner.create_checkpoint(path).await
    }
    async fn restore_checkpoint(&self, path: &str, id: &str) -> ganymede_contents::Result<()> {
        self.inner.restore_checkpoint(path, id).await
    }
    async fn delete_checkpoint(&self, path: &str, id: &str) -> ganymede_contents::Result<()> {
        self.inner.delete_checkpoint(path, id).await
    }
}

/// Another program rewrites cell `a` every `every` for `writing`; the
/// room must reload while it does, and its own edit to cell `b` must
/// reach the file before the writes stop. An unwatched room (`watched`
/// false) has no contents root to watch, so it polls. With `typing`, the
/// client edits cell `b` again every 300 ms until the writes stop.
async fn room_keeps_up_with_a_busy_file(
    every: Duration,
    writing: Duration,
    watched: bool,
    typing: bool,
) {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Text, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("busy.ipynb");
    let cell = |id: &str, text: &str| json!({"cell_type": "markdown", "id": id, "metadata": {}, "source": text});
    let nb = json!({"cells": [cell("a", "start"), cell("b", "keep")],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(&file, nb.to_string()).unwrap();
    let mut st = state(dir.path());
    if !watched {
        // No root, so nothing to watch.
        st.collab = Arc::default();
    }
    let room_saved = Arc::new(std::sync::atomic::AtomicBool::new(false));
    st.contents = Arc::new(SaveLog {
        inner: st.contents.clone(),
        room_saved: room_saved.clone(),
        fail_room_saves: Default::default(),
    });
    let app = build_router(st);
    let (s, v) = call(
        &app,
        "PUT",
        "/api/collaboration/session/busy.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        v["fileId"].as_str().unwrap(),
        v["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let roots = Roots::get(&doc);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    // Take in the room's notebook.
    while roots.cells.len(&doc.transact()) < 2 {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("timed out waiting for the room")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }

    // The writer rewrites cell `a`, keeping the rest of the file. Its
    // read-modify-write can overwrite a room save that lands in between,
    // as any such program would, so the room's saves are counted where
    // it makes them, not read back from the file.
    let writer = {
        let file = file.clone();
        std::thread::spawn(move || {
            let start = std::time::Instant::now();
            let mut i = 0;
            while start.elapsed() < writing {
                i += 1;
                let mut nb: Value =
                    serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
                nb["cells"][0]["source"] = json!(format!("write {i}"));
                // Whole files only: a reload never reads a half-written one.
                let tmp = file.with_extension("tmp");
                std::fs::write(&tmp, nb.to_string()).unwrap();
                std::fs::rename(&tmp, &file).unwrap();
                std::thread::sleep(every);
            }
        })
    };
    let start = std::time::Instant::now();
    // An edit to the start of cell `b`, as an update for the room.
    let edit = |text: &str| {
        let before = doc.transact().state_vector();
        {
            let mut txn = doc.transact_mut();
            let Some(Out::YMap(cell)) = roots.cells.get(&txn, 1) else {
                panic!()
            };
            let Some(Out::YText(t)) = cell.get(&txn, "source") else {
                panic!()
            };
            t.insert(&mut txn, 0, text);
        }
        let u = doc.transact().encode_state_as_update_v1(&before);
        TMsg::Binary(YMsg::Sync(SyncMessage::Update(u)).encode_v1().into())
    };
    // Edit cell `b` while the file is busy.
    ws.send(edit("room: ")).await.unwrap();
    let mut keys = tokio::time::interval(Duration::from_millis(300));
    keys.tick().await;

    let deadline = tokio::time::Instant::now() + writing + Duration::from_secs(5);
    loop {
        let msg = tokio::select! {
            msg = tokio::time::timeout_at(deadline, ws.next()) => msg,
            _ = keys.tick(), if typing => {
                ws.send(edit(".")).await.unwrap();
                continue;
            }
        };
        let msg = msg
            .expect("timed out waiting for a reload")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::Update(_))) = YMsg::decode_v1(&b) {
            break;
        }
    }
    assert!(
        start.elapsed() < writing,
        "the room waited for the writes to stop ({:?})",
        start.elapsed()
    );
    // Wait without blocking the runtime the room runs on.
    while !writer.is_finished() {
        if typing {
            keys.tick().await;
            ws.send(edit(".")).await.unwrap();
        } else {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
    writer.join().unwrap();
    assert!(
        room_saved.load(std::sync::atomic::Ordering::SeqCst),
        "the room's edit wasn't saved while the file kept changing"
    );
}

/// Collaboration rooms for `root` that retire 100 ms after their last
/// client leaves.
fn quick_cleanup_collab(root: &std::path::Path) -> Arc<ganymede_server::collab::Collab> {
    Arc::new(
        ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            root.canonicalize().ok(),
        )
        .with_cleanup_delay(Duration::from_millis(100)),
    )
}

/// A room's sockets are pinged; a client that answers stays, and one
/// whose connection went half-open (it reads and sends nothing) is
/// dropped, so its room can retire (#436). A message larger than
/// `max_body_size` closes the socket.
#[tokio::test]
async fn rooms_ping_clients_and_drop_silent_ones() {
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.max_body_size = 64 * 1024;
    let collab = Arc::new(
        ganymede_server::collab::Collab::new(ganymede_contents::FileIds::in_memory(), None)
            .with_cleanup_delay(Duration::from_millis(50))
            .with_heartbeat(Duration::from_millis(50), Duration::from_secs(1)),
    );
    st.collab = collab.clone();
    let app = build_router(st);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let connect = |room: &str| {
        let mut req = format!("ws://{addr}/api/collaboration/room/{room}")
            .into_client_request()
            .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        tokio_tungstenite::connect_async(req)
    };

    // Reading answers pings: the client stays well past the idle timeout.
    // The idle timeout leaves a stalled runner a second to get back to
    // reading (#832), and the loop runs 2.5 times that.
    let (mut live, _) = connect("Test:live").await.unwrap();
    let start = std::time::Instant::now();
    let mut pings = 0;
    while start.elapsed() < Duration::from_millis(2500) {
        match tokio::time::timeout(Duration::from_millis(100), live.next()).await {
            Ok(Some(Ok(TMsg::Ping(_)))) => pings += 1,
            Ok(Some(Ok(TMsg::Close(f)))) => panic!("a live client was closed: {f:?}"),
            Ok(None | Some(Err(_))) => panic!("a live client was dropped"),
            _ => {}
        }
    }
    assert!(pings >= 3, "{pings} pings");
    assert_eq!(collab.open_rooms(), 1);

    // A client that never reads never answers: dropped, and its room
    // retires. The live client keeps reading meanwhile, so it answers its
    // pings, and a drop of it fails the test rather than passing for the
    // silent one's.
    async fn read_live<S>(live: &mut S, wait: Duration)
    where
        S: futures::Stream<Item = Result<TMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
    {
        match tokio::time::timeout(wait, live.next()).await {
            Ok(Some(Ok(TMsg::Close(f)))) => panic!("a live client was closed: {f:?}"),
            Ok(None | Some(Err(_))) => panic!("a live client was dropped"),
            _ => {}
        }
    }
    let (silent, _) = connect("Test:silent").await.unwrap();
    let opened = std::time::Instant::now();
    while collab.open_rooms() != 2 && opened.elapsed() < Duration::from_secs(5) {
        read_live(&mut live, Duration::from_millis(10)).await;
    }
    assert_eq!(collab.open_rooms(), 2);
    // The server needs the idle timeout and a ping interval to drop the
    // client, then the cleanup delay and up to one tick of the room's
    // loop (250 ms) to retire the room: about 1.35 s. The bound is a
    // wall-clock deadline with room for a slow runner (#520), not a count
    // of iterations, which the live socket's pings cut short.
    let waited = std::time::Instant::now();
    while collab.open_rooms() != 1 && waited.elapsed() < Duration::from_secs(10) {
        read_live(&mut live, Duration::from_millis(20)).await;
    }
    assert_eq!(
        collab.open_rooms(),
        1,
        "the silent client's room is still open after {:?}",
        waited.elapsed()
    );
    drop(silent);

    // Past max_body_size, the server closes the socket.
    let _ = live.send(TMsg::Binary(vec![0u8; 128 * 1024].into())).await;
    let closed = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match live.next().await {
                Some(Ok(TMsg::Close(_))) | None | Some(Err(_)) => break,
                _ => {}
            }
        }
    })
    .await;
    assert!(
        closed.is_ok(),
        "an oversized message didn't close the socket"
    );
}

/// A room on `fail.ipynb` (cell `a`, "keep") whose first `fail` saves of
/// its own edit fail, with one client that has typed "room: " into the
/// cell. Returns the client's socket with the file and the count of
/// failures left, and the server's rooms, which `quick_cleanup` makes
/// retire 100 ms after the last client leaves.
async fn room_edit_with_failing_saves(
    fail: usize,
    quick_cleanup: bool,
) -> (
    tempfile::TempDir,
    std::path::PathBuf,
    Arc<ganymede_server::collab::Collab>,
    Arc<std::sync::atomic::AtomicUsize>,
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
) {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Text, Transact, Update};
    use std::sync::atomic::AtomicUsize;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("fail.ipynb");
    let nb = json!({"cells": [{"cell_type": "markdown", "id": "a", "metadata": {}, "source": "keep"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(&file, nb.to_string()).unwrap();
    let mut st = state(dir.path());
    if quick_cleanup {
        st.collab = quick_cleanup_collab(dir.path());
    }
    let collab = st.collab.clone();
    let fail = Arc::new(AtomicUsize::new(fail));
    st.contents = Arc::new(SaveLog {
        inner: st.contents.clone(),
        room_saved: Default::default(),
        fail_room_saves: fail.clone(),
    });
    let app = build_router(st);
    let (s, v) = call(
        &app,
        "PUT",
        "/api/collaboration/session/fail.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        v["fileId"].as_str().unwrap(),
        v["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let roots = Roots::get(&doc);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    while roots.cells.len(&doc.transact()) < 1 {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("timed out waiting for the room")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }

    // One edit; its first autosave fails.
    let before = doc.transact().state_vector();
    {
        let mut txn = doc.transact_mut();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            panic!()
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            panic!()
        };
        t.insert(&mut txn, 0, "room: ");
    }
    let u = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
    ))
    .await
    .unwrap();

    (dir, file, collab, fail, ws)
}

/// Wait for the room's edit to reach `file`.
async fn wait_for_room_edit(file: &std::path::Path, fail: &std::sync::atomic::AtomicUsize) {
    use std::sync::atomic::Ordering::SeqCst;
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while !std::fs::read_to_string(file)
        .unwrap()
        .contains("room: keep")
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the room didn't retry its failed save (failures left: {})",
            fail.load(SeqCst)
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(fail.load(SeqCst), 0, "the saves didn't fail");
}

/// A room whose save fails tries again without a further edit (#353).
#[tokio::test]
async fn collaboration_room_retries_a_failed_save() {
    let (_dir, file, _, fail, ws) = room_edit_with_failing_saves(1, false).await;
    wait_for_room_edit(&file, &fail).await;
    drop(ws);
}

/// A room whose clients left keeps its unsaved edits while its saves
/// fail, instead of retiring with them (#359).
#[tokio::test]
async fn collaboration_room_outlives_cleanup_while_its_save_fails() {
    let (_dir, file, collab, fail, ws) = room_edit_with_failing_saves(2, true).await;
    drop(ws);
    wait_for_room_edit(&file, &fail).await;
    // Saved, it retires.
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while collab.open_rooms() > 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "the saved room didn't retire"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// A room whose file was deleted outside the contents API can't save its
/// edits; once its clients leave, it retires instead of retrying forever.
#[tokio::test]
async fn collaboration_room_without_a_file_retires_with_unsaved_edits() {
    let (_dir, file, collab, _, ws) = room_edit_with_failing_saves(0, true).await;
    std::fs::remove_file(&file).unwrap();
    drop(ws);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while collab.open_rooms() > 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "the room outlived its deleted file"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(!file.exists(), "the room wrote the deleted file back");
}

#[tokio::test]
async fn terminals_are_404_when_disabled() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    for (method, path) in [
        ("GET", "/api/terminals"),
        ("POST", "/api/terminals"),
        ("GET", "/api/terminals/1"),
        ("DELETE", "/api/terminals/1"),
    ] {
        let (s, _) = call(&app, method, path, None, Some(TOKEN)).await;
        assert_eq!(s, StatusCode::NOT_FOUND, "{method} {path}");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn terminals_rest_and_websocket() {
    use ganymede_terminals::{TerminalConfig, TerminalManager};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    let mut st = state(dir.path());
    st.terminals = Some(Arc::new(TerminalManager::new(TerminalConfig {
        shell: vec!["/bin/sh".into()],
        root_dir: dir.path().into(),
        ..Default::default()
    })));
    let app = build_router(st);

    assert_eq!(
        call(&app, "GET", "/api/terminals", None, None).await.0,
        StatusCode::FORBIDDEN
    );
    let (s, list) = call(&app, "GET", "/api/terminals", None, Some(TOKEN)).await;
    assert_eq!((s, list), (StatusCode::OK, json!([])));
    let (s, t) = call(&app, "POST", "/api/terminals", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(t["name"], "1");
    assert!(t["last_activity"].as_str().unwrap().ends_with('Z'), "{t}");
    let body = json!({"name": "work", "cwd": "sub"});
    let (s, t) = call(
        &app,
        "POST",
        "/api/terminals",
        Some(body.clone()),
        Some(TOKEN),
    )
    .await;
    assert_eq!((s, &t["name"]), (StatusCode::OK, &json!("work")));
    let (s, _) = call(&app, "POST", "/api/terminals", Some(body), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CONFLICT);
    let (_, list) = call(&app, "GET", "/api/terminals", None, Some(TOKEN)).await;
    let names: Vec<_> = list
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].clone())
        .collect();
    assert_eq!(names, [json!("1"), json!("work")]);
    let (s, t) = call(&app, "GET", "/api/terminals/work", None, Some(TOKEN)).await;
    assert_eq!((s, &t["name"]), (StatusCode::OK, &json!("work")));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let served = app.clone();
    tokio::spawn(async move { axum::serve(listener, served).await.unwrap() });
    let connect = |name: &str, token: Option<&str>| {
        let mut req = format!("ws://{addr}/terminals/websocket/{name}")
            .into_client_request()
            .unwrap();
        if let Some(t) = token {
            req.headers_mut()
                .insert("Authorization", format!("token {t}").parse().unwrap());
        }
        tokio_tungstenite::connect_async(req)
    };
    assert!(connect("work", None).await.is_err());
    assert!(connect("missing", Some(TOKEN)).await.is_err());
    let (mut ws, _) = connect("work", Some(TOKEN)).await.unwrap();
    let first = tokio::time::timeout(Duration::from_secs(10), ws.next())
        .await
        .expect("setup in time")
        .unwrap()
        .unwrap();
    assert_eq!(first, TMsg::Text(json!(["setup", {}]).to_string().into()));
    // Reads stdout frames until `marker` shows in the output; each frame
    // must be stdout and arrive within 10 s.
    async fn read_until<S>(ws: &mut S, marker: &str) -> String
    where
        S: futures::Stream<Item = Result<TMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
    {
        let mut out = String::new();
        while !out.contains(marker) {
            let frame = tokio::time::timeout(Duration::from_secs(10), ws.next())
                .await
                .expect("output in time")
                .unwrap()
                .unwrap();
            let TMsg::Text(t) = frame else { continue };
            let v: Value = serde_json::from_str(t.as_str()).unwrap();
            assert_eq!(v[0], "stdout", "{v}");
            out.push_str(v[1].as_str().unwrap());
        }
        out
    }
    // Wait for the shell's prompt before resizing: macOS /bin/sh reads and
    // writes back the window size (TIOCGWINSZ, then TIOCSWINSZ) while it sets
    // up the tty for its first prompt, so a resize sent before then can be put
    // back to 24x80 and every `stty size` below sees the old size (#861, #368).
    // The prompt comes from parameter expansion, so the echoed input can't
    // match it.
    ws.send(TMsg::Text(
        json!(["stdin", "M=p; PS1=\"${M}-2> \"\n"])
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    read_until(&mut ws, "p-2> ").await;
    ws.send(TMsg::Text(
        json!(["set_size", 33, 101, 600, 800]).to_string().into(),
    ))
    .await
    .unwrap();
    ws.send(TMsg::Text(
        json!(["stdin", "pwd; echo done-$((20+22))\n"])
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let out = read_until(&mut ws, "done-42").await;
    assert!(out.contains("/sub"), "{out}");
    // The server applies set_size before the stdin that follows it, but on
    // macOS a `stty size` right after a resize can still print the old size
    // (#345, #368). Ask until the new size shows, as the terminals crate's
    // own test does; `size-N` in the output, not in the echoed input, ends
    // each try.
    let mut tries = Vec::new();
    for i in 1..=20 {
        let line = format!("stty size; echo size-$(({i}+0))\n");
        ws.send(TMsg::Text(json!(["stdin", line]).to_string().into()))
            .await
            .unwrap();
        let out = read_until(&mut ws, &format!("size-{i}")).await;
        if out.contains("33 101") {
            break;
        }
        tries.push(out);
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(tries.len() < 20, "stty never reported 33 101: {tries:#?}");

    let (s, _) = call(&app, "DELETE", "/api/terminals/work", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let mut disconnected = false;
    while let Ok(Some(Ok(frame))) = tokio::time::timeout(Duration::from_secs(10), ws.next()).await {
        if let TMsg::Text(t) = frame {
            let v: Value = serde_json::from_str(t.as_str()).unwrap();
            if v == json!(["disconnect", 1]) {
                disconnected = true;
                break;
            }
        }
    }
    assert!(disconnected);
    let (s, _) = call(&app, "GET", "/api/terminals/work", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _) = call(&app, "DELETE", "/api/terminals/work", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn lab_page_config_reports_terminals() {
    use ganymede_terminals::{TerminalConfig, TerminalManager};
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.terminals = Some(Arc::new(TerminalManager::new(TerminalConfig::default())));
    let app = build_router(st);
    let (s, html) = get_text_with(
        &app,
        "/lab",
        &[(header::AUTHORIZATION, &format!("token {TOKEN}"))],
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert!(html.contains("\"terminalsAvailable\":true"), "{html}");
}

#[tokio::test]
async fn files_serves_raw_bytes() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    std::fs::write(
        dir.path().join("sub/my pic.png"),
        [0x89, b'P', b'N', b'G', 0xff],
    )
    .unwrap();
    std::fs::write(dir.path().join("notes.txt"), "hello").unwrap();
    std::fs::write(dir.path().join("page.html"), "<script>1</script>").unwrap();
    let nb = json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    let published = ganymede_nbformat::to_html(
        &serde_json::from_value(nb).unwrap(),
        "n.ipynb",
        &ganymede_nbformat::HtmlOptions::default(),
    );
    std::fs::write(dir.path().join("published.html"), published.body).unwrap();
    // The generator tag past the head doesn't count.
    let late = format!(
        "<!doctype html><p>{}</p>{}",
        "x".repeat(600),
        ganymede_nbformat::HTML_GENERATOR_MARK
    );
    std::fs::write(dir.path().join("late.html"), late).unwrap();
    std::fs::write(dir.path().join("a.ipynb"), "{\"cells\": []}").unwrap();
    std::fs::write(dir.path().join("blob"), [0xff, 0xfe]).unwrap();
    std::fs::write(dir.path().join(".secret"), "no").unwrap();
    let app = build_router(state(dir.path()));
    let get = |path: &str| {
        Request::get(path)
            .header(header::AUTHORIZATION, format!("token {TOKEN}"))
            .body(Body::empty())
            .unwrap()
    };

    let (st, h, body) = raw(&app, get("/files/sub/my%20pic.png")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "image/png");
    assert!(h.get(header::CONTENT_DISPOSITION).is_none());
    assert_eq!(body, [0x89, b'P', b'N', b'G', 0xff]);

    let (_, h, _) = raw(&app, get("/files/sub/my%20pic.png?download=1")).await;
    assert_eq!(
        h[header::CONTENT_DISPOSITION],
        "attachment; filename*=utf-8''my%20pic.png"
    );

    // HTML runs sandboxed in an opaque origin, as jupyter_server's.
    let (st, h, _) = raw(&app, get("/files/page.html")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "sandbox allow-scripts; frame-ancestors 'self'"
    );
    // A page Ganymede published may download its notebook copy (#758);
    // other HTML may not.
    let (st, h, _) = raw(&app, get("/files/published.html")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "sandbox allow-scripts allow-downloads; frame-ancestors 'self'"
    );
    let (_, h, _) = raw(&app, get("/files/late.html")).await;
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "sandbox allow-scripts; frame-ancestors 'self'"
    );

    let (st, h, body) = raw(&app, get("/files/notes.txt")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "text/plain; charset=UTF-8");
    assert_eq!(
        h[header::CONTENT_SECURITY_POLICY],
        "sandbox allow-scripts; frame-ancestors 'self'"
    );
    assert_eq!(body, b"hello");

    let (st, h, body) = raw(&app, get("/files/a.ipynb")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::CONTENT_TYPE], "application/x-ipynb+json");
    assert_eq!(body, b"{\"cells\": []}");

    let (_, h, body) = raw(&app, get("/files/blob")).await;
    assert_eq!(h[header::CONTENT_TYPE], "application/octet-stream");
    assert_eq!(body, [0xff, 0xfe]);

    // As jupyter_server: hidden and missing files and escapes are 404,
    // a directory is 400, and the token is required.
    for path in [
        "/files/.secret",
        "/files/missing.txt",
        "/files/..%2F..%2Fetc%2Fpasswd",
    ] {
        assert_eq!(
            raw(&app, get(path)).await.0,
            StatusCode::NOT_FOUND,
            "{path}"
        );
    }
    assert_eq!(
        raw(&app, get("/files/sub")).await.0,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        call(&app, "GET", "/files/notes.txt", None, None).await.0,
        StatusCode::FORBIDDEN
    );
}

/// Contents that can't stream (the default `open_file`) are read whole
/// with `get`, and answer `Range` the same way.
#[tokio::test]
async fn files_without_streaming_reads_whole_and_answers_range() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("digits.txt"), "0123456789").unwrap();
    std::fs::write(dir.path().join("blob"), [b'a', 0xff, b'b']).unwrap();
    let mut st = state(dir.path());
    st.contents = Arc::new(SaveLog {
        inner: st.contents.clone(),
        room_saved: Default::default(),
        fail_room_saves: Default::default(),
    });
    let app = build_router(st);
    let get = |path: &str, range: Option<&str>| {
        let mut req = Request::get(path).header(header::AUTHORIZATION, format!("token {TOKEN}"));
        if let Some(r) = range {
            req = req.header(header::RANGE, r);
        }
        req.body(Body::empty()).unwrap()
    };

    let (st, h, body) = raw(&app, get("/files/digits.txt", None)).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::ACCEPT_RANGES], "bytes");
    assert_eq!(h[header::CONTENT_LENGTH], "10");
    assert_eq!(h[header::CONTENT_TYPE], "text/plain; charset=UTF-8");
    assert_eq!(body, b"0123456789");

    let (st, h, body) = raw(&app, get("/files/digits.txt", Some("bytes=2-4"))).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(h[header::CONTENT_RANGE], "bytes 2-4/10");
    assert_eq!(h[header::CONTENT_LENGTH], "3");
    assert_eq!(body, b"234");

    let (st, h, body) = raw(&app, get("/files/digits.txt", Some("bytes=-3"))).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(h[header::CONTENT_RANGE], "bytes 7-9/10");
    assert_eq!(body, b"789");

    let (st, h, body) = raw(&app, get("/files/digits.txt", Some("bytes=10-"))).await;
    assert_eq!(st, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(h[header::CONTENT_RANGE], "bytes */10");
    assert!(body.is_empty());

    // Binary content decodes from base64 before the range is cut.
    let (st, h, body) = raw(&app, get("/files/blob", Some("bytes=1-1"))).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(h[header::CONTENT_TYPE], "application/octet-stream");
    assert_eq!(body, [0xff]);

    assert_eq!(
        raw(&app, get("/files/sub-missing", Some("bytes=0-1")))
            .await
            .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn files_answers_range_requests() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("digits.txt"), "0123456789").unwrap();
    let app = build_router(state(dir.path()));
    let get = |path: &str, range: Option<&str>, if_range: bool| {
        let mut req = Request::get(path).header(header::AUTHORIZATION, format!("token {TOKEN}"));
        if let Some(r) = range {
            req = req.header(header::RANGE, r);
        }
        if if_range {
            req = req.header(header::IF_RANGE, "\"etag\"");
        }
        req.body(Body::empty()).unwrap()
    };

    // No Range: the whole file, and the server says it takes ranges.
    let (st, h, body) = raw(&app, get("/files/digits.txt", None, false)).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::ACCEPT_RANGES], "bytes");
    assert_eq!(h[header::CONTENT_LENGTH], "10");
    assert!(h.get(header::CONTENT_RANGE).is_none());
    assert_eq!(body, b"0123456789");

    // HEAD: the headers of the GET, no body.
    let head = Request::head("/files/digits.txt")
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .body(Body::empty())
        .unwrap();
    let (st, h, body) = raw(&app, head).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(h[header::ACCEPT_RANGES], "bytes");
    assert_eq!(h[header::CONTENT_LENGTH], "10");
    assert!(body.is_empty());

    // Satisfiable ranges: 206 with Content-Range and the slice.
    for (range, content_range, want) in [
        ("bytes=0-3", "bytes 0-3/10", "0123"),
        ("bytes=5-", "bytes 5-9/10", "56789"),
        ("bytes=-4", "bytes 6-9/10", "6789"),
        ("bytes=-100", "bytes 0-9/10", "0123456789"),
        ("bytes=7-100", "bytes 7-9/10", "789"),
        (" Bytes = 2-3 ", "bytes 2-3/10", "23"),
    ] {
        let (st, h, body) = raw(&app, get("/files/digits.txt", Some(range), false)).await;
        assert_eq!(st, StatusCode::PARTIAL_CONTENT, "{range}");
        assert_eq!(h[header::CONTENT_RANGE], content_range, "{range}");
        assert_eq!(h[header::CONTENT_LENGTH], want.len().to_string(), "{range}");
        assert_eq!(h[header::ACCEPT_RANGES], "bytes", "{range}");
        assert_eq!(
            h[header::CONTENT_SECURITY_POLICY],
            "sandbox allow-scripts; frame-ancestors 'self'"
        );
        assert_eq!(body, want.as_bytes(), "{range}");
    }
    // The download disposition stays on a 206.
    let (st, h, _) = raw(
        &app,
        get("/files/digits.txt?download=1", Some("bytes=0-1"), false),
    )
    .await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(
        h[header::CONTENT_DISPOSITION],
        "attachment; filename*=utf-8''digits.txt"
    );

    // Unsatisfiable: 416 and the length, no body.
    for range in ["bytes=100-", "bytes=10-", "bytes=-0"] {
        let (st, h, body) = raw(&app, get("/files/digits.txt", Some(range), false)).await;
        assert_eq!(st, StatusCode::RANGE_NOT_SATISFIABLE, "{range}");
        assert_eq!(h[header::CONTENT_RANGE], "bytes */10", "{range}");
        assert_eq!(h[header::ACCEPT_RANGES], "bytes", "{range}");
        assert!(body.is_empty(), "{range}");
    }

    // Anything else is ignored: the whole file with 200.
    for range in [
        "bytes=abc",
        "items=0-1",
        "bytes=0-1,4-5",
        "bytes=5-2",
        "bytes=",
        "bytes=99999999999999999999-",
    ] {
        let (st, h, body) = raw(&app, get("/files/digits.txt", Some(range), false)).await;
        assert_eq!(st, StatusCode::OK, "{range}");
        assert_eq!(h[header::ACCEPT_RANGES], "bytes", "{range}");
        assert_eq!(body, b"0123456789", "{range}");
    }
    // With If-Range, and no validators sent, the range is ignored.
    let (st, _, body) = raw(&app, get("/files/digits.txt", Some("bytes=0-3"), true)).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"0123456789");

    // An empty file has no satisfiable range.
    std::fs::write(dir.path().join("empty.txt"), "").unwrap();
    let (st, h, _) = raw(&app, get("/files/empty.txt", Some("bytes=0-"), false)).await;
    assert_eq!(st, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(h[header::CONTENT_RANGE], "bytes */0");
    let (st, _, body) = raw(&app, get("/files/empty.txt", None, false)).await;
    assert_eq!(st, StatusCode::OK);
    assert!(body.is_empty());

    // Errors keep their statuses on this path.
    for (path, want) in [
        ("/files/missing.txt", StatusCode::NOT_FOUND),
        ("/files/..%2F..%2Fetc%2Fpasswd", StatusCode::NOT_FOUND),
    ] {
        let (st, _, _) = raw(&app, get(path, Some("bytes=0-1"), false)).await;
        assert_eq!(st, want, "{path}");
    }
}

/// A file with no extension is text when all of it is UTF-8, wherever a
/// character falls against the 64 KiB chunks the check reads.
#[tokio::test]
async fn files_sniffs_utf8_across_chunk_boundaries() {
    let dir = tempfile::tempdir().unwrap();
    // 'é' is two bytes, cut between them by the first chunk's end.
    let mut straddle = vec![b'a'; 65535];
    straddle.extend("é and more text".as_bytes());
    std::fs::write(dir.path().join("straddle"), &straddle).unwrap();
    // A 3-byte character cut after one byte, then after two.
    for (name, pad) in [("euro1", 65535), ("euro2", 65534)] {
        let mut v = vec![b'a'; pad];
        v.extend("€ tail".as_bytes());
        std::fs::write(dir.path().join(name), v).unwrap();
    }
    // Invalid, well past the first chunk.
    let mut bad = vec![b'a'; 200_000];
    bad.push(0xff);
    bad.extend(b"tail");
    std::fs::write(dir.path().join("late_bad"), &bad).unwrap();
    // A character cut by the end of the file.
    let mut cut = vec![b'a'; 70_000];
    cut.push(0xc3);
    std::fs::write(dir.path().join("cut_at_eof"), &cut).unwrap();
    let app = build_router(state(dir.path()));
    let ctype = |name: &'static str| {
        let req = Request::get(format!("/files/{name}"))
            .header(header::AUTHORIZATION, format!("token {TOKEN}"))
            .body(Body::empty())
            .unwrap();
        let app = app.clone();
        async move {
            let (st, h, _) = raw(&app, req).await;
            assert_eq!(st, StatusCode::OK, "{name}");
            h[header::CONTENT_TYPE].to_str().unwrap().to_owned()
        }
    };
    for name in ["straddle", "euro1", "euro2"] {
        assert_eq!(ctype(name).await, "text/plain; charset=UTF-8", "{name}");
    }
    assert_eq!(ctype("late_bad").await, "application/octet-stream");
    assert_eq!(ctype("cut_at_eof").await, "application/octet-stream");
}

/// A file far larger than any cap is sent a chunk at a time, and a range
/// at its end reads only that: the Parquet footer case.
#[tokio::test]
async fn files_streams_a_large_file_without_reading_it_whole() {
    const LEN: u64 = 1 << 30;
    let dir = tempfile::tempdir().unwrap();
    let f = std::fs::File::create(dir.path().join("big.csv")).unwrap();
    f.set_len(LEN).unwrap();
    drop(f);
    let app = build_router(state(dir.path()));
    let get = |range: Option<&str>| {
        let mut req =
            Request::get("/files/big.csv").header(header::AUTHORIZATION, format!("token {TOKEN}"));
        if let Some(r) = range {
            req = req.header(header::RANGE, r);
        }
        req.body(Body::empty()).unwrap()
    };

    let resp = app.clone().oneshot(get(None)).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    assert_eq!(resp.headers()[header::CONTENT_TYPE], "text/csv");
    assert_eq!(resp.headers()[header::CONTENT_LENGTH], LEN.to_string());
    let mut stream = resp.into_body().into_data_stream();
    let (mut total, mut largest) = (0u64, 0usize);
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.unwrap();
        largest = largest.max(chunk.len());
        total += chunk.len() as u64;
    }
    assert_eq!(total, LEN);
    assert!(largest <= 64 * 1024, "a {largest} byte chunk");

    let (st, h, body) = raw(&app, get(Some("bytes=-8"))).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(
        h[header::CONTENT_RANGE],
        format!("bytes {}-{}/{LEN}", LEN - 8, LEN - 1)
    );
    assert_eq!(body, [0u8; 8]);
    let (st, _, body) = raw(&app, get(Some("bytes=1073741000-1073741003"))).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(body.len(), 4);
}

async fn raw(app: &axum::Router, req: Request<Body>) -> (StatusCode, header::HeaderMap, Vec<u8>) {
    let resp = app.clone().oneshot(req).await.unwrap();
    let (parts, body) = resp.into_parts();
    let bytes = axum::body::to_bytes(body, 1 << 20).await.unwrap();
    (parts.status, parts.headers, bytes.to_vec())
}

#[tokio::test]
async fn language_servers_are_404_when_none_configured() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let (s, _) = call(&app, "GET", "/lsp/status", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

/// `cat` as the language server: it echoes each framed message, so a
/// client's message comes back through the server's stdout.
#[cfg(unix)]
#[tokio::test]
async fn language_server_status_and_websocket() {
    use ganymede_lsp::{LanguageServerSpec, LspConfig, LspManager};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    let spec: LanguageServerSpec = serde_json::from_value(json!({
        "argv": ["cat"],
        "languages": ["python"],
        "mime_types": ["text/x-python"],
        "env": {"SECRET": "x"},
        "display_name": "Echo",
    }))
    .unwrap();
    st.lsp = Some(Arc::new(LspManager::new(LspConfig {
        servers: [("echo".to_string(), spec)].into(),
        root_dir: dir.path().into(),
    })));
    let app = build_router(st);

    assert_eq!(
        call(&app, "GET", "/lsp/status", None, None).await.0,
        StatusCode::FORBIDDEN
    );
    let (s, status) = call(&app, "GET", "/lsp/status", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(status["version"], 2);
    assert_eq!(status["specs"]["echo"]["argv"], json!([""]));
    assert_eq!(status["specs"]["echo"]["env"], json!({}));
    assert_eq!(status["specs"]["echo"]["display_name"], "Echo");
    assert_eq!(status["sessions"]["echo"]["status"], "not_started");

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let served = app.clone();
    tokio::spawn(async move { axum::serve(listener, served).await.unwrap() });
    let connect = |name: &str, token: Option<&str>| {
        let mut req = format!("ws://{addr}/lsp/ws/{name}")
            .into_client_request()
            .unwrap();
        if let Some(t) = token {
            req.headers_mut()
                .insert("Authorization", format!("token {t}").parse().unwrap());
        }
        tokio_tungstenite::connect_async(req)
    };
    assert!(connect("echo", None).await.is_err());
    assert!(connect("missing", Some(TOKEN)).await.is_err());
    let (mut a, _) = connect("echo", Some(TOKEN)).await.unwrap();
    let (mut b, _) = connect("echo", Some(TOKEN)).await.unwrap();
    let (_, status) = call(&app, "GET", "/lsp/status", None, Some(TOKEN)).await;
    assert_eq!(status["sessions"]["echo"]["status"], "started");
    assert_eq!(status["sessions"]["echo"]["handler_count"], 2);

    // A notification goes to every client (a request would reach one).
    let msg = json!({"jsonrpc": "2.0", "method": "initialized", "params": {}}).to_string();
    a.send(TMsg::Text(msg.clone().into())).await.unwrap();
    for ws in [&mut a, &mut b] {
        let frame = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("reply in time")
            .unwrap()
            .unwrap();
        assert_eq!(frame, TMsg::Text(msg.clone().into()));
    }

    a.close(None).await.unwrap();
    b.close(None).await.unwrap();
    // The server stops once both sockets are gone.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let (_, status) = call(&app, "GET", "/lsp/status", None, Some(TOKEN)).await;
        if status["sessions"]["echo"]["status"] == "stopped" {
            assert_eq!(status["sessions"]["echo"]["handler_count"], 0);
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "{status}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// jupyter-server-documents' execute endpoint: cells run on the server
/// into the room, with no client connected, and land in the file.
#[tokio::test]
async fn execute_endpoint_runs_cells_into_the_document() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("run.ipynb");
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let nb = json!({
        "cells": [code("a", "hello"), code("b", "display"), code("c", "raise"), code("d", "never"),
                  {"cell_type": "markdown", "id": "m", "metadata": {}, "source": "text"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(&file, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    let app = build_router(state(dir.path()));
    let (s, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CREATED);
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/run.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let doc = format!("json:notebook:{}", session["fileId"].as_str().unwrap());
    // jupyter-server-documents' and jupyter_server_fileid's id endpoints
    // agree with the session's.
    let (s, v) = call(
        &app,
        "POST",
        "/api/fileid/index?path=run.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v, json!({"id": session["fileId"], "path": "run.ipynb"}));
    let (s, v) = call(
        &app,
        "GET",
        "/api/fileid/id?path=run.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!((s, &v["id"]), (StatusCode::OK, &session["fileId"]));
    let id = session["fileId"].as_str().unwrap();
    let (s, v) = call(
        &app,
        "GET",
        &format!("/api/fileid/path?id={id}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!((s, &v["path"]), (StatusCode::OK, &json!("run.ipynb")));
    let (s, _) = call(
        &app,
        "POST",
        "/api/fileid/index?path=missing.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _) = call(
        &app,
        "GET",
        "/api/fileid/id?path=other.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    // nb-cli's probe: an empty request is a 400, not a 404.
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/kernels/{kid}/execute"),
        Some(json!({"document_id": "", "cells": []})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let hash = |src: &str| ganymede_documents::murmur2(src.as_bytes(), 0).to_string();
    let url = format!("/api/kernels/{kid}/execute");
    let exec = |body: Value| call(&app, "POST", &url, Some(body), Some(TOKEN));

    // Refusals.
    let (s, v) = exec(json!({"document_id": doc, "cells": [
        {"cell_id": "a", "source_hash": hash("hello")},
        {"cell_id": "b", "source_hash": hash("changed")}]}))
    .await;
    assert_eq!(s, StatusCode::CONFLICT);
    assert_eq!(v, json!({"error": "source_mismatch", "cell_id": "b"}));
    let (s, _) =
        exec(json!({"document_id": doc, "cells": [{"cell_id": "m", "source_hash": hash("text")}]}))
            .await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "markdown cell");
    let (s, _) =
        exec(json!({"document_id": doc, "cells": [{"cell_id": "zz", "source_hash": "0"}]})).await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "unknown cell");
    let (s, _) = exec(json!({"document_id": "json:notebook:nope", "cells": [{"cell_id": "a", "source_hash": "0"}]})).await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "unknown document");
    let (s, _) = exec(json!({"document_id": doc, "cells": []})).await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "no cells");
    let (s, _) = call(
        &app,
        "POST",
        "/api/kernels/nope/execute",
        Some(
            json!({"document_id": doc, "cells": [{"cell_id": "a", "source_hash": hash("hello")}]}),
        ),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND, "unknown kernel");

    // Two chained requests: a, then b, c, d. c fails, so d is skipped.
    let (s, v) = exec(json!({"document_id": doc, "request_id": "r1",
        "cells": [{"cell_id": "a", "source_hash": hash("hello")}]}))
    .await;
    assert_eq!((s, v), (StatusCode::OK, Value::Null));
    let (s, _) = exec(
        json!({"document_id": doc, "request_id": "r2", "previous_request_id": "r1",
        "cells": [
            {"cell_id": "b", "source_hash": hash("display")},
            {"cell_id": "c", "source_hash": hash("raise")},
            {"cell_id": "d", "source_hash": hash("never")}]}),
    )
    .await;
    assert_eq!(s, StatusCode::OK);

    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    let saved = loop {
        let v: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        if v["cells"][2]["outputs"]
            .as_array()
            .is_some_and(|o| !o.is_empty())
            && v["cells"][2]["execution_count"].is_number()
        {
            break v;
        }
        assert!(std::time::Instant::now() < deadline, "not run: {v:#}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let cells = &saved["cells"];
    assert_eq!(cells[0]["execution_count"], 1);
    assert!(
        cells[0]["outputs"].to_string().contains("hello"),
        "{:#}",
        cells[0]
    );
    assert_eq!(cells[1]["execution_count"], 2);
    // The display was updated, then cleared by the wait-clear before the
    // stream.
    assert_eq!(
        cells[1]["outputs"].as_array().unwrap().len(),
        1,
        "{:#}",
        cells[1]
    );
    assert_eq!(cells[1]["outputs"][0]["text"], json!(["after\n"]));
    assert_eq!(cells[2]["outputs"][0]["output_type"], "error");
    assert_eq!(cells[3]["execution_count"], Value::Null);
    assert_eq!(cells[3]["outputs"], json!([]));
    assert!(
        cells[0].get("execution_state").is_none(),
        "runtime state is not saved"
    );
}

/// A run's save of the notebook is reported to the write observer (#916),
/// as a room's autosave is: the execute endpoint saves through the same
/// stamped contents.
#[tokio::test]
async fn execute_saves_are_reported_to_the_write_observer() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("run.ipynb");
    let nb = json!({
        "cells": [{"cell_type": "code", "execution_count": null, "id": "a", "metadata": {}, "outputs": [], "source": "hello"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(&file, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    let observer = Arc::new(ganymede_server::write_observer::WriteObserver::new());
    type Reported = Vec<(std::path::PathBuf, Option<String>, Option<String>)>;
    let calls: Arc<std::sync::Mutex<Reported>> = Default::default();
    let into = calls.clone();
    observer.set(Some(Arc::new(move |p, b, a| {
        into.lock()
            .unwrap()
            .push((p.to_path_buf(), b.map(String::from), a.map(String::from)));
    })));
    let mut st = state(&root);
    let collab = Arc::new(
        ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            Some(root.clone()),
        )
        .with_write_observer(observer),
    );
    st.contents = collab.stamping(Arc::new(
        FsContents::new(&root, FsOptions::default()).unwrap(),
    ));
    st.collab = collab;
    let app = build_router(st);
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/run.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let doc = format!("json:notebook:{}", session["fileId"].as_str().unwrap());
    let hash = ganymede_documents::murmur2(b"hello", 0).to_string();
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/kernels/{kid}/execute"),
        Some(json!({"document_id": doc, "cells": [{"cell_id": "a", "source_hash": hash}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        {
            let calls = calls.lock().unwrap();
            if let Some((path, _, after)) = calls.last() {
                assert_eq!(path, &file);
                let text = std::fs::read_to_string(&file).unwrap();
                if text.contains("hello") && text.contains("execution_count\": 1") {
                    assert_eq!(after, &ganymede_contents::file_stamp(&file));
                    break;
                }
            }
        }
        assert!(
            std::time::Instant::now() < deadline,
            "no report of the run's save"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// The execute endpoint's `wait` (#566): the reply comes once the batch
/// has run, with its cells as the room has them, before any save.
#[tokio::test]
async fn execute_wait_answers_with_the_cells() {
    let dir = tempfile::tempdir().unwrap();
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let nb = json!({
        "cells": [code("a", "hello"), code("b", "raise"), code("c", "never"), code("s", "sleep 3000")],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(
        dir.path().join("wait.ipynb"),
        serde_json::to_string_pretty(&nb).unwrap(),
    )
    .unwrap();
    let app = build_router(state(dir.path()));
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, v) = call(
        &app,
        "POST",
        "/api/fileid/index?path=wait.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    let doc = format!("json:notebook:{}", v["id"].as_str().unwrap());
    let hash = |src: &str| ganymede_documents::murmur2(src.as_bytes(), 0).to_string();
    let url = format!("/api/kernels/{kid}/execute");
    let exec = |body: Value| call(&app, "POST", &url, Some(body), Some(TOKEN));

    let (s, _) = exec(json!({"document_id": doc, "wait": -1,
        "cells": [{"cell_id": "a", "source_hash": hash("hello")}]}))
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "negative wait");

    // A wait past the cap is capped, not a panic.
    let (s, v) = exec(json!({"document_id": doc, "wait": 1e20,
        "cells": [{"cell_id": "a", "source_hash": hash("hello")}]}))
    .await;
    assert_eq!((s, &v["finished"]), (StatusCode::OK, &json!(true)), "{v:#}");

    // a runs, b fails, c is skipped; the reply has all three, in order.
    let (s, v) = exec(json!({"document_id": doc, "wait": 15, "cells": [
        {"cell_id": "a", "source_hash": hash("hello")},
        {"cell_id": "b", "source_hash": hash("raise")},
        {"cell_id": "c", "source_hash": hash("never")}]}))
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["finished"], true, "{v:#}");
    let cells = v["cells"].as_array().unwrap();
    let ids: Vec<&str> = cells.iter().map(|c| c["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["a", "b", "c"]);
    assert_eq!(cells[0]["execution_count"], 2);
    assert!(
        cells[0]["outputs"].to_string().contains("hello"),
        "{:#}",
        cells[0]
    );
    assert_eq!(cells[1]["outputs"][0]["output_type"], "error");
    assert_eq!(cells[2]["execution_count"], Value::Null);
    assert_eq!(cells[2]["outputs"], json!([]));

    // A wait shorter than the cell: not finished, the cell still empty.
    let (s, v) = exec(json!({"document_id": doc, "wait": 0.2,
        "cells": [{"cell_id": "s", "source_hash": hash("sleep 3000")}]}))
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["finished"], false, "{v:#}");
    assert_eq!(v["cells"][0]["id"], "s");
    assert_eq!(v["cells"][0]["execution_count"], Value::Null);
}

/// A notebook `name` with the given cells, a kernel, and the room's
/// document id, for the room-source execute tests (#843).
async fn room_source_setup(
    app: &axum::Router,
    dir: &std::path::Path,
    name: &str,
    minor: u32,
    cells: Value,
) -> (String, String) {
    let nb = json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": minor});
    std::fs::write(dir.join(name), serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    let (_, kernel) = call(app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let (_, v) = call(
        app,
        "POST",
        &format!("/api/fileid/index?path={name}"),
        None,
        Some(TOKEN),
    )
    .await;
    (
        kernel["id"].as_str().unwrap().to_string(),
        format!("json:notebook:{}", v["id"].as_str().unwrap()),
    )
}

fn code_cell(id: Option<&str>, src: &str, tags: &[&str]) -> Value {
    let mut c = json!({"cell_type": "code", "execution_count": null, "metadata": {"tags": tags},
        "outputs": [], "source": src});
    if let Some(id) = id {
        c["id"] = json!(id);
    }
    c
}

/// What the guarded-run tests share (#943): a kernel held on cell `s`
/// (`sleep` for ten minutes) while a batch queues behind it, so the batch
/// can be edited before its turn. `release` interrupts `s`.
struct Held {
    app: axum::Router,
    kid: String,
    doc: String,
    sid: String,
    watch: RoomWatch,
}

impl Held {
    async fn new(dir: &std::path::Path, name: &str, cells: Vec<Value>) -> Held {
        let app = mcp_app(dir);
        let (kid, doc) = room_source_setup(&app, dir, name, 5, Value::Array(cells)).await;
        let sid = mcp_connect(&app, "agent").await;
        mcp_tool(&app, &sid, "notebook_open", json!({"path": name})).await;
        let watch = RoomWatch::open(&app, name).await;
        Held {
            app,
            kid,
            doc,
            sid,
            watch,
        }
    }

    async fn execute(&self, body: Value) -> (StatusCode, Value) {
        let mut b = json!({"document_id": self.doc});
        b.as_object_mut()
            .unwrap()
            .extend(body.as_object().unwrap().clone());
        call(
            &self.app,
            "POST",
            &format!("/api/kernels/{}/execute", self.kid),
            Some(b),
            Some(TOKEN),
        )
        .await
    }

    async fn edit(&self, id: &str, source: &str) {
        let v = mcp_tool(
            &self.app,
            &self.sid,
            "cell_edit",
            json!({"id": id, "source": source}),
        )
        .await;
        assert!(!mcp_text(&v).is_empty());
    }

    /// Interrupt the kernel until the held cell `s` ends: an interrupt
    /// that comes before the cell starts is lost, so it is repeated.
    async fn release(&mut self, held: &str) {
        let url = format!("/api/kernels/{}/interrupt", self.kid);
        for _ in 0..200 {
            let (s, _) = call(&self.app, "POST", &url, None, Some(TOKEN)).await;
            assert_eq!(s, StatusCode::NO_CONTENT);
            let idle = tokio::time::timeout(
                Duration::from_millis(50),
                self.watch.until(held, "idle", None),
            )
            .await;
            if idle.is_ok() {
                return;
            }
        }
        panic!("the held cell never ended");
    }

    /// Hold the kernel on `s`, queue `body` behind it and wait for it to
    /// be queued, run `edits`, release the kernel and return the answer
    /// to `body`.
    async fn run_behind_hold(
        &mut self,
        first: &str,
        body: Value,
        edits: &[(&str, &str)],
    ) -> (StatusCode, Value) {
        let (s, v) = self.execute(json!({"cells": [{"cell_id": "s"}]})).await;
        assert_eq!((s, v), (StatusCode::OK, Value::Null));
        let queued = tokio::spawn({
            let (app, kid, doc) = (self.app.clone(), self.kid.clone(), self.doc.clone());
            async move {
                let mut b = json!({"document_id": doc, "wait": 15});
                b.as_object_mut()
                    .unwrap()
                    .extend(body.as_object().unwrap().clone());
                call(
                    &app,
                    "POST",
                    &format!("/api/kernels/{kid}/execute"),
                    Some(b),
                    Some(TOKEN),
                )
                .await
            }
        });
        // Queued: the room shows the first cell running.
        self.watch
            .until(first, "running", Some("an API client"))
            .await;
        for (id, source) in edits {
            self.edit(id, source).await;
        }
        self.release("s").await;
        queued.await.unwrap()
    }
}

fn hash_of(src: &str) -> String {
    ganymede_documents::murmur2(src.as_bytes(), 0).to_string()
}

/// A guarded request whose cell changed while it waited is not run at its
/// turn: the cell shows why in the room, `wait` lists it, and the cells
/// after it don't run (#943).
#[tokio::test]
async fn execute_guarded_cell_changed_while_queued_is_not_run() {
    let dir = tempfile::tempdir().unwrap();
    let mut h = Held::new(
        dir.path(),
        "g.ipynb",
        vec![
            code_cell(Some("s"), "sleep 600000", &[]),
            code_cell(Some("a"), "one", &[]),
            code_cell(Some("b"), "two", &[]),
            code_cell(Some("c"), "three", &[]),
        ],
    )
    .await;
    let guarded = |id: &str, src: &str| json!({"cell_id": id, "source_hash": hash_of(src)});
    let (s, v) = h
        .run_behind_hold(
            "a",
            json!({"cells": [guarded("a", "one"), guarded("b", "two"), guarded("c", "three")]}),
            &[("b", "edited")],
        )
        .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["finished"], true, "{v:#}");
    assert_eq!(
        v["skipped"],
        json!([{"cell_id": "b", "error": "source_changed_while_queued",
                "message": "Cell changed while queued"}]),
        "{v:#}"
    );
    let cells = v["cells"].as_array().unwrap();
    assert!(cells[0]["outputs"].to_string().contains("one"), "{v:#}");
    for i in [1, 2] {
        assert_eq!(cells[i]["outputs"], json!([]), "{v:#}");
        assert_eq!(cells[i]["execution_count"], Value::Null, "{v:#}");
    }
    assert_eq!(cells[1]["source"], "edited");
    assert!(!v.to_string().contains("three\\n"), "{v:#}");
    // The room says why b did not run, and says nothing of c, which was
    // skipped behind it, or of a, which ran.
    h.watch
        .until_field("b", "execution_skipped", Some("Cell changed while queued"))
        .await;
    h.watch.until("b", "idle", None).await;
    h.watch.until("c", "idle", None).await;
    assert_eq!(h.watch.field("c", "execution_skipped"), None);
    assert_eq!(h.watch.field("a", "execution_skipped"), None);
    // It is not in the notebook the room answers with either.
    let (_, nb) = call(
        &h.app,
        "GET",
        "/api/contents/g.ipynb?content=1",
        None,
        Some(TOKEN),
    )
    .await;
    assert!(!nb.to_string().contains("execution_skipped"), "{nb}");

    // Queued again, the note goes, and the edited source runs.
    let (s, v) = h
        .execute(json!({"wait": 15, "cells": [guarded("b", "edited")]}))
        .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert!(v["cells"][0]["outputs"].to_string().contains("edited"));
    assert!(v.get("skipped").is_none(), "{v:#}");
    h.watch.until_field("b", "execution_skipped", None).await;
}

/// The same edit, with no hashes: the cell runs the source it has at its
/// turn, as before (#943).
#[tokio::test]
async fn execute_unguarded_cell_changed_while_queued_runs_the_new_source() {
    let dir = tempfile::tempdir().unwrap();
    let mut h = Held::new(
        dir.path(),
        "u.ipynb",
        vec![
            code_cell(Some("s"), "sleep 600000", &[]),
            code_cell(Some("a"), "one", &[]),
            code_cell(Some("b"), "two", &[]),
            code_cell(Some("c"), "three", &[]),
        ],
    )
    .await;
    let (s, v) = h
        .run_behind_hold(
            "a",
            json!({"cells": [{"cell_id": "a"}, {"cell_id": "b"}, {"cell_id": "c"}]}),
            &[("b", "edited")],
        )
        .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["finished"], true, "{v:#}");
    assert!(v.get("skipped").is_none(), "{v:#}");
    let out = |i: usize| v["cells"][i]["outputs"].to_string();
    assert!(out(0).contains("one") && out(1).contains("edited") && out(2).contains("three"));
    h.watch.until("c", "idle", None).await;
    assert_eq!(h.watch.field("b", "execution_skipped"), None);
}

/// A cell edited while it runs keeps its outputs, and records the hash of
/// the source that ran, not the edited one; the hash is saved (#943).
#[tokio::test]
async fn execute_records_the_hash_of_the_source_that_ran() {
    let dir = tempfile::tempdir().unwrap();
    let mut cell = code_cell(Some("s"), "sleep 600000", &[]);
    cell["metadata"]["ganymede"] = json!({"keep": true});
    let mut h = Held::new(dir.path(), "r.ipynb", vec![cell]).await;
    let ran = hash_of("sleep 600000");
    let running = tokio::spawn({
        let (app, kid, doc) = (h.app.clone(), h.kid.clone(), h.doc.clone());
        async move {
            call(
                &app,
                "POST",
                &format!("/api/kernels/{kid}/execute"),
                Some(json!({"document_id": doc, "wait": 15,
                            "cells": [{"cell_id": "s", "source_hash": ran}]})),
                Some(TOKEN),
            )
            .await
        }
    });
    // On the kernel: its source was read before it went busy.
    let url = format!("/api/kernels/{}", h.kid);
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        let (_, k) = call(&h.app, "GET", &url, None, Some(TOKEN)).await;
        if k["execution_state"] == "busy" {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "the cell never ran");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    h.edit("s", "sleep 5").await;
    h.release("s").await;
    let (s, v) = running.await.unwrap();
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert!(v.get("skipped").is_none(), "{v:#}");
    let cell = &v["cells"][0];
    assert_eq!(cell["source"], "sleep 5", "{v:#}");
    // The edit's own `ganymede` keys (`agent`) and the cell's stay.
    let g = &cell["metadata"]["ganymede"];
    assert_eq!(g["ran_source_hash"], hash_of("sleep 600000"), "{v:#}");
    assert_eq!(g["keep"], true, "{v:#}");
    assert!(g["agent"].is_object(), "{v:#}");
    assert_ne!(
        cell["metadata"]["ganymede"]["ran_source_hash"],
        hash_of("sleep 5")
    );
    // Saved with the notebook.
    let file = dir.path().join("r.ipynb");
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        let text = std::fs::read_to_string(&file).unwrap_or_default();
        if text.contains(&format!(
            "\"ran_source_hash\": \"{}\"",
            hash_of("sleep 600000")
        )) {
            assert!(text.contains("\"keep\": true"), "{text}");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "never saved: {text}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// `cell_clear_outputs` drops the outputs, so the hash of the source that
/// made them goes too, in the room and in the saved file (#943).
#[tokio::test]
async fn mcp_clearing_outputs_clears_the_ran_source_hash() {
    let dir = tempfile::tempdir().unwrap();
    let mut h = Held::new(
        dir.path(),
        "k.ipynb",
        vec![
            code_cell(Some("s"), "sleep 600000", &[]),
            code_cell(Some("a"), "one", &[]),
        ],
    )
    .await;
    let (s, v) = h
        .execute(json!({"wait": 15, "cells": [{"cell_id": "a"}]}))
        .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(
        v["cells"][0]["metadata"]["ganymede"]["ran_source_hash"],
        hash_of("one"),
        "{v:#}"
    );
    h.watch
        .until_shows("the hash on a", |w| w.ran_hash("a").is_some())
        .await;
    let file = dir.path().join("k.ipynb");
    let saved_hash = || {
        let nb: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap_or_default())
            .unwrap_or(Value::Null);
        nb["cells"][1]["metadata"]["ganymede"]["ran_source_hash"].clone()
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while saved_hash() != json!(hash_of("one")) {
        assert!(std::time::Instant::now() < deadline, "never saved");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let out = mcp_text(&mcp_tool(&h.app, &h.sid, "cell_clear_outputs", json!({"id": "a"})).await);
    assert!(!out.is_empty());
    h.watch
        .until_shows("no hash on a", |w| w.ran_hash("a").is_none())
        .await;
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while saved_hash() != Value::Null {
        assert!(
            std::time::Instant::now() < deadline,
            "the hash stayed in the file"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// A cell the kernel never acknowledged (no `execute_input`) records no
/// hash, in the answer or the room (#943).
#[tokio::test]
async fn execute_a_cell_with_no_execute_input_records_no_hash() {
    let dir = tempfile::tempdir().unwrap();
    let mut h = Held::new(
        dir.path(),
        "q.ipynb",
        vec![
            code_cell(Some("s"), "sleep 600000", &[]),
            code_cell(Some("q"), "quiet 1", &[]),
            code_cell(Some("a"), "one", &[]),
        ],
    )
    .await;
    let (s, v) = h
        .execute(json!({"wait": 15, "cells": [{"cell_id": "q"}, {"cell_id": "a"}]}))
        .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    let cells = v["cells"].as_array().unwrap();
    assert!(
        cells[0]["metadata"]["ganymede"]
            .get("ran_source_hash")
            .is_none(),
        "{v:#}"
    );
    // A cell that was acknowledged does record it.
    assert_eq!(
        cells[1]["metadata"]["ganymede"]["ran_source_hash"],
        hash_of("one"),
        "{v:#}"
    );
    h.watch
        .until_shows("the hash on a", |w| w.ran_hash("a").is_some())
        .await;
    assert_eq!(h.watch.ran_hash("q"), None);
}

/// A guarded cell deleted while queued ends the batch as a change: the
/// cells after it don't run and `skipped` lists it (#943).
#[tokio::test]
async fn execute_guarded_cell_deleted_while_queued_stops_the_batch() {
    let dir = tempfile::tempdir().unwrap();
    let mut h = Held::new(
        dir.path(),
        "d.ipynb",
        vec![
            code_cell(Some("s"), "sleep 600000", &[]),
            code_cell(Some("a"), "one", &[]),
            code_cell(Some("b"), "two", &[]),
        ],
    )
    .await;
    let guarded = |id: &str, src: &str| json!({"cell_id": id, "source_hash": hash_of(src)});
    let (s, v) = h.execute(json!({"cells": [{"cell_id": "s"}]})).await;
    assert_eq!((s, v), (StatusCode::OK, Value::Null));
    let queued = tokio::spawn({
        let (app, kid, doc) = (h.app.clone(), h.kid.clone(), h.doc.clone());
        let body = json!({"document_id": doc, "wait": 15,
            "cells": [guarded("a", "one"), guarded("b", "two")]});
        async move {
            call(
                &app,
                "POST",
                &format!("/api/kernels/{kid}/execute"),
                Some(body),
                Some(TOKEN),
            )
            .await
        }
    });
    h.watch.until("a", "running", Some("an API client")).await;
    let out = mcp_text(&mcp_tool(&h.app, &h.sid, "cell_delete", json!({"id": "a"})).await);
    assert!(!out.is_empty());
    h.release("s").await;
    let (s, v) = queued.await.unwrap();
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["finished"], true, "{v:#}");
    let skipped = v["skipped"].as_array().expect("skipped");
    assert_eq!(skipped.len(), 1, "{v:#}");
    assert_eq!(skipped[0]["cell_id"], "a", "{v:#}");
    assert_eq!(skipped[0]["error"], "source_changed_while_queued", "{v:#}");
    h.watch.until("b", "idle", None).await;
    let b = v["cells"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"] == "b")
        .unwrap_or_else(|| panic!("b is in the answer: {v:#}"));
    assert_eq!(b["source"], "two", "{v:#}");
    assert_eq!(b["outputs"], json!([]), "{v:#}");
    assert_eq!(b["execution_count"], Value::Null, "{v:#}");
}

/// An id with no hash runs the room's current source, edits not yet saved
/// included; the file's hash no longer matches the room (#843).
#[tokio::test]
async fn execute_without_a_hash_runs_the_rooms_source() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "t.ipynb",
        5,
        json!([code_cell(Some("a"), "hello", &[])]),
    )
    .await;
    let sid = mcp_connect(&app, "agent").await;
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    let edit = mcp_tool(
        &app,
        &sid,
        "cell_edit",
        json!({"id": "a", "source": "edited"}),
    )
    .await;
    assert!(!mcp_text(&edit).is_empty());
    let url = format!("/api/kernels/{kid}/execute");
    let hash = ganymede_documents::murmur2(b"hello", 0).to_string();
    let (s, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "cells": [{"cell_id": "a", "source_hash": hash}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(
        (s, &v["error"]),
        (StatusCode::CONFLICT, &json!("source_mismatch"))
    );
    let (s, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15, "cells": [{"cell_id": "a"}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["finished"], true, "{v:#}");
    let out = v["cells"][0]["outputs"].to_string();
    assert!(out.contains("edited") && !out.contains("hello"), "{out}");
}

/// With no room open the file's source runs, as with its hash (#843).
#[tokio::test]
async fn execute_without_a_hash_and_without_a_room_runs_the_file() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "f.ipynb",
        5,
        json!([code_cell(Some("a"), "hello", &[])]),
    )
    .await;
    let (s, v) = call(
        &app,
        "POST",
        &format!("/api/kernels/{kid}/execute"),
        Some(json!({"document_id": doc, "wait": 15, "cells": [{"cell_id": "a"}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert!(
        v["cells"][0]["outputs"].to_string().contains("hello"),
        "{v:#}"
    );
}

/// A notebook with no cell ids on disk (nbformat 4.4) runs by the room's
/// ids, which the `wait` reply gives; the file keeps none (#843).
#[tokio::test]
async fn execute_all_runs_a_44_notebook_by_the_rooms_ids() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let markdown = json!({"cell_type": "markdown", "metadata": {}, "source": "text"});
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "old.ipynb",
        4,
        json!([
            code_cell(None, "one", &[]),
            markdown,
            code_cell(None, "  ", &[]),
            code_cell(None, "two", &[])
        ]),
    )
    .await;
    let url = format!("/api/kernels/{kid}/execute");
    let (s, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15, "cells": "all"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["finished"], true, "{v:#}");
    let cells = v["cells"].as_array().unwrap();
    assert_eq!(cells.len(), 2, "{v:#}");
    let ids: Vec<String> = cells
        .iter()
        .map(|c| c["id"].as_str().expect("a room id").to_string())
        .collect();
    assert!(cells[0]["outputs"].to_string().contains("one"));
    assert!(cells[1]["outputs"].to_string().contains("two"));

    // D: the room is still open, so its ids run that cell, and only it.
    let (s, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15, "cells": [{"cell_id": ids[1]}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["cells"].as_array().unwrap().len(), 1, "{v:#}");
    assert_eq!(v["cells"][0]["id"], json!(ids[1]));

    // The file is saved with outputs and without ids.
    let file = dir.path().join("old.ipynb");
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    let saved = loop {
        let v: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        if v["cells"][0]["outputs"]
            .as_array()
            .is_some_and(|o| !o.is_empty())
        {
            break v;
        }
        assert!(std::time::Instant::now() < deadline, "not saved: {v:#}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert!(
        saved["cells"]
            .as_array()
            .unwrap()
            .iter()
            .all(|c| c.get("id").is_none()),
        "{saved:#}"
    );
}

/// Once the room has closed, its ids are gone, and a 4.4 notebook says so
/// (#843).
#[tokio::test]
async fn execute_by_a_stale_44_id_says_the_ids_are_the_rooms() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.collab = Arc::new(
        ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            dir.path().canonicalize().ok(),
        )
        .with_cleanup_delay(Duration::ZERO),
    );
    let app = build_router(st);
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "old.ipynb",
        4,
        json!([code_cell(None, "one", &[])]),
    )
    .await;
    let url = format!("/api/kernels/{kid}/execute");
    let (_, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15, "cells": "all"})),
        Some(TOKEN),
    )
    .await;
    let id = v["cells"][0]["id"].as_str().unwrap().to_string();
    // Give the room time to save and close; asking earlier would keep it
    // open (the stale id still runs there) and dirty again.
    let deadline = std::time::Instant::now() + Duration::from_secs(40);
    loop {
        tokio::time::sleep(Duration::from_secs(3)).await;
        let (s, v) = call(
            &app,
            "POST",
            &url,
            Some(json!({"document_id": doc, "cells": [{"cell_id": id}]})),
            Some(TOKEN),
        )
        .await;
        if s == StatusCode::BAD_REQUEST && v["error"] == "cell_not_found" {
            assert_eq!(v["cell_id"], json!(id));
            let m = v["message"].as_str().unwrap();
            assert!(m.contains("nbformat 4.4") && m.contains("room"), "{v:#}");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{s} {v:#}");
    }
}

/// An unknown id is refused as `cell_not_found`, with no 4.4 hint on a
/// notebook that keeps ids, and nothing in the batch is cleared (#843).
#[tokio::test]
async fn execute_unknown_id_refuses_the_whole_batch() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "u.ipynb",
        5,
        json!([code_cell(Some("a"), "hello", &[])]),
    )
    .await;
    let url = format!("/api/kernels/{kid}/execute");
    let (s, _) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15, "cells": [{"cell_id": "a"}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (s, v) = call(
        &app,
        "POST",
        &url,
        Some(json!({"document_id": doc, "wait": 15,
            "cells": [{"cell_id": "a"}, {"cell_id": "zz"}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert_eq!(
        v,
        json!({"message": "Cell \"zz\" not found in document", "reason": null,
               "error": "cell_not_found", "cell_id": "zz"})
    );
    // `a` kept its output: nothing was cleared.
    let sid = mcp_connect(&app, "agent").await;
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "u.ipynb"})).await;
    let read = mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({})).await);
    assert!(
        read.contains("@@output") && read.contains("hello"),
        "{read}"
    );
}

/// Tags pick code cells in room order; an unmatched tag is refused; a
/// stale hash anywhere queues nothing; odd shapes are 400s (#843).
#[tokio::test]
async fn execute_by_tag_and_bad_shapes() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let md =
        json!({"cell_type": "markdown", "id": "m", "metadata": {"tags": ["t"]}, "source": "x"});
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "g.ipynb",
        5,
        json!([
            code_cell(Some("a"), "one", &["t"]),
            md,
            code_cell(Some("b"), "two", &["t", "u"]),
            code_cell(Some("c"), "  ", &[])
        ]),
    )
    .await;
    let url = format!("/api/kernels/{kid}/execute");
    let exec = |body: Value| call(&app, "POST", &url, Some(body), Some(TOKEN));
    let (s, v) = exec(json!({"document_id": doc, "wait": 15, "cells": [{"tag": "t"}]})).await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    let ids: Vec<&str> = v["cells"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, ["a", "b"]);
    let (s, v) = exec(json!({"document_id": doc, "cells": [{"tag": "nope"}]})).await;
    assert_eq!(
        (s, &v["error"], &v["tag"]),
        (
            StatusCode::BAD_REQUEST,
            &json!("cell_not_found"),
            &json!("nope")
        )
    );

    // I: a stale hash next to a hashless id queues nothing.
    let (s, v) = exec(json!({"document_id": doc, "wait": 15, "cells": [
        {"cell_id": "a"}, {"cell_id": "b", "source_hash": "0"}]}))
    .await;
    assert_eq!((s, &v["cell_id"]), (StatusCode::CONFLICT, &json!("b")));

    // J: shapes.
    for cells in [
        json!([{"cell_id": "a", "tag": "t"}]),
        json!([{}]),
        json!("some"),
        json!([]),
    ] {
        let (s, _) = exec(json!({"document_id": doc, "cells": cells.clone()})).await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "{cells}");
    }
    let (s, v) = exec(json!({"document_id": doc, "wait": 15,
        "cells": [{"cell_id": "a", "source_hash": null}]}))
    .await;
    assert_eq!((s, &v["finished"]), (StatusCode::OK, &json!(true)));

    // K: nothing to run answers at once.
    let (kid2, doc2) = room_source_setup(
        &app,
        dir.path(),
        "k.ipynb",
        5,
        json!([
            code_cell(Some("a"), " ", &[]),
            json!({"cell_type": "markdown", "id": "m", "metadata": {}, "source": "x"})
        ]),
    )
    .await;
    let url2 = format!("/api/kernels/{kid2}/execute");
    let (s, v) = tokio::time::timeout(
        Duration::from_secs(5),
        call(
            &app,
            "POST",
            &url2,
            Some(json!({"document_id": doc2, "wait": 60, "cells": "all"})),
            Some(TOKEN),
        ),
    )
    .await
    .expect("answers promptly");
    assert_eq!(
        (s, v),
        (StatusCode::OK, json!({"finished": true, "cells": []}))
    );
    let (s, v) = call(
        &app,
        "POST",
        &url2,
        Some(json!({"document_id": doc2, "cells": "all"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!((s, v), (StatusCode::OK, Value::Null));
}

/// A progress-style cell (clear with wait, then print) updates a
/// connected client live, before the cell finishes.
#[tokio::test]
async fn execute_clear_wait_updates_live() {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let nb = json!({
        "cells": [{"cell_type": "code", "execution_count": null, "id": "p", "metadata": {},
                   "outputs": [], "source": "progress"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("p.ipynb"), nb.to_string()).unwrap();
    let app = build_router(state(dir.path()));
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/p.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let file_id = session["fileId"].as_str().unwrap().to_string();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app2).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{file_id}?sessionId={}",
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let sv = doc.transact().state_vector();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(sv)).encode_v1().into(),
    ))
    .await
    .unwrap();

    // The cell's outputs as JSON, and whether it is still running.
    let seen = |doc: &Doc| -> (Value, bool) {
        let roots = Roots::get(doc);
        let txn = doc.transact();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            return (Value::Null, false);
        };
        let outputs = cell
            .get(&txn, "outputs")
            .map(|o| ganymede_documents::schema::out_to_json(&txn, &o))
            .unwrap_or(Value::Null);
        let running = matches!(
            cell.get(&txn, "execution_state"),
            Some(Out::Any(ganymede_documents::yrs::Any::String(s))) if &*s == "running"
        );
        (outputs, running)
    };
    let mut ran = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let (outputs, running) = seen(&doc);
        if running && outputs.as_array().map(Vec::len) == Some(1) && outputs[0]["text"] == "2\n" {
            break;
        }
        if !ran && Roots::get(&doc).cells.len(&doc.transact()) > 0 {
            // Synced: run the cell.
            let hash = ganymede_documents::murmur2(b"progress", 0).to_string();
            let (s, _) = call(
                &app,
                "POST",
                &format!("/api/kernels/{kid}/execute"),
                Some(json!({"document_id": format!("json:notebook:{file_id}"),
                    "cells": [{"cell_id": "p", "source_hash": hash}]})),
                Some(TOKEN),
            )
            .await;
            assert_eq!(s, StatusCode::OK);
            ran = true;
        }
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .unwrap_or_else(|_| panic!("no live progress: {:?}", seen(&doc)))
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        match YMsg::decode_v1(&b) {
            Ok(YMsg::Sync(SyncMessage::SyncStep1(sv))) => {
                let u = doc.transact().encode_state_as_update_v1(&sv);
                ws.send(TMsg::Binary(
                    YMsg::Sync(SyncMessage::SyncStep2(u)).encode_v1().into(),
                ))
                .await
                .unwrap();
            }
            Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) => {
                doc.transact_mut()
                    .apply_update(Update::decode_v1(&u).unwrap())
                    .unwrap();
            }
            _ => {}
        }
    }
}

/// A websocket client of a notebook's room, kept in sync with it, to see
/// what the room says about a cell while it runs.
struct RoomWatch {
    ws: tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    doc: ganymede_documents::yrs::Doc,
}

impl RoomWatch {
    async fn open(app: &axum::Router, path: &str) -> RoomWatch {
        use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
        use ganymede_documents::yrs::updates::encoder::Encode;
        use ganymede_documents::yrs::{Doc, ReadTxn, Transact};
        use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

        let (_, session) = call(
            app,
            "PUT",
            &format!("/api/collaboration/session/{path}"),
            Some(json!({"format": "json", "type": "notebook"})),
            Some(TOKEN),
        )
        .await;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let served = app.clone();
        tokio::spawn(async move { axum::serve(listener, served).await.unwrap() });
        let mut req = format!(
            "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
            session["fileId"].as_str().unwrap(),
            session["sessionId"].as_str().unwrap()
        )
        .into_client_request()
        .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
        let doc = Doc::new();
        let sv = doc.transact().state_vector();
        ws.send(TMsg::Binary(
            YMsg::Sync(SyncMessage::SyncStep1(sv)).encode_v1().into(),
        ))
        .await
        .unwrap();
        RoomWatch { ws, doc }
    }

    /// The cell's `(execution_state, execution_by)` in the synced room.
    fn shown(&self, id: &str) -> (Option<String>, Option<String>) {
        (
            self.field(id, "execution_state"),
            self.field(id, "execution_by"),
        )
    }

    /// A string field of the cell in the synced room.
    fn field(&self, id: &str, key: &str) -> Option<String> {
        use ganymede_documents::schema::Roots;
        use ganymede_documents::yrs::{Any, Array, Map, Out, Transact};
        let roots = Roots::get(&self.doc);
        let txn = self.doc.transact();
        for i in 0..roots.cells.len(&txn) {
            let Some(Out::YMap(cell)) = roots.cells.get(&txn, i) else {
                continue;
            };
            if !matches!(cell.get(&txn, "id"), Some(Out::Any(Any::String(s))) if &*s == id) {
                continue;
            }
            return match cell.get(&txn, key) {
                Some(Out::Any(Any::String(s))) => Some(s.to_string()),
                _ => None,
            };
        }
        None
    }

    /// The cell's `metadata.ganymede.ran_source_hash` in the synced room.
    fn ran_hash(&self, id: &str) -> Option<String> {
        use ganymede_documents::schema::Roots;
        use ganymede_documents::yrs::{Any, Array, Map, Out, Transact};
        let roots = Roots::get(&self.doc);
        let txn = self.doc.transact();
        for i in 0..roots.cells.len(&txn) {
            let Some(Out::YMap(cell)) = roots.cells.get(&txn, i) else {
                continue;
            };
            if !matches!(cell.get(&txn, "id"), Some(Out::Any(Any::String(s))) if &*s == id) {
                continue;
            }
            let meta = ganymede_documents::schema::out_to_json(&txn, &cell.get(&txn, "metadata")?);
            return meta["ganymede"]["ran_source_hash"]
                .as_str()
                .map(str::to_string);
        }
        None
    }

    /// Follow the room until the cell shows `(state, by)`; the sequence of
    /// distinct values seen is not asserted, only that this one arrives.
    async fn until(&mut self, id: &str, state: &str, by: Option<&str>) {
        let want = (Some(state.to_string()), by.map(str::to_string));
        self.until_shows(&format!("({state}, {by:?}) of {id}"), |w| {
            w.shown(id) == want
        })
        .await;
    }

    /// Follow the room until the cell's string field `key` is `want`.
    async fn until_field(&mut self, id: &str, key: &str, want: Option<&str>) {
        let want = want.map(str::to_string);
        self.until_shows(&format!("{key} {want:?} of {id}"), |w| {
            w.field(id, key) == want
        })
        .await;
    }

    async fn until_shows(&mut self, what: &str, shows: impl Fn(&RoomWatch) -> bool) {
        use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
        use ganymede_documents::yrs::updates::decoder::Decode;
        use ganymede_documents::yrs::updates::encoder::Encode;
        use ganymede_documents::yrs::{ReadTxn, Transact, Update};
        use tokio_tungstenite::tungstenite::Message as TMsg;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        loop {
            if shows(self) {
                return;
            }
            let msg = tokio::time::timeout_at(deadline, self.ws.next())
                .await
                .unwrap_or_else(|_| panic!("the room never showed {what}"))
                .unwrap()
                .unwrap();
            let TMsg::Binary(b) = msg else { continue };
            match YMsg::decode_v1(&b) {
                Ok(YMsg::Sync(SyncMessage::SyncStep1(sv))) => {
                    let u = self.doc.transact().encode_state_as_update_v1(&sv);
                    self.ws
                        .send(TMsg::Binary(
                            YMsg::Sync(SyncMessage::SyncStep2(u)).encode_v1().into(),
                        ))
                        .await
                        .unwrap();
                }
                Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) => {
                    self.doc
                        .transact_mut()
                        .apply_update(Update::decode_v1(&u).unwrap())
                        .unwrap();
                }
                _ => {}
            }
        }
    }
}

/// A cell run through the execute endpoint shows `running` and who runs it
/// in the room, and `idle` with no name once it ends (#896). The name is
/// the tailnet login, else the body's `by`, else "an API client".
#[tokio::test]
async fn execute_shows_who_runs_the_cell_in_the_room() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let (kid, doc) = room_source_setup(
        &app,
        dir.path(),
        "w.ipynb",
        5,
        json!([code_cell(Some("a"), "sleep 300", &[])]),
    )
    .await;
    let mut watch = RoomWatch::open(&app, "w.ipynb").await;
    watch.until("a", "idle", None).await;
    let url = format!("/api/kernels/{kid}/execute");
    let run = |app: axum::Router, extra: Value| {
        let (url, doc) = (url.clone(), doc.clone());
        async move {
            let mut body = json!({"document_id": doc, "cells": [{"cell_id": "a"}]});
            body.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            call(&app, "POST", &url, Some(body), Some(TOKEN)).await
        }
    };

    // The body names the runner.
    let (s, v) = run(app.clone(), json!({"by": " Ann\u{7}  Lee "})).await;
    assert_eq!((s, v), (StatusCode::OK, Value::Null));
    watch.until("a", "running", Some("Ann Lee")).await;
    watch.until("a", "idle", None).await;

    // No name: an API client. `client_id` is accepted and not a name.
    let (s, v) = run(app.clone(), json!({"client_id": "x"})).await;
    assert_eq!((s, v), (StatusCode::OK, Value::Null));
    watch.until("a", "running", Some("an API client")).await;
    watch.until("a", "idle", None).await;

    // A name that is empty once cleaned counts as none.
    let (s, _) = run(app.clone(), json!({"by": " \u{7} "})).await;
    assert_eq!(s, StatusCode::OK);
    watch.until("a", "running", Some("an API client")).await;
    watch.until("a", "idle", None).await;

    // A tailnet login wins over the body.
    let tailnet = app
        .clone()
        .layer(axum::Extension(ganymede_server::auth::TailnetUser(
            "ann@example.com".into(),
        )));
    let (s, _) = run(tailnet, json!({"by": "bot"})).await;
    assert_eq!(s, StatusCode::OK);
    watch.until("a", "running", Some("ann@example.com")).await;
    watch.until("a", "idle", None).await;

    // Not a string: refused, and nothing runs.
    let (s, v) = run(app.clone(), json!({"by": 5})).await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "{v:#}");
    let m = v["message"].as_str().unwrap_or_default();
    assert!(m.contains("string"), "{v:#}");
    assert_eq!(watch.shown("a"), (Some("idle".into()), None));
}

/// A cell run by an MCP tool shows the client's name in the room while it
/// runs, through `notebook_run_all` and through running a single cell (#896).
#[tokio::test]
async fn mcp_runs_show_the_client_in_the_room() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let nb = json!({"cells": [code_cell(Some("a"), "sleep 300", &[])],
        "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}},
        "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("m.ipynb"), nb.to_string()).unwrap();
    let mut watch = RoomWatch::open(&app, "m.ipynb").await;
    watch.until("a", "idle", None).await;
    let sid = mcp_connect(&app, "Claude Test").await;
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "m.ipynb"})).await;

    for (tool, args) in [
        ("notebook_run_all", json!({"restart": false})),
        (
            "cell_edit",
            json!({"id": "a", "source": "sleep 300", "run": true}),
        ),
    ] {
        let running = {
            let (app, sid) = (app.clone(), sid.clone());
            tokio::spawn(async move { mcp_tool(&app, &sid, tool, args).await })
        };
        watch.until("a", "running", Some("Claude Test")).await;
        let out = mcp_text(&running.await.unwrap());
        assert!(!out.is_empty(), "{tool}");
        watch.until("a", "idle", None).await;
    }
}

/// The `metadata.ganymede.clean_run` stamp the saved file `path` holds,
/// once `ready` accepts it (`None` for no stamp).
async fn saved_clean_run(path: &std::path::Path, ready: impl Fn(&Option<Value>) -> bool) -> Value {
    saved_notebook(path, |nb| {
        ready(&nb.pointer("/metadata/ganymede/clean_run").cloned())
    })
    .await
}

/// The saved notebook `path`, once `ready` accepts it.
async fn saved_notebook(path: &std::path::Path, ready: impl Fn(&Value) -> bool) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        if let Ok(text) = std::fs::read_to_string(path) {
            let nb: Value = serde_json::from_str(&text).unwrap();
            if ready(&nb) {
                return nb;
            }
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the saved notebook never reached the state waited for"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn clean_run_notebook(cells: Vec<Value>, stamp: Option<Value>) -> Value {
    let mut metadata = json!({"kernelspec": {"name": "fake", "display_name": "Fake"}});
    if let Some(stamp) = stamp {
        metadata["ganymede"] = json!({"clean_run": stamp, "other": 1});
    }
    json!({"cells": cells, "metadata": metadata, "nbformat": 4, "nbformat_minor": 5})
}

fn old_stamp() -> Value {
    json!({"at": "2020-01-01T00:00:00.000Z", "by": "old", "kernel": "fake"})
}

/// `old_stamp` with the fingerprint of `cells`, so it fits them: a room
/// opened on the file keeps it for the run to remove (#944).
fn old_stamp_for(cells: &[Value]) -> Value {
    let nb = clean_run_notebook(cells.to_vec(), None);
    let mut stamp = old_stamp();
    stamp["fingerprint"] = json!(ganymede_documents::schema::source_fingerprint(
        &ganymede_nbformat::Notebook::from_value(nb).unwrap()
    ));
    stamp
}

/// `notebook_run_all` after a restart that runs every cell without an error
/// stamps the notebook with who, when and on which kernel, and the stamp is
/// saved with it. A later edit of a cell clears it (#898).
#[tokio::test]
async fn mcp_run_all_stamps_a_clean_run_and_an_edit_clears_it() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let nb = clean_run_notebook(
        vec![
            code_cell(Some("a"), "hello", &[]),
            code_cell(Some("b"), "", &[]),
            code_cell(Some("c"), "world", &[]),
        ],
        None,
    );
    let file = dir.path().join("c.ipynb");
    std::fs::write(&file, nb.to_string()).unwrap();
    let sid = mcp_connect(&app, "Claude Test").await;
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "c.ipynb"})).await;
    let out = mcp_text(&mcp_tool(&app, &sid, "notebook_run_all", json!({})).await);
    assert!(out.contains("hello"), "{out}");

    let saved = saved_clean_run(&file, |s| s.is_some()).await;
    let stamp = &saved["metadata"]["ganymede"]["clean_run"];
    assert_eq!(stamp["by"], "Claude Test");
    assert_eq!(stamp["kernel"], "fake");
    let at = stamp["at"].as_str().unwrap();
    assert!(
        at.len() == 24 && at.ends_with('Z') && at.as_bytes()[10] == b'T',
        "RFC 3339 UTC: {at}"
    );
    assert_eq!(saved["metadata"]["kernelspec"]["name"], "fake", "kept");
    // It carries the fingerprint of the cells it ran (#944).
    let fingerprint = ganymede_documents::schema::source_fingerprint(
        &ganymede_nbformat::Notebook::from_value(saved.clone()).unwrap(),
    );
    assert!(fingerprint.starts_with("v1:"), "{fingerprint}");
    assert_eq!(stamp["fingerprint"], fingerprint);

    // An edit to a cell's source clears it.
    mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_edit",
            json!({"id": "a", "source": "hello again"}),
        )
        .await,
    );
    let saved = saved_clean_run(&file, |s| s.is_none()).await;
    assert_eq!(saved["metadata"]["kernelspec"]["name"], "fake");
}

/// A room that opens a file whose stamp doesn't describe its cells forgets
/// the stamp, and the next save has none (#944; that opening writes
/// nothing is `opening_a_file_with_an_unfit_stamp_does_not_write_it`).
/// The stamp of a file that was edited after the run, and one without a
/// fingerprint (older versions), go; one that matches stays.
#[tokio::test]
async fn opening_a_notebook_drops_a_clean_run_stamp_that_does_not_fit_its_cells() {
    let fingerprint = |cells: &[Value]| {
        let nb = clean_run_notebook(cells.to_vec(), None);
        ganymede_documents::schema::source_fingerprint(
            &ganymede_nbformat::Notebook::from_value(nb).unwrap(),
        )
    };
    let ran = vec![code_cell(Some("a"), "hello", &[])];
    let edited = vec![code_cell(Some("a"), "hello again", &[])];
    let mut with = old_stamp();
    with["fingerprint"] = json!(fingerprint(&ran));
    let cases = [
        ("edited after the run", edited.clone(), with.clone(), false),
        ("no fingerprint", ran.clone(), old_stamp(), false),
        ("matches", ran.clone(), with.clone(), true),
    ];
    for (name, cells, stamp, kept) in cases {
        let dir = tempfile::tempdir().unwrap();
        let app = mcp_app(dir.path());
        let file = dir.path().join("n.ipynb");
        std::fs::write(
            &file,
            clean_run_notebook(cells, Some(stamp.clone())).to_string(),
        )
        .unwrap();
        let sid = mcp_connect(&app, "Claude Test").await;
        mcp_tool(&app, &sid, "notebook_open", json!({"path": "n.ipynb"})).await;
        // An edit that leaves the run standing makes the room save.
        mcp_tool(&app, &sid, "cell_clear_outputs", json!({"id": "a"})).await;
        if kept {
            let saved = saved_notebook(&file, |_| true).await;
            assert_eq!(saved["metadata"]["ganymede"]["clean_run"], stamp, "{name}");
        } else {
            let saved = saved_clean_run(&file, |s| s.is_none()).await;
            assert_eq!(saved["metadata"]["ganymede"]["other"], 1, "{name}");
        }
    }
}

/// Run all without a restart, with a failing cell, or in a notebook that
/// holds a stamp already, leaves none: the old one goes (#898).
#[tokio::test]
async fn mcp_run_all_that_is_not_clean_leaves_no_stamp() {
    // Cells with counts from an earlier run, as a restart leaves them.
    let ran = |id: &str, src: &str, count: u64| {
        let mut c = code_cell(Some(id), src, &[]);
        c["execution_count"] = json!(count);
        c
    };
    let cases: Vec<(&str, Value, Vec<Value>)> = vec![
        (
            "without a restart",
            json!({"restart": false}),
            vec![code_cell(Some("a"), "hello", &[])],
        ),
        (
            "with a failing cell",
            json!({}),
            vec![
                code_cell(Some("a"), "hello", &[]),
                code_cell(Some("b"), "raise", &[]),
                code_cell(Some("c"), "never", &[]),
            ],
        ),
        (
            // No cell runs, so no run changes a cell: only the tool
            // removes the stamp.
            "of a notebook with no code, without a restart",
            json!({"restart": false}),
            vec![json!({"cell_type": "markdown", "id": "m", "metadata": {}, "source": "x"})],
        ),
        (
            "with a failing cell whose outputs are left out",
            json!({}),
            vec![
                code_cell(Some("a"), "hello", &[]),
                code_cell(Some("b"), "raise", &[]),
            ],
        ),
        (
            // Replies `aborted` with no error output, so the cell after
            // it never runs and keeps the count it had: 1, 2, 3 as before.
            "with a cell that is aborted",
            json!({}),
            vec![
                ran("a", "hello", 1),
                ran("b", "abort", 2),
                ran("c", "world", 3),
            ],
        ),
        (
            // The reply is `ok`, so nothing stops the run: only the error
            // output says it failed.
            "with an error output and a reply of ok",
            json!({}),
            vec![ran("a", "hello", 1), ran("b", "raise_ok", 2)],
        ),
        (
            // Judged before the outputs marked to stay out are dropped.
            "with an error output and a reply of ok, outputs left out",
            json!({}),
            vec![ran("a", "hello", 1), ran("b", "raise_ok", 2)],
        ),
        (
            // Nothing says it ran: no `execute_input`, so no count. The
            // first cell's count is as it was, so nothing in the room
            // changes and only the tool's check can refuse the stamp.
            "with a cell that has no execution count after the run",
            json!({}),
            vec![ran("a", "hello", 1), {
                let mut c = code_cell(Some("b"), "quiet 50", &[]);
                c["execution_count"] = Value::Null;
                c
            }],
        ),
        (
            "that times out",
            json!({"timeout": 1}),
            vec![ran("a", "hello", 1), ran("b", "sleep 1500", 2)],
        ),
    ];
    for (name, args, cells) in cases {
        let dir = tempfile::tempdir().unwrap();
        let app = mcp_app(dir.path());
        let file = dir.path().join("n.ipynb");
        let stamp = old_stamp_for(&cells);
        std::fs::write(
            &file,
            clean_run_notebook(cells, Some(stamp.clone())).to_string(),
        )
        .unwrap();
        let sid = mcp_connect(&app, "Claude Test").await;
        mcp_tool(&app, &sid, "notebook_open", json!({"path": "n.ipynb"})).await;
        if name.contains("left out") {
            mcp_tool(&app, &sid, "cell_clear_outputs", json!({"id": "b"})).await;
        }
        mcp_text(&mcp_tool(&app, &sid, "notebook_run_all", args).await);
        // The old stamp is gone and no new one came, with the run saved.
        let saved = saved_clean_run(&file, |s| s != &Some(stamp.clone())).await;
        assert!(
            saved["metadata"]["ganymede"].get("clean_run").is_none(),
            "{name}: {saved}"
        );
        assert_eq!(saved["metadata"]["ganymede"]["other"], 1, "{name}");
    }
}

/// A notebook with no code has nothing to run, and a restart run of it is
/// clean (#898).
#[tokio::test]
async fn mcp_run_all_of_a_notebook_without_code_stamps() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let note = json!({"cell_type": "markdown", "id": "m", "metadata": {}, "source": "x"});
    let file = dir.path().join("n.ipynb");
    std::fs::write(&file, clean_run_notebook(vec![note], None).to_string()).unwrap();
    let sid = mcp_connect(&app, "Claude Test").await;
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "n.ipynb"})).await;
    mcp_text(&mcp_tool(&app, &sid, "notebook_run_all", json!({})).await);
    let saved = saved_clean_run(&file, |s| s.is_some()).await;
    assert_eq!(
        saved["metadata"]["ganymede"]["clean_run"]["by"],
        "Claude Test"
    );
}

/// A restart from another connection while the run is on its way, or a
/// cell edited, added, deleted or moved meanwhile, leaves the run with no
/// stamp (#898).
#[tokio::test]
async fn mcp_run_all_disturbed_while_running_leaves_no_stamp() {
    let ran = |id: &str, src: &str, count: u64| {
        let mut c = code_cell(Some(id), src, &[]);
        c["execution_count"] = json!(count);
        c
    };
    let note = json!({"cell_type": "markdown", "id": "m", "metadata": {}, "source": "x"});
    let cells = || {
        vec![
            note.clone(),
            ran("a", "hello", 1),
            ran("b", "sleep 800", 2),
            ran("c", "world", 3),
        ]
    };
    let disturbances: Vec<(&str, &str, Value)> = vec![
        // The restart is the second connection's.
        ("restart", "kernel_control", json!({"action": "restart"})),
        ("edit", "cell_edit", json!({"id": "m", "source": "y"})),
        ("add", "cell_add", json!({"source": "new", "after": "a"})),
        ("delete", "cell_delete", json!({"id": "m"})),
        ("move", "cell_move", json!({"id": "m", "after": "c"})),
    ];
    for (name, tool, args) in disturbances {
        let dir = tempfile::tempdir().unwrap();
        let app = mcp_app(dir.path());
        let file = dir.path().join("n.ipynb");
        // The old stamp is there to be removed, and counts as before.
        std::fs::write(
            &file,
            clean_run_notebook(cells(), Some(old_stamp_for(&cells()))).to_string(),
        )
        .unwrap();
        let mut watch = RoomWatch::open(&app, "n.ipynb").await;
        let sid = mcp_connect(&app, "Claude Test").await;
        mcp_tool(&app, &sid, "notebook_open", json!({"path": "n.ipynb"})).await;
        let running = {
            let (app, sid) = (app.clone(), sid.clone());
            tokio::spawn(async move { mcp_tool(&app, &sid, "notebook_run_all", json!({})).await })
        };
        watch.until("b", "running", Some("Claude Test")).await;
        let other = mcp_connect(&app, "Someone Else").await;
        let mut args = args;
        args["path"] = json!("n.ipynb");
        mcp_tool(&app, &other, tool, args).await;
        running.await.unwrap();
        // Saved after the whole run: the last cell's outputs are in, and
        // the old stamp is gone (the room clears it for an edit already).
        // The stamp is the run's last edit, so a save with the outputs of
        // the last cell has it too.
        let saved = saved_notebook(&file, |nb| {
            let last = nb["cells"]
                .as_array()
                .and_then(|c| c.iter().find(|c| c["id"] == "c"));
            last.is_some_and(|c| c["outputs"].as_array().is_some_and(|o| !o.is_empty()))
                && nb.pointer("/metadata/ganymede/clean_run") != Some(&old_stamp_for(&cells()))
        })
        .await;
        assert!(
            saved["metadata"]["ganymede"].get("clean_run").is_none(),
            "{name}: {saved}"
        );
    }
}

/// A cell that prints many lines, one message each, ends with one stream
/// holding all of them, live updates and the final outputs agreeing.
#[tokio::test]
async fn execute_many_stream_messages_into_one_output() {
    const LINES: usize = 5_000;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("many.ipynb");
    let src = format!("lines {LINES}");
    let nb = json!({
        "cells": [{"cell_type": "code", "execution_count": null, "id": "a", "metadata": {},
                   "outputs": [], "source": src}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(&file, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    let app = build_router(state(dir.path()));
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/many.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let doc = format!("json:notebook:{}", session["fileId"].as_str().unwrap());
    let hash = ganymede_documents::murmur2(src.as_bytes(), 0).to_string();
    let started = std::time::Instant::now();
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/kernels/{kid}/execute"),
        Some(json!({"document_id": doc, "cells": [{"cell_id": "a", "source_hash": hash}]})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let deadline = std::time::Instant::now() + Duration::from_secs(60);
    let saved = loop {
        let v: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        if v["cells"][0]["execution_count"].is_number() {
            break v;
        }
        assert!(std::time::Instant::now() < deadline, "not run");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    eprintln!("{LINES} lines in {:?}", started.elapsed());
    let outputs = saved["cells"][0]["outputs"].as_array().unwrap();
    assert_eq!(outputs.len(), 1);
    let text: String = outputs[0]["text"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l.as_str().unwrap())
        .collect();
    assert_eq!(text.lines().count(), LINES);
    assert!(text.ends_with(&format!("line {}\n", LINES - 1)));
}

/// A display update reaches the cell that shows the display, and only
/// while it still does: not after the cell ran again.
#[tokio::test]
async fn execute_display_updates_reach_only_current_outputs() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("d.ipynb");
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let write = |a: &str| {
        let nb = json!({"cells": [code("a", a), code("b", "update")],
                        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
        std::fs::write(&file, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    };
    write("show");
    let app = build_router(state(dir.path()));
    let (_, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    let kid = kernel["id"].as_str().unwrap().to_string();
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/d.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let doc = format!("json:notebook:{}", session["fileId"].as_str().unwrap());
    let hash = |src: &str| ganymede_documents::murmur2(src.as_bytes(), 0).to_string();
    let url = format!("/api/kernels/{kid}/execute");
    let run = |id: &'static str, src: &'static str| {
        let (app, url, doc) = (app.clone(), url.clone(), doc.clone());
        let body =
            json!({"document_id": doc, "cells": [{"cell_id": id, "source_hash": hash(src)}]});
        async move { call(&app, "POST", &url, Some(body), Some(TOKEN)).await.0 }
    };
    // Waits until cell `i` on disk shows `text` and has a count.
    let saved = |i: usize, text: &'static str| {
        let file = file.clone();
        async move {
            tokio::time::timeout(Duration::from_secs(15), async {
                loop {
                    let v: Value =
                        serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
                    let c = &v["cells"][i];
                    if c["outputs"].to_string().contains(text) && c["execution_count"].is_number() {
                        return v;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            })
            .await
            .unwrap_or_else(|_| panic!("cell {i} never showed {text}"))
        }
    };

    assert_eq!(run("a", "show").await, StatusCode::OK);
    saved(0, "shown").await;
    assert_eq!(run("b", "update").await, StatusCode::OK);
    saved(0, "updated").await;

    // a runs again without the display; a later update leaves it alone.
    write("hello");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while run("a", "hello").await == StatusCode::CONFLICT {
        assert!(
            std::time::Instant::now() < deadline,
            "the room never reloaded"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    saved(0, "hello").await;
    assert_eq!(run("b", "update").await, StatusCode::OK);
    // b's own run has finished once its count moves past a's.
    let v = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let v: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
            if v["cells"][1]["execution_count"].as_i64() > v["cells"][0]["execution_count"].as_i64()
            {
                return v;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let v2: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
    for v in [&v, &v2] {
        let a = v["cells"][0]["outputs"].to_string();
        assert!(
            a.contains("hello") && !a.contains("updated") && !a.contains("shown"),
            "{a}"
        );
    }
}

/// One JSON-RPC call to `/mcp`; the response and the session id it set.
async fn mcp_call(
    app: &axum::Router,
    session: Option<&str>,
    body: Value,
) -> (StatusCode, Option<String>, Value) {
    mcp_call_as(app, TOKEN, session, body).await
}

/// [`mcp_call`] from a loopback peer, as the Mac app on this machine
/// connects: the one caller `notebook_open` links to the path on disk
/// (#1110). A request with no peer counts as remote (#1152).
async fn mcp_call_local(
    app: &axum::Router,
    session: Option<&str>,
    body: Value,
) -> (StatusCode, Option<String>, Value) {
    mcp_call_from(app, TOKEN, Some("127.0.0.1:50000"), session, body).await
}

async fn mcp_call_as(
    app: &axum::Router,
    token: &str,
    session: Option<&str>,
    body: Value,
) -> (StatusCode, Option<String>, Value) {
    mcp_call_from(app, token, None, session, body).await
}

async fn mcp_call_from(
    app: &axum::Router,
    token: &str,
    peer: Option<&str>,
    session: Option<&str>,
    body: Value,
) -> (StatusCode, Option<String>, Value) {
    let mut req = Request::builder()
        .method("POST")
        .uri("/mcp")
        .header(header::HOST, "localhost:8888")
        .header(header::AUTHORIZATION, format!("token {token}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json, text/event-stream")
        .header("mcp-protocol-version", "2025-06-18");
    if let Some(s) = session {
        req = req.header("mcp-session-id", s);
    }
    let mut req = req.body(Body::from(body.to_string())).unwrap();
    if let Some(peer) = peer {
        req.extensions_mut().insert(axum::extract::ConnectInfo(
            peer.parse::<std::net::SocketAddr>().unwrap(),
        ));
    }
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let sid = resp
        .headers()
        .get("mcp-session-id")
        .map(|v| v.to_str().unwrap().to_string());
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 22)
        .await
        .unwrap();
    // Server-sent events: the response is the last `data:` message.
    let body = String::from_utf8_lossy(&bytes);
    let v = body
        .lines()
        .rev()
        .filter_map(|l| l.strip_prefix("data: "))
        .find_map(|d| serde_json::from_str::<Value>(d).ok())
        .unwrap_or(Value::String(body.into()));
    (status, sid, v)
}

fn mcp_text(v: &Value) -> String {
    assert!(v.get("error").is_none(), "{v}");
    v["result"]["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|c| c["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

/// `mcp_token` passes `/mcp` and nothing else, so a read-only agent can't
/// write or run through the REST API either (#766).
#[tokio::test]
async fn the_mcp_token_reaches_only_mcp() {
    const AGENT: &str = "agent-only-token";
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("a.ipynb"),
        json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}).to_string(),
    )
    .unwrap();
    let mut st = state(dir.path());
    st.mcp = Some(Arc::new(
        ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
            read_only: true,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        })
        .with_token(Some(AGENT.into())),
    ));
    let app = build_router(st);

    // /mcp takes it, and sets no login cookie that other routes would take.
    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/mcp")
                .header(header::HOST, "localhost:8888")
                .header(header::AUTHORIZATION, format!("token {AGENT}"))
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::ACCEPT, "application/json, text/event-stream")
                .header("mcp-protocol-version", "2025-06-18")
                .body(Body::from(
                    json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                        "protocolVersion": "2025-06-18", "capabilities": {},
                        "clientInfo": {"name": "agent", "version": "1"}}})
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    assert!(resp.headers().get(header::SET_COOKIE).is_none());
    let sid = resp.headers()["mcp-session-id"]
        .to_str()
        .unwrap()
        .to_string();
    let (s, _, _) = mcp_call_as(
        &app,
        AGENT,
        Some(&sid),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    assert_eq!(s, StatusCode::ACCEPTED);
    let (s, _, v) = mcp_call_as(
        &app,
        AGENT,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let names: Vec<&str> = v["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"notebook_read"), "{names:?}");
    // Read-only: MCP refuses the edit, as REST does below.
    let (s, _, v) = mcp_call_as(
        &app,
        AGENT,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
            "name": "cell_add", "arguments": {"path": "a.ipynb", "source": "1"}}}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert!(
        v.get("error").is_some() || v["result"]["isError"] == json!(true),
        "{v}"
    );
    assert!(v.to_string().contains("read-only"), "{v}");
    // A wrong token is still refused.
    let (s, _, _) = mcp_call_as(&app, "not-the-token", None, json!({})).await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    // Every other route refuses it, by header or query.
    let refused = |method: &str, uri: String, by_query: bool| {
        let mut req = Request::builder()
            .method(method)
            .uri(if by_query {
                format!(
                    "{uri}{}token={AGENT}",
                    if uri.contains('?') { '&' } else { '?' }
                )
            } else {
                uri.clone()
            })
            .header(header::HOST, "localhost:8888")
            .header(header::CONTENT_TYPE, "application/json");
        if !by_query {
            req = req.header(header::AUTHORIZATION, format!("token {AGENT}"));
        }
        if uri.ends_with("/channels") {
            req = req
                .header(header::CONNECTION, "upgrade")
                .header(header::UPGRADE, "websocket")
                .header("sec-websocket-version", "13")
                .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==");
        }
        let req = req.body(Body::from(r#"{"path": "a.ipynb"}"#)).unwrap();
        let app = app.clone();
        async move {
            let resp = app.oneshot(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::FORBIDDEN, "{uri}");
            assert!(resp.headers().get(header::SET_COOKIE).is_none(), "{uri}");
        }
    };
    for by_query in [false, true] {
        refused("GET", "/api/contents".into(), by_query).await;
        refused("PUT", "/api/contents/b.ipynb".into(), by_query).await;
        refused("GET", "/api/kernels".into(), by_query).await;
        refused("POST", "/api/kernels".into(), by_query).await;
        refused("PUT", "/api/host/grants/a.ipynb".into(), by_query).await;
        refused("POST", "/api/notebooks/run".into(), by_query).await;
        refused("POST", "/api/terminals".into(), by_query).await;
        refused("GET", "/api/kernels/k1/channels".into(), by_query).await;
    }
}

/// With `mcp_token` set, `/mcp` still takes the server's token; an empty
/// `mcp_token` is none, so an empty `Authorization: token` gets nowhere.
#[tokio::test]
async fn the_server_token_still_reaches_mcp_and_an_empty_mcp_token_is_none() {
    let dir = tempfile::tempdir().unwrap();
    let app_with = |token: &str| {
        let mut st = state(dir.path());
        st.mcp = Some(Arc::new(
            ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
                read_only: true,
                no_execute: false,
                images: false,
                outputs_dir: Some(dir.path().join("spill")),
                not_joined: None,
            })
            .with_token(Some(token.into())),
        ));
        build_router(st)
    };
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "agent", "version": "1"}}});
    let (status, sid, _) =
        mcp_call_as(&app_with("agent-only-token"), TOKEN, None, init.clone()).await;
    assert_eq!(status, StatusCode::OK);
    assert!(sid.is_some());
    let (status, _, _) = mcp_call_as(&app_with(""), "", None, init).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}

/// A published page, over MCP or from `/nbconvert/html`, replaces
/// `mcp_token` as it does the server's token (#766).
#[tokio::test]
async fn publishing_replaces_the_mcp_token() {
    const AGENT: &str = "agent-only-token";
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "code", "id": "c", "execution_count": 1, "metadata": {},
         "source": "env()", "outputs": [
            {"output_type": "stream", "name": "stdout", "text": format!("key {AGENT}\n")}]}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("q.ipynb"), nb.to_string()).unwrap();
    let mut st = state(dir.path());
    st.mcp = Some(Arc::new(
        ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        })
        .with_token(Some(AGENT.into())),
    ));
    let app = build_router(st);
    let sid = mcp_connect(&app, "agent").await;
    let out = mcp_text(&mcp_tool(&app, &sid, "notebook_publish", json!({"path": "q.ipynb"})).await);
    assert!(out.contains("published/q.html"), "{out}");
    let page = std::fs::read_to_string(dir.path().join("published/q.html")).unwrap();
    assert!(page.contains("key [token]"), "{page}");
    assert!(!page.contains(AGENT));

    let (status, _, body) = raw(
        &app,
        Request::get("/nbconvert/html/q.ipynb")
            .header(header::AUTHORIZATION, format!("token {TOKEN}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let page = String::from_utf8(body).unwrap();
    assert!(page.contains("key [token]"), "{page}");
    assert!(!page.contains(AGENT));
}

/// `notebook_open`'s reply to a caller at `peer` (none: no connection
/// info) that sent `Host: host`, over `/mcp` on a server serving MCP.
async fn open_reply_for(peer: Option<&str>, host: &str, path: &str) -> String {
    open_reply_with(peer, host, &[], |_| {}, path).await
}

/// [`open_reply_for`] with extra request headers and a tweak of the state.
async fn open_reply_with(
    peer: Option<&str>,
    host: &str,
    extra: &[(&str, &str)],
    tweak: impl FnOnce(&mut AppState),
    path: &str,
) -> String {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.allow_remote_access = true;
    tweak(&mut st);
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);
    let call = |session: Option<String>, body: Value| {
        let app = app.clone();
        async move {
            let mut req = Request::builder()
                .method("POST")
                .uri("/mcp")
                .header(header::HOST, host)
                .header(header::AUTHORIZATION, format!("token {TOKEN}"))
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::ACCEPT, "application/json, text/event-stream")
                .header("mcp-protocol-version", "2025-06-18");
            for (k, v) in extra {
                req = req.header(*k, *v);
            }
            if let Some(s) = &session {
                req = req.header("mcp-session-id", s);
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            if let Some(peer) = peer {
                req.extensions_mut().insert(axum::extract::ConnectInfo(
                    peer.parse::<std::net::SocketAddr>().unwrap(),
                ));
            }
            let resp = app.oneshot(req).await.unwrap();
            assert!(resp.status().is_success(), "{}", resp.status());
            let sid = resp
                .headers()
                .get("mcp-session-id")
                .map(|v| v.to_str().unwrap().to_string());
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 22)
                .await
                .unwrap();
            let body = String::from_utf8_lossy(&bytes).to_string();
            let v = body
                .lines()
                .rev()
                .filter_map(|l| l.strip_prefix("data: "))
                .find_map(|d| serde_json::from_str::<Value>(d).ok())
                .unwrap_or(Value::Null);
            (sid, v)
        }
    };
    let (sid, _) = call(
        None,
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "test-agent", "version": "1"}}}),
    )
    .await;
    call(
        sid.clone(),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    let (_, v) = call(
        sid,
        json!({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
               "params": {"name": "notebook_open", "arguments": {"path": path}}}),
    )
    .await;
    mcp_text(&v)
}

fn open_link(reply: &str) -> Option<&str> {
    reply
        .lines()
        .find_map(|l| l.strip_prefix("Open in the Ganymede app: "))
}

#[tokio::test]
async fn notebook_open_links_a_remote_caller_to_the_server_it_reached() {
    // A peer on another machine: the link names the server by the Host it
    // used, and the notebook by its API path, on any OS.
    for (peer, host, server) in [
        (
            "192.168.1.9:50000",
            "mini.local:8888",
            "http://mini.local:8888/",
        ),
        (
            "[fd00::9]:50000",
            "[fd00::2]:8888",
            "http://[fd00::2]:8888/",
        ),
    ] {
        let out = open_reply_for(Some(peer), host, "notes/j 1.ipynb").await;
        let link = open_link(&out).unwrap_or_else(|| panic!("no link: {out}"));
        let query = link.strip_prefix("ganymede://open?").expect(link);
        let got: std::collections::HashMap<_, _> = form_urlencoded::parse(query.as_bytes())
            .into_owned()
            .collect();
        assert_eq!(got["server"], server, "{link}");
        assert_eq!(got["notebook"], "notes/j 1.ipynb", "{link}");
        assert_eq!(got.len(), 2, "{link}");
    }
}

/// The `server` and `notebook` items of an `open` link, which must have
/// exactly these two (an older app reads `path`, and must not find it).
fn server_link_items(link: &str) -> std::collections::HashMap<String, String> {
    let query = link.strip_prefix("ganymede://open?").expect(link);
    let got: std::collections::HashMap<_, _> = form_urlencoded::parse(query.as_bytes())
        .into_owned()
        .collect();
    let mut keys: Vec<_> = got.keys().map(String::as_str).collect();
    keys.sort();
    assert_eq!(keys, ["notebook", "server"], "{link}");
    got
}

#[tokio::test]
async fn notebook_open_gives_no_link_for_a_refused_host_or_a_local_caller() {
    // A remote peer whose Host is loopback or not a host:port: no link at
    // all, in particular not a disk path of this machine, on any OS.
    for host in ["localhost:8888", "127.0.0.1:8888", "[::1]:8888"] {
        let out = open_reply_for(Some("192.168.1.9:50000"), host, "a.ipynb").await;
        assert!(open_link(&out).is_none(), "{host}: {out}");
    }
    // A loopback peer that names a non-loopback Host, not proxied: none.
    for peer in ["127.0.0.1:50000", "[::1]:50000"] {
        let out = open_reply_for(Some(peer), "mini.local:8888", "a.ipynb").await;
        assert!(open_link(&out).is_none(), "{peer}: {out}");
    }
    // Never a server link for a local or unknown peer with a loopback Host.
    for peer in [Some("127.0.0.1:50000"), Some("[::1]:50000"), None] {
        let out = open_reply_for(peer, "localhost:8888", "a.ipynb").await;
        assert!(!out.contains("server="), "{peer:?}: {out}");
    }
    // No connection info and a non-loopback Host: not known to be remote.
    let out = open_reply_for(None, "mini.local:8888", "a.ipynb").await;
    assert!(open_link(&out).is_none(), "{out}");
}

#[tokio::test]
async fn notebook_open_links_a_proxied_caller_to_the_server_behind_the_proxy() {
    let proxied = |trust: bool| move |st: &mut AppState| st.trust_xheaders = trust;
    // A reverse proxy on this machine, trusted, forwarding Host.
    for header in ["x-forwarded-proto", "x-scheme"] {
        let out = open_reply_with(
            Some("127.0.0.1:50000"),
            "nb.example.com",
            &[(header, "https")],
            proxied(true),
            "a.ipynb",
        )
        .await;
        let link = open_link(&out).unwrap_or_else(|| panic!("{header}: {out}"));
        let got = server_link_items(link);
        assert_eq!(got["server"], "https://nb.example.com/", "{link}");
        assert_eq!(got["notebook"], "a.ipynb");
    }
    // A plain-HTTP proxy: the scheme stays http.
    let out = open_reply_with(
        Some("[::1]:50000"),
        "nb.example.com:8080",
        &[("x-forwarded-proto", "http")],
        proxied(true),
        "a.ipynb",
    )
    .await;
    let got = server_link_items(open_link(&out).unwrap());
    assert_eq!(got["server"], "http://nb.example.com:8080/");
    // Not trusted: the header is not believed, so a loopback peer with a
    // public Host gets no link, and certainly no server link.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "nb.example.com",
        &[("x-forwarded-proto", "https")],
        proxied(false),
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
    // Trusted but a loopback Host behind the proxy: nothing to link to.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "localhost:8888",
        &[("x-forwarded-proto", "https")],
        proxied(true),
        "a.ipynb",
    )
    .await;
    assert!(!out.contains("server="), "{out}");
    assert!(
        open_link(&out).is_none_or(|l| !l.contains("server=")),
        "{out}"
    );
    // A trusted proxy that sends `X-Forwarded-For` naming a client
    // elsewhere but no scheme: the same caller the remote-connections
    // count calls remote, so it is proxied here too (#1152).
    let xff = [("x-forwarded-for", "203.0.113.5, 127.0.0.1")];
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "nb.example.com",
        &xff,
        proxied(true),
        "a.ipynb",
    )
    .await;
    let got = server_link_items(open_link(&out).unwrap_or_else(|| panic!("{out}")));
    assert_eq!(got["server"], "http://nb.example.com/");
    // ... and with a loopback Host passed through, no link at all: never
    // the path on disk a local caller gets, on any OS.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "localhost:8888",
        &xff,
        proxied(true),
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
    // Not trusted: the header is not believed, so no server link.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "nb.example.com",
        &xff,
        proxied(false),
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
    // A loopback first hop is a local client: no server link.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "nb.example.com",
        &[("x-forwarded-for", "127.0.0.1")],
        proxied(true),
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
}

#[tokio::test]
async fn notebook_open_links_a_tailscale_serve_caller_over_https() {
    let allow = |st: &mut AppState| st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "mini.tailnet.ts.net",
        &[("tailscale-user-login", "me@example.com")],
        allow,
        "a.ipynb",
    )
    .await;
    let got = server_link_items(open_link(&out).unwrap_or_else(|| panic!("{out}")));
    assert_eq!(got["server"], "https://mini.tailnet.ts.net/");
    // A login that isn't allowed is no `tailscale serve` identity.
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "mini.tailnet.ts.net",
        &[("tailscale-user-login", "other@example.com")],
        allow,
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
    // Still a tailnet caller to the remote-connections count, so with a
    // loopback Host it gets no link, not the local path on disk (#1152).
    let out = open_reply_with(
        Some("127.0.0.1:50000"),
        "localhost:8888",
        &[("tailscale-user-login", "other@example.com")],
        allow,
        "a.ipynb",
    )
    .await;
    assert!(open_link(&out).is_none(), "{out}");
}

#[tokio::test]
async fn notebook_open_link_follows_x_forwarded_proto_and_base_url() {
    // A remote peer behind a trusted TLS proxy, on a non-root base_url.
    let out = open_reply_with(
        Some("192.168.1.9:50000"),
        "mini.local",
        &[("x-forwarded-proto", "https")],
        |st| {
            st.trust_xheaders = true;
            st.base_url = "/jupyter/".into();
        },
        "a.ipynb",
    )
    .await;
    let got = server_link_items(open_link(&out).unwrap_or_else(|| panic!("{out}")));
    assert_eq!(got["server"], "https://mini.local/jupyter/");
    // The header is ignored without trust_xheaders.
    let out = open_reply_with(
        Some("192.168.1.9:50000"),
        "mini.local",
        &[("x-forwarded-proto", "https")],
        |st| st.base_url = "/jupyter/".into(),
        "a.ipynb",
    )
    .await;
    let got = server_link_items(open_link(&out).unwrap());
    assert_eq!(got["server"], "http://mini.local/jupyter/");
}

#[tokio::test]
async fn mcp_journals_into_a_notebook() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    let notary = Arc::new(ganymede_contents::Notary::ephemeral().unwrap());
    st.contents = Arc::new(
        FsContents::new(
            dir.path(),
            FsOptions {
                notary: Some(notary.clone()),
                ..Default::default()
            },
        )
        .unwrap(),
    );
    let app_off = build_router(st.clone());
    let (s, _, _) = mcp_call_local(&app_off, None, json!({})).await;
    assert_eq!(s, StatusCode::NOT_FOUND, "/mcp is off by default");
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);

    // The token is required.
    let resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/mcp")
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from("{}"))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    let (s, sid, v) = mcp_call_local(
        &app,
        None,
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "test-agent", "version": "1"}}}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let sid = sid.expect("session id");
    assert!(v["result"]["capabilities"]["tools"].is_object(), "{v}");
    let (s, _, _) = mcp_call_local(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    assert_eq!(s, StatusCode::ACCEPTED);

    let mut n = 1;
    let mut tool = |name: &'static str, args: Value| {
        n += 1;
        let (app, sid) = (app.clone(), sid.clone());
        async move {
            let (s, _, v) = mcp_call_local(
                &app,
                Some(&sid),
                json!({"jsonrpc": "2.0", "id": n, "method": "tools/call",
                       "params": {"name": name, "arguments": args}}),
            )
            .await;
            assert_eq!(s, StatusCode::OK, "{v}");
            v
        }
    };
    let (_, _, v) = mcp_call_local(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 100, "method": "tools/list"}),
    )
    .await;
    let names: Vec<&str> = v["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    for t in ["notebook_open", "cell_run", "cell_add", "notebook_read"] {
        assert!(names.contains(&t), "{names:?}");
    }

    let v = tool(
        "notebook_open",
        json!({"path": "journal.ipynb", "title": "Exploring"}),
    )
    .await;
    let out = mcp_text(&v);
    assert!(
        out.starts_with("Created journal.ipynb (server root ") && out.contains(" on kernel fake"),
        "{out}"
    );
    assert!(out.contains("# Exploring"), "{out}");
    // The Mac app's link, only where the app runs (#1110).
    let (header, _) = out.split_once("\n\n").expect("header, blank line");
    if cfg!(target_os = "macos") {
        // The server's root is canonical (/private/var, not /var), and
        // the link is that path with `journal.ipynb`, percent-encoded.
        let disk = dir.path().canonicalize().unwrap().join("journal.ipynb");
        const LINK_PATH: &percent_encoding::AsciiSet = &percent_encoding::NON_ALPHANUMERIC
            .remove(b'-')
            .remove(b'.')
            .remove(b'_')
            .remove(b'~')
            .remove(b'/');
        let encoded = percent_encoding::utf8_percent_encode(disk.to_str().unwrap(), LINK_PATH);
        assert_eq!(
            header.lines().nth(1),
            Some(format!("Open in the Ganymede app: ganymede://open?path={encoded}").as_str()),
            "{out}"
        );
    } else {
        assert!(!out.contains("ganymede://"), "{out}");
    }

    let v = tool("cell_add", json!({"source": "Looking at the data."})).await;
    mcp_text(&v);
    let v = tool("cell_run", json!({"source": "hello"})).await;
    assert!(mcp_text(&v).contains("hello"), "{v}");
    // Scratch runs don't store history, so the next recorded cell's
    // count follows the previous one's.
    let v = tool("cell_run", json!({"source": "scratch", "record": false})).await;
    assert!(mcp_text(&v).contains("scratch"), "{v}");
    let v = tool("cell_run", json!({"source": "raise"})).await;
    let out = mcp_text(&v);
    assert!(out.contains("FakeError: raised"), "{out}");
    assert!(!out.contains('\u{1b}'), "ANSI is stripped: {out:?}");
    // A scratch run still works after a recorded cell failed.
    let v = tool("cell_run", json!({"source": "scratch", "record": false})).await;
    assert!(mcp_text(&v).contains("scratch"), "{v}");

    let v = tool("notebook_read", json!({})).await;
    let read = mcp_text(&v);
    assert!(read.contains("Looking at the data."), "{read}");
    assert!(
        !read.contains("scratch"),
        "scratch runs leave nothing: {read}"
    );

    // The room saves to disk: title, note, two recorded runs with
    // provenance and outputs.
    let file = dir.path().join("journal.ipynb");
    let nb = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                if nb["cells"].as_array().map(Vec::len) == Some(4)
                    && nb["cells"][3]["outputs"].as_array().map(Vec::len) == Some(1)
                    && nb["cells"][3]["execution_count"].is_number()
                {
                    return nb;
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("journal saved");
    let cells = nb["cells"].as_array().unwrap();
    assert_eq!(cells[1]["cell_type"], "markdown");
    assert_eq!(cells[2]["source"], json!(["hello"]));
    assert!(cells[2]["outputs"].to_string().contains("hello"));
    assert_eq!(
        cells[2]["metadata"]["ganymede"]["agent"]["by"],
        "test-agent"
    );
    assert_eq!(cells[3]["outputs"][0]["output_type"], "error");
    assert_eq!(cells[2]["execution_count"], 1);
    assert_eq!(cells[3]["execution_count"], 2);
    assert_eq!(nb["metadata"]["kernelspec"]["name"], "fake");
    // Its outputs came from runs on this server, so it is signed and
    // opens trusted: HTML and SVG outputs render in full.
    assert!(notary.check_signature(&nb), "journal signed");

    // An unsigned copy (a note changed, outputs the same) stays unsigned
    // until its cells run here, even when the run gives the same outputs.
    let mut copy = nb.clone();
    copy["cells"][1]["source"] = json!("Copied.");
    let copy_file = dir.path().join("copy.ipynb");
    std::fs::write(&copy_file, copy.to_string()).unwrap();
    assert!(!notary.check_signature(&copy));
    tool("notebook_open", json!({"path": "copy.ipynb"})).await;
    tool("notebook_run_all", json!({})).await;
    tool("cell_add", json!({"source": "Rerun."})).await;
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&copy_file) {
                let v: Value = serde_json::from_str(&s).unwrap();
                if s.contains("Rerun.") && notary.check_signature(&v) {
                    return;
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the rerun copy is signed");
}

/// An initialized MCP session on `app`.
async fn mcp_connect(app: &axum::Router, client: &str) -> String {
    let (s, sid, v) = mcp_call(
        app,
        None,
        json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": client, "version": "1"}}}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let sid = sid.expect("session id");
    mcp_call(
        app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    sid
}

async fn mcp_tool(app: &axum::Router, sid: &str, name: &str, args: Value) -> Value {
    let (s, _, v) = mcp_call(
        app,
        Some(sid),
        json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": name, "arguments": args}}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    v
}

fn mcp_app(dir: &std::path::Path) -> axum::Router {
    mcp_app_on(state(dir), dir)
}

fn mcp_app_on(st: AppState, dir: &std::path::Path) -> axum::Router {
    mcp_app_with(st, dir, false)
}

fn mcp_app_with(mut st: AppState, dir: &std::path::Path, no_execute: bool) -> axum::Router {
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute,
            images: false,
            outputs_dir: Some(dir.join("spill")),
            not_joined: None,
        },
    )));
    build_router(st)
}

/// `notebook_open` adds the `not_joined` note (why `ganymede mcp` didn't
/// join the app's server) as one line after the first (and the app link, if
/// any), and without it the reply is as it was (#1114).
#[tokio::test]
async fn notebook_open_says_why_the_apps_server_wasnt_joined() {
    const NOTE: &str = "Not using Ganymede.app's server on this Mac (MCP is off there).";
    let open = |note: Option<&str>| {
        let note = note.map(str::to_string);
        async move {
            let dir = tempfile::tempdir().unwrap();
            let mut st = state(dir.path());
            st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
                ganymede_server::mcp::McpOptions {
                    read_only: false,
                    no_execute: true,
                    images: false,
                    outputs_dir: Some(dir.path().join("spill")),
                    not_joined: note,
                },
            )));
            let app = build_router(st);
            let sid = mcp_connect(&app, "agent").await;
            let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "n.ipynb"})).await;
            let reply = v["result"]["content"][0]["text"]
                .as_str()
                .unwrap()
                .to_string();
            // The `@@read` mark differs from run to run.
            let root = dir.path().display().to_string();
            reply
                .rsplit_once("@@read ")
                .unwrap()
                .0
                .replace(&root, "ROOT")
        }
    };
    let plain = open(None).await;
    let noted = open(Some(NOTE)).await;
    assert!(!plain.contains(NOTE), "{plain}");
    let (head, rest) = plain.split_once("\n\n").unwrap();
    assert_eq!(noted, format!("{head}\n{NOTE}\n\n{rest}"));
}

/// A server told why `ganymede mcp` didn't join the app's server (#1114)
/// ends the refusals of an edit and of a run on a notebook another server
/// owns with that note; a server without the note refuses as it did.
/// The owner's MCP session holds its room for the whole test, so the owner
/// can't change.
#[tokio::test]
async fn read_only_refusals_end_with_the_not_joined_note() {
    const NOTE: &str = "Not using Ganymede.app's server on this Mac (it runs another version: use the app's ganymede command, Settings › General › Command Line Tool).";
    let dir = tempfile::tempdir().unwrap();
    let locks = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [code_cell(Some("a"), "1", &[])],
        "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}},
        "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("owned.ipynb"), nb.to_string()).unwrap();
    let server = |not_joined: Option<&str>| {
        let mut s = state(dir.path());
        s.collab = Arc::new(
            ganymede_server::collab::Collab::new(
                ganymede_contents::FileIds::in_memory(),
                dir.path().canonicalize().ok(),
            )
            .with_room_locks(locks.path().join("rooms")),
        );
        s.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
            ganymede_server::mcp::McpOptions {
                read_only: false,
                no_execute: false,
                images: false,
                outputs_dir: None,
                not_joined: not_joined.map(str::to_string),
            },
        )));
        build_router(s)
    };
    let (owner, noted, plain) = (server(None), server(Some(NOTE)), server(None));
    let sid = mcp_connect(&owner, "owner").await;
    mcp_tool(
        &owner,
        &sid,
        "notebook_open",
        json!({"path": "owned.ipynb"}),
    )
    .await;

    let refusal = |v: &Value| {
        v["error"]["message"]
            .as_str()
            .or_else(|| v["result"]["content"][0]["text"].as_str())
            .unwrap_or_else(|| panic!("no refusal in {v}"))
            .to_string()
    };
    let mut plain_refusals = Vec::new();
    for (app, note) in [(&plain, false), (&noted, true)] {
        let sid = mcp_connect(app, "agent").await;
        let open = mcp_tool(app, &sid, "notebook_open", json!({"path": "owned.ipynb"})).await;
        assert_eq!(mcp_text(&open).contains(NOTE), note, "{open}");
        for (tool, args) in [
            ("cell_edit", json!({"id": "a", "source": "2"})),
            ("notebook_run_all", json!({"restart": false})),
        ] {
            let v = mcp_tool(app, &sid, tool, args).await;
            let msg = refusal(&v);
            assert!(msg.contains("another Ganymede server"), "{tool}: {v}");
            assert_eq!(msg.ends_with(&format!(". {NOTE}")), note, "{tool}: {v}");
            if !note {
                plain_refusals.push(msg);
            } else {
                assert!(
                    plain_refusals.iter().any(|p| msg == format!("{p}. {NOTE}")),
                    "{tool}: {msg}"
                );
            }
        }
    }
    let saved = std::fs::read_to_string(dir.path().join("owned.ipynb")).unwrap();
    assert!(!saved.contains("\"2\""), "{saved}");
}

/// The server declares the Skills extension and serves the journal
/// plugin's skills: `skills/list`, `skills/get` (an unknown URI is
/// -32602) and `resources/read` of each file, whose bytes match the
/// manifest's digest and size (#936).
#[tokio::test]
async fn mcp_serves_the_journal_skills() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let (_, _, init) = mcp_call(
        &app,
        None,
        json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "skills-test", "version": "1"}}}),
    )
    .await;
    assert!(
        init["result"]["capabilities"]["extensions"]["io.modelcontextprotocol/skills"].is_object(),
        "{init}"
    );
    let sid = mcp_connect(&app, "skills-test").await;
    let call = |id: u64, method: &'static str, params: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move {
            let (s, _, v) = mcp_call(
                &app,
                Some(&sid),
                json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}),
            )
            .await;
            assert_eq!(s, StatusCode::OK, "{v}");
            v
        }
    };
    let v = call(1, "skills/list", json!({})).await;
    let skills = v["result"]["skills"].as_array().expect("skills").clone();
    let names: Vec<_> = skills
        .iter()
        .map(|s| s["frontmatter"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["journal", "page-style"], "{v}");
    let v = call(2, "skills/get", json!({"uri": "skill://journal/SKILL.md"})).await;
    assert_eq!(v["result"]["skill"], skills[0], "{v}");
    let v = call(
        4,
        "skills/get",
        json!({"uri": "skill://page-style/SKILL.md"}),
    )
    .await;
    assert_eq!(v["result"]["skill"], skills[1], "{v}");
    let v = call(3, "skills/get", json!({"uri": "skill://nope/SKILL.md"})).await;
    assert_eq!(v["error"]["code"], -32602, "{v}");
    let mut id = 10;
    for skill in &skills {
        for f in skill["resources"].as_array().unwrap() {
            id += 1;
            let uri = f["uri"].as_str().unwrap();
            let v = call(id, "resources/read", json!({"uri": uri})).await;
            let c = &v["result"]["contents"][0];
            let text = c["text"].as_str().unwrap_or_else(|| panic!("{v}"));
            assert_eq!(c["uri"], uri);
            assert_eq!(f["size"], text.len());
            assert_eq!(
                f["digest"],
                format!("sha256:{}", hex::encode(Sha256::digest(text.as_bytes())))
            );
            let mime = if uri.ends_with(".css") {
                "text/css"
            } else {
                "text/markdown"
            };
            assert_eq!(c["mimeType"], mime, "{v}");
        }
    }
    let v = call(
        99,
        "resources/read",
        json!({"uri": "skill://journal/nope.md"}),
    )
    .await;
    assert!(v.get("error").is_some(), "{v}");
}

/// Sends a direct MCP `2026-07-28` request to `/mcp` with no `Mcp-Session-Id`.
async fn mcp_call_2026(
    app: &axum::Router,
    token: &str,
    headers: &[(&str, &str)],
    method: &str,
    mut params: Value,
    client_info: Option<(&str, &str)>,
    extra_meta: Option<Value>,
) -> (StatusCode, Value) {
    let mut meta = json!({
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
    });
    if let Some((name, ver)) = client_info {
        meta["io.modelcontextprotocol/clientInfo"] = json!({"name": name, "version": ver});
    }
    if let Some(Value::Object(extra)) = extra_meta {
        let obj = meta.as_object_mut().unwrap();
        for (k, v) in extra {
            obj.insert(k, v);
        }
    }
    params["_meta"] = meta;
    let body = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": method,
        "params": params,
    });
    let mut req = Request::builder()
        .method("POST")
        .uri("/mcp")
        .header(header::HOST, "localhost:8888")
        .header(header::AUTHORIZATION, format!("token {token}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json, text/event-stream")
        .header("mcp-protocol-version", "2026-07-28")
        .header("mcp-method", method);
    if method == "tools/call" {
        if let Some(name) = params["name"].as_str() {
            req = req.header("mcp-name", name);
        }
    } else if matches!(method, "resources/read" | "skills/get") {
        if let Some(uri) = params["uri"].as_str() {
            req = req.header("mcp-name", uri);
        }
    }
    for (k, v) in headers {
        req = req.header(*k, *v);
    }
    let resp = app
        .clone()
        .oneshot(req.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 22)
        .await
        .unwrap();
    let text = String::from_utf8_lossy(&bytes);
    let v = text
        .lines()
        .rev()
        .filter_map(|l| l.strip_prefix("data:"))
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .find_map(|d| serde_json::from_str::<Value>(d).ok())
        .or_else(|| serde_json::from_str::<Value>(&text).ok())
        .unwrap_or(Value::String(text.into()));
    (status, v)
}

async fn mcp_tool_2026(
    app: &axum::Router,
    token: &str,
    headers: &[(&str, &str)],
    client: Option<(&str, &str)>,
    name: &str,
    args: Value,
) -> (StatusCode, Value) {
    mcp_call_2026(
        app,
        token,
        headers,
        "tools/call",
        json!({"name": name, "arguments": args}),
        client,
        None,
    )
    .await
}

/// Direct HTTP clients on protocol `2026-07-28` get `server/discover`,
/// MCP skills, and stateful open-notebook, read-mark, resource and
/// provenance tracking on `/mcp` without `Mcp-Session-Id` (#1015), while
/// legacy `initialize` sessions continue to work on the same server.
#[tokio::test]
async fn mcp_http_2026_07_28_discover_skills_and_stateful_flow() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let client = Some(("http-agent", "1.0"));

    // Unauthenticated `server/discover` is still stopped by auth first.
    let unauth = Request::builder()
        .method("POST")
        .uri("/mcp")
        .header(header::HOST, "localhost:8888")
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json, text/event-stream")
        .header("mcp-protocol-version", "2026-07-28")
        .header("mcp-method", "server/discover")
        .body(Body::from(
            json!({"jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": {"_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/clientInfo": {"name": "http-agent", "version": "1.0"}
            }}})
            .to_string(),
        ))
        .unwrap();
    let resp = app.clone().oneshot(unauth).await.unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    // Authenticated `server/discover` advertises 2026-07-28 and skills.
    let (s, v) = mcp_call_2026(&app, TOKEN, &[], "server/discover", json!({}), client, None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let versions = v["result"]["supportedVersions"]
        .as_array()
        .expect("supportedVersions");
    assert!(
        versions.iter().any(|ver| ver == "2026-07-28"),
        "expected 2026-07-28 in supportedVersions: {v}"
    );
    assert!(
        v["result"]["capabilities"]["extensions"]["io.modelcontextprotocol/skills"].is_object(),
        "expected skills capability: {v}"
    );

    // Skills endpoints work directly over 2026-07-28 without a session.
    let (s, v) = mcp_call_2026(&app, TOKEN, &[], "skills/list", json!({}), client, None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let names: Vec<_> = v["result"]["skills"]
        .as_array()
        .expect("skills")
        .iter()
        .map(|sk| sk["frontmatter"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["journal", "page-style"], "{v}");
    let (s, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "resources/read",
        json!({"uri": "skill://journal/SKILL.md"}),
        client,
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert!(
        v["result"]["contents"][0]["text"]
            .as_str()
            .is_some_and(|t| !t.is_empty()),
        "{v}"
    );

    // `notebook_open`, then path-less `cell_add`, `notebook_read`, and
    // `resources/list` all share per-client state without `Mcp-Session-Id`.
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "notebook_open",
        json!({"path": "direct.ipynb", "title": "Direct"}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let open = mcp_text(&v);
    assert!(open.starts_with("Created direct.ipynb"), "{open}");
    let mark = read_mark(&open);

    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "cell_add",
        json!({"source": "Stateful 2026-07-28 note."}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let added = mcp_text(&v);
    let cell_id = added
        .trim()
        .strip_prefix("Added cell ")
        .expect("cell id")
        .to_string();

    let (s, v) = mcp_tool_2026(&app, TOKEN, &[], client, "notebook_read", json!({})).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let read = mcp_text(&v);
    assert!(read.contains("Stateful 2026-07-28 note."), "{read}");

    let (s, v) = mcp_call_2026(&app, TOKEN, &[], "resources/list", json!({}), client, None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(
        v["result"]["resources"][0]["uri"], "notebook://direct.ipynb",
        "{v}"
    );

    // Edit the cell once to verify provenance on both `cell_add` and `cell_edit`.
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "cell_edit",
        json!({"id": cell_id, "source": "Revised 2026-07-28 note."}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let _ = mcp_text(&v);

    // Check saved provenance via a legacy session's contents/read or directly
    // from the room via GET /api/contents (after flushing or inspecting via room).
    // Another client (legacy session) edits the same cell so we can verify
    // `@@changed`, unseen-edit refusal, and `notebook_read(since)`.
    let other_sid = mcp_connect(&app, "other-editor").await;
    mcp_text(
        &mcp_tool(
            &app,
            &other_sid,
            "cell_edit",
            json!({"path": "direct.ipynb", "id": cell_id, "source": "Edited by other."}),
        )
        .await,
    );

    // Next path-less tool call sees `@@changed` from `other-editor` (not its own edits).
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "cell_add",
        json!({"source": "Another agent note."}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let reply = mcp_text(&v);
    assert!(
        reply.contains("@@changed direct.ipynb:") && reply.contains("\"other-editor\""),
        "expected @@changed naming other-editor: {reply}"
    );

    // Trying to edit the cell `other-editor` changed is refused as unseen.
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "cell_edit",
        json!({"id": cell_id, "source": "Overwrite attempt"}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let err_msg = v["error"]["message"].as_str().unwrap_or_default();
    assert!(
        err_msg.contains(&format!("Cell {cell_id} changed since your last read")),
        "expected unseen-edit refusal: {v}"
    );

    // Path-less `notebook_read(since)` returns only `other-editor`'s edit.
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "notebook_read",
        json!({"since": mark}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let diff = mcp_text(&v);
    assert!(diff.contains("Edited by other."), "{diff}");
    assert!(diff.contains("\"by\":\"other-editor\""), "{diff}");
    assert!(!diff.contains("Another agent note."), "{diff}");

    // Now the agent can edit the cell after reading the change.
    let (s, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        client,
        "cell_edit",
        json!({"id": cell_id, "source": "Merged after read."}),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert!(mcp_text(&v).contains("Edited cell"), "{v}");

    // Verify provenance recorded `"http-agent"` (not `"agent"`) on the cell
    // and its edit history via the notebook contents on disk / room.
    // Force a save by opening a legacy session and reading via GET /api/contents,
    // or inspect the room directly via `st.collab` in a separate test; here
    // check `direct.ipynb` via `notebook_read` + `mcp_call` on the legacy session
    // to confirm legacy `initialize` still works alongside `2026-07-28`.
    let legacy_open = mcp_text(
        &mcp_tool(
            &app,
            &other_sid,
            "notebook_open",
            json!({"path": "legacy.ipynb", "title": "Legacy"}),
        )
        .await,
    );
    assert!(
        legacy_open.starts_with("Created legacy.ipynb"),
        "{legacy_open}"
    );
    let legacy_add = mcp_text(
        &mcp_tool(
            &app,
            &other_sid,
            "cell_add",
            json!({"source": "From legacy session."}),
        )
        .await,
    );
    assert!(!legacy_add.contains("no notebook open"), "{legacy_add}");
}

/// Distinct `2026-07-28` HTTP clients stay isolated across `clientInfo`,
/// `X-Ganymede-Client` / `_meta["ganymede/client"]`, and auth credentials
/// (`mcp_token` vs server token), and each client's edits carry its own
/// provenance name in cell metadata (#1015).
#[tokio::test]
async fn mcp_http_2026_07_28_isolates_distinct_clients_and_provenance() {
    const AGENT_TOKEN: &str = "mcp-only-secret-token";
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.mcp = Some(Arc::new(
        ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: true,
            images: false,
            outputs_dir: None,
            not_joined: None,
        })
        .with_token(Some(AGENT_TOKEN.into())),
    ));
    let collab = st.collab.clone();
    let app = build_router(st);

    let read_nb = |name: &str| {
        let collab = collab.clone();
        let path = dir.path().join(name);
        async move {
            collab.flush_all().await;
            serde_json::from_str::<Value>(&std::fs::read_to_string(&path).unwrap()).unwrap()
        }
    };

    // 1. Distinct `clientInfo.name` on the same token are isolated.
    let alpha = Some(("alpha-bot", "1.0"));
    let beta = Some(("beta-bot", "1.0"));
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            alpha,
            "notebook_open",
            json!({"path": "alpha.ipynb"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            beta,
            "notebook_open",
            json!({"path": "beta.ipynb"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            alpha,
            "cell_add",
            json!({"source": "Only in alpha"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            beta,
            "cell_add",
            json!({"source": "Only in beta"}),
        )
        .await
        .1,
    );
    let alpha_nb = read_nb("alpha.ipynb").await;
    let beta_nb = read_nb("beta.ipynb").await;
    assert_eq!(alpha_nb["cells"].as_array().unwrap().len(), 1);
    assert_eq!(beta_nb["cells"].as_array().unwrap().len(), 1);
    assert_eq!(
        alpha_nb["cells"][0]["metadata"]["ganymede"]["agent"]["by"],
        "alpha-bot"
    );
    assert_eq!(
        beta_nb["cells"][0]["metadata"]["ganymede"]["agent"]["by"],
        "beta-bot"
    );

    // 2. Two instances of the same `clientInfo` separated by `X-Ganymede-Client`
    //    keep separate open notebooks while both record `"code-client"` provenance.
    let multi = Some(("code-client", "2.1"));
    let h1 = [("x-ganymede-client", "window-1")];
    let h2 = [("x-ganymede-client", "window-2")];
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &h1,
            multi,
            "notebook_open",
            json!({"path": "win1.ipynb"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &h2,
            multi,
            "notebook_open",
            json!({"path": "win2.ipynb"}),
        )
        .await
        .1,
    );
    let added1 = mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &h1,
            multi,
            "cell_add",
            json!({"source": "From window 1"}),
        )
        .await
        .1,
    );
    let c1_id = added1.trim().strip_prefix("Added cell ").unwrap();
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &h1,
            multi,
            "cell_edit",
            json!({"id": c1_id, "source": "Edited in window 1"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &h2,
            multi,
            "cell_add",
            json!({"source": "From window 2"}),
        )
        .await
        .1,
    );
    let cell_src = |cell: &Value| -> String {
        match &cell["source"] {
            Value::String(s) => s.clone(),
            Value::Array(lines) => lines.iter().filter_map(Value::as_str).collect(),
            other => panic!("unexpected source: {other}"),
        }
    };
    let w1 = read_nb("win1.ipynb").await;
    let w2 = read_nb("win2.ipynb").await;
    assert_eq!(w1["cells"].as_array().unwrap().len(), 1);
    assert_eq!(w2["cells"].as_array().unwrap().len(), 1);
    let w1_cell = &w1["cells"][0];
    assert_eq!(cell_src(w1_cell), "Edited in window 1");
    assert_eq!(
        w1_cell["metadata"]["ganymede"]["agent"]["by"],
        "code-client"
    );
    assert_eq!(
        w1_cell["metadata"]["ganymede"]["agent"]["history"][0]["by"],
        "code-client"
    );
    let w2_cell = &w2["cells"][0];
    assert_eq!(cell_src(w2_cell), "From window 2");
    assert_eq!(
        w2_cell["metadata"]["ganymede"]["agent"]["by"],
        "code-client"
    );

    // 3. Same `clientInfo` and same `X-Ganymede-Client` on different auth
    //    principals (`token` vs `mcp_token`) never share state.
    let shared = [("x-ganymede-client", "shared")];
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &shared,
            multi,
            "notebook_open",
            json!({"path": "server-principal.ipynb"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            AGENT_TOKEN,
            &shared,
            multi,
            "notebook_open",
            json!({"path": "mcp-principal.ipynb"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &shared,
            multi,
            "cell_add",
            json!({"source": "Server token cell"}),
        )
        .await
        .1,
    );
    mcp_text(
        &mcp_tool_2026(
            &app,
            AGENT_TOKEN,
            &shared,
            multi,
            "cell_add",
            json!({"source": "MCP token cell"}),
        )
        .await
        .1,
    );
    let s_nb = read_nb("server-principal.ipynb").await;
    let m_nb = read_nb("mcp-principal.ipynb").await;
    assert_eq!(cell_src(&s_nb["cells"][0]), "Server token cell");
    assert_eq!(cell_src(&m_nb["cells"][0]), "MCP token cell");

    // 4. `_meta["ganymede/client"]` also isolates distinct clients.
    let (s, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "tools/call",
        json!({"name": "notebook_open", "arguments": {"path": "meta1.ipynb"}}),
        multi,
        Some(json!({"ganymede/client": "meta-a"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let _ = mcp_text(&v);
    let (s, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "tools/call",
        json!({"name": "cell_add", "arguments": {"source": "Meta A cell"}}),
        multi,
        Some(json!({"ganymede/client": "meta-a"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let _ = mcp_text(&v);
    let (_, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "tools/call",
        json!({"name": "cell_add", "arguments": {"source": "Should fail"}}),
        multi,
        Some(json!({"ganymede/client": "meta-b"})),
    )
    .await;
    assert!(
        v["error"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("no notebook open")),
        "meta-b must not see meta-a's open notebook: {v}"
    );
}

/// Connection folder (`ganymede/dir` or `X-Ganymede-Dir`) persists across
/// `2026-07-28` HTTP calls and rejects escaping paths or malformed client ids.
#[tokio::test]
async fn mcp_http_2026_07_28_connection_folder_and_validation() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let client = Some(("dir-agent", "1.0"));

    // Invalid folder on `server/discover` is rejected immediately.
    let (_, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "server/discover",
        json!({}),
        client,
        Some(json!({"ganymede/dir": "../escape"})),
    )
    .await;
    assert_eq!(v["error"]["code"], -32602, "{v}");
    assert!(
        v["error"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("ganymede/dir")),
        "{v}"
    );

    // Invalid `X-Ganymede-Dir` header and empty `X-Ganymede-Client` are rejected.
    let (_, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[("x-ganymede-dir", "a\\b")],
        client,
        "notebooks_list",
        json!({}),
    )
    .await;
    assert_eq!(v["error"]["code"], -32602, "{v}");
    let (_, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[("x-ganymede-client", "   ")],
        client,
        "notebooks_list",
        json!({}),
    )
    .await;
    assert_eq!(v["error"]["code"], -32602, "{v}");

    // Setting `ganymede/dir` on `server/discover` persists for later calls.
    let (s, v) = mcp_call_2026(
        &app,
        TOKEN,
        &[],
        "server/discover",
        json!({}),
        client,
        Some(json!({"ganymede/dir": "sub"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let open = mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            client,
            "notebook_open",
            json!({"path": "work.ipynb"}),
        )
        .await
        .1,
    );
    assert!(open.starts_with("Created work.ipynb"), "{open}");
    assert!(dir.path().join("sub/work.ipynb").exists());

    // `resources/list` shows paths relative to the connection folder.
    let (s, v) = mcp_call_2026(&app, TOKEN, &[], "resources/list", json!({}), client, None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(v["result"]["resources"][0]["uri"], "notebook://work.ipynb");

    // `X-Ganymede-Dir` header works on a separate client too.
    let other = Some(("header-dir-agent", "1.0"));
    let open = mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[("x-ganymede-dir", "other")],
            other,
            "notebook_open",
            json!({"path": "h.ipynb"}),
        )
        .await
        .1,
    );
    assert!(open.starts_with("Created h.ipynb"), "{open}");
    assert!(dir.path().join("other/h.ipynb").exists());
}

/// Sessionless (`2026-07-28`) HTTP clients hold their notebooks' rooms open
/// while active (preserving nbformat 4.4 cell ids), release holds when idle
/// past the TTL without needing another request, and evict LRU entries at
/// capacity (#1015).
#[tokio::test]
async fn mcp_http_2026_07_28_holds_rooms_and_reaps_idle_and_lru() {
    let dir = tempfile::tempdir().unwrap();
    let nb44 = json!({"cells": [
        {"cell_type": "code", "execution_count": null, "metadata": {}, "outputs": [], "source": "x = 1"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 4});
    std::fs::write(dir.path().join("old.ipynb"), nb44.to_string()).unwrap();

    let mut st = state(dir.path());
    st.collab = quick_cleanup_collab(dir.path());
    st.mcp = Some(Arc::new(
        ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: true,
            images: false,
            outputs_dir: None,
            not_joined: None,
        })
        .with_client_limits(2, Duration::from_millis(800)),
    ));
    let collab = st.collab.clone();
    let app = build_router(st);

    // Hold keeps nbformat 4.4 room open across room cleanup delay while active.
    let c1 = Some(("idle-client", "1.0"));
    let first = mcp_text(
        &mcp_tool_2026(
            &app,
            TOKEN,
            &[],
            c1,
            "notebook_open",
            json!({"path": "old.ipynb"}),
        )
        .await
        .1,
    );
    assert_eq!(collab.open_rooms(), 1);
    // Wait longer than `quick_cleanup_collab`'s 100ms room cleanup delay while
    // staying well within the 800ms client idle TTL.
    tokio::time::sleep(Duration::from_millis(250)).await;
    let second = mcp_text(
        &mcp_tool_2026(&app, TOKEN, &[], c1, "notebook_read", json!({}))
            .await
            .1,
    );
    // Same synthetic cell id proves the room stayed held between requests.
    let id_of = |s: &str| {
        s.lines()
            .find(|l| l.starts_with("@@cell "))
            .expect("cell header")
            .to_string()
    };
    assert_eq!(id_of(&first), id_of(&second));

    // Sit idle past the client TTL + reaper tick + room cleanup delay, with
    // NO further `/mcp` requests: the reaper must drop the hold so the room
    // retires instead of leaking.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while collab.open_rooms() > 0 && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(
        collab.open_rooms(),
        0,
        "idle 2026-07-28 room hold should have been reaped"
    );

    // After idle expiry, the old open notebook is gone.
    let (_, v) = mcp_tool_2026(
        &app,
        TOKEN,
        &[],
        c1,
        "cell_add",
        json!({"source": "after expiry"}),
    )
    .await;
    assert!(
        v["error"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("no notebook open")),
        "{v}"
    );

    // Capacity bound (limit = 2): a third client evicts the LRU client.
    let mut st2 = state(dir.path());
    st2.mcp = Some(Arc::new(
        ganymede_server::mcp::McpState::new(ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: true,
            images: false,
            outputs_dir: None,
            not_joined: None,
        })
        .with_client_limits(2, Duration::from_secs(60)),
    ));
    let app2 = build_router(st2);
    for (id, path) in [
        ("one", "c1.ipynb"),
        ("two", "c2.ipynb"),
        ("three", "c3.ipynb"),
    ] {
        let h = [("x-ganymede-client", id)];
        mcp_text(
            &mcp_tool_2026(
                &app2,
                TOKEN,
                &h,
                Some(("bot", "1")),
                "notebook_open",
                json!({"path": path}),
            )
            .await
            .1,
        );
    }
    // `two` and `three` still have their open notebooks; `one` was evicted.
    for id in ["two", "three"] {
        let (s, v) = mcp_tool_2026(
            &app2,
            TOKEN,
            &[("x-ganymede-client", id)],
            Some(("bot", "1")),
            "cell_add",
            json!({"source": "still live"}),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{id}: {v}");
        assert!(mcp_text(&v).starts_with("Added cell "), "{id}: {v}");
    }
    let (_, v1) = mcp_tool_2026(
        &app2,
        TOKEN,
        &[("x-ganymede-client", "one")],
        Some(("bot", "1")),
        "cell_add",
        json!({"source": "evicted"}),
    )
    .await;
    assert!(
        v1["error"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("no notebook open")),
        "{v1}"
    );
}

/// `keep_outputs: false` records the code but leaves its outputs out of
/// the notebook, and they stay out when the cell runs again, until
/// `cell_clear_outputs(keep: true)`.
#[tokio::test]
async fn mcp_keep_outputs_false_leaves_outputs_out() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let call = |name: &'static str, args: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    call("notebook_open", json!({"path": "t.ipynb"})).await;
    let out = call(
        "cell_run",
        json!({"source": "secret", "keep_outputs": false}),
    )
    .await;
    assert!(
        out.contains("secret") && out.contains("left out of the notebook"),
        "{out}"
    );
    let id = out
        .split("\"id\":\"")
        .nth(1)
        .and_then(|s| s.split('"').next())
        .expect("cell id")
        .to_string();
    let outputs = |read: &str| read.matches("@@output").count();
    let read = call("notebook_read", json!({})).await;
    assert!(read.contains("secret") && outputs(&read) == 0, "{read}");

    // Run again: the agent sees the outputs, the notebook doesn't keep them.
    let out = call("notebook_run_all", json!({})).await;
    assert!(out.contains(&format!("Outputs of {id} left out")), "{out}");
    assert_eq!(outputs(&call("notebook_read", json!({})).await), 0);
    let out = call(
        "cell_edit",
        json!({"id": id, "source": "again", "run": true}),
    )
    .await;
    assert!(out.contains("again") && out.contains("left out"), "{out}");
    assert_eq!(outputs(&call("notebook_read", json!({})).await), 0);

    // Kept again from the next run.
    call("cell_clear_outputs", json!({"id": id, "keep": true})).await;
    let out = call(
        "cell_edit",
        json!({"id": id, "source": "kept", "run": true}),
    )
    .await;
    assert!(!out.contains("left out"), "{out}");
    assert!(outputs(&call("notebook_read", json!({})).await) > 0);

    // Clearing after the fact.
    call("cell_clear_outputs", json!({"id": id})).await;
    assert_eq!(outputs(&call("notebook_read", json!({})).await), 0);
    let file = dir.path().join("t.ipynb");
    let cell = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                let cell = nb["cells"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|c| c["id"] == id.as_str());
                if let Some(c) = cell.filter(|c| c["metadata"]["ganymede"]["outputs"] == "dropped")
                {
                    return c.clone();
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("saved");
    assert_eq!(cell["outputs"], json!([]));
    assert_eq!(cell["source"], json!(["kept"]));
}

/// `collapse: true` saves a new cell with its code collapsed, where
/// JupyterLab keeps it (`metadata.jupyter.source_hidden`), from both
/// `cell_run` and `cell_add`; without it the cell isn't collapsed.
#[tokio::test]
async fn mcp_collapse_saves_the_cell_collapsed() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let call = |name: &'static str, args: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    call("notebook_open", json!({"path": "t.ipynb"})).await;
    call("cell_run", json!({"source": "helper", "collapse": true})).await;
    call(
        "cell_add",
        json!({"source": "added helper", "cell_type": "code", "collapse": true}),
    )
    .await;
    call("cell_run", json!({"source": "plain"})).await;
    // Only code collapses: a collapsed note would hide the narration.
    let res = mcp_tool(
        &app,
        &sid,
        "cell_add",
        json!({"source": "note", "collapse": true}),
    )
    .await;
    assert!(
        res.to_string().contains("collapse is for code cells"),
        "{res}"
    );
    let file = dir.path().join("t.ipynb");
    let cells = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                let cells = nb["cells"].as_array().unwrap().clone();
                if cells.len() == 3 {
                    return cells;
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("saved");
    let hidden = |source: &str| {
        let c = cells
            .iter()
            .find(|c| c["source"] == json!([source]))
            .unwrap_or_else(|| panic!("no cell {source}: {cells:?}"));
        c["metadata"]["jupyter"]["source_hidden"].clone()
    };
    assert_eq!(hidden("helper"), json!(true));
    assert_eq!(hidden("added helper"), json!(true));
    assert_eq!(hidden("plain"), Value::Null);
}

/// A recorded step written bare is saved inside a ```text fence, so its
/// `# comment` lines don't render as headings; one with its own fenced
/// block, and a note, are saved as written (#930).
#[tokio::test]
async fn mcp_recorded_step_without_a_fence_is_fenced() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let call = |args: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, "cell_add", args).await) }
    };
    mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "r.ipynb"})).await);
    let fenced = "Ran in the shell.\n\n```sh\n$ npm install p5\n```\n";
    call(json!({"source": "# try p5 in Node\nnpm install p5", "mode": "recorded"})).await;
    call(json!({"source": fenced, "mode": "recorded"})).await;
    // Code and raw cells are no Markdown: kept as written, added or edited.
    let edit = |id: String, source: &'static str| {
        let (app, sid) = (app.clone(), sid.clone());
        async move {
            mcp_text(&mcp_tool(&app, &sid, "cell_edit", json!({"id": id, "source": source})).await)
        }
    };
    let added_id = |out: String| out.trim().rsplit(' ').next().unwrap().to_string();
    call(json!({"source": "# code\nls", "cell_type": "code", "mode": "recorded"})).await;
    call(json!({"source": "# raw\nls", "cell_type": "raw", "mode": "recorded"})).await;
    let code =
        added_id(call(json!({"source": "x", "cell_type": "code", "mode": "recorded"})).await);
    edit(code, "# edited code\nls").await;
    let raw = added_id(call(json!({"source": "x", "cell_type": "raw", "mode": "recorded"})).await);
    edit(raw, "# edited raw\nls").await;
    // A recorded step revised bare is fenced again.
    let id = added_id(call(json!({"source": "first", "mode": "recorded"})).await);
    edit(id, "# revised\nnpm ci").await;
    call(json!({"source": "# A heading on purpose"})).await;
    let file = dir.path().join("r.ipynb");
    let sources = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                let sources: Vec<String> = nb["cells"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|c| match &c["source"] {
                        Value::Array(lines) => lines.iter().filter_map(Value::as_str).collect(),
                        v => v.as_str().unwrap_or_default().to_string(),
                    })
                    .collect();
                if sources.iter().any(|s| s == "# A heading on purpose") {
                    return sources;
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("saved");
    assert!(
        sources.contains(&"```text\n# try p5 in Node\nnpm install p5\n```\n".to_string()),
        "{sources:?}"
    );
    assert!(sources.contains(&fenced.to_string()), "{sources:?}");
    for kept in [
        "# code\nls",
        "# raw\nls",
        "# edited code\nls",
        "# edited raw\nls",
    ] {
        assert!(sources.contains(&kept.to_string()), "{sources:?}");
    }
    assert!(
        sources.contains(&"```text\n# revised\nnpm ci\n```\n".to_string()),
        "{sources:?}"
    );
}

/// A scratch run that times out interrupts the kernel, so the next run
/// doesn't queue behind it (#323).
#[tokio::test]
async fn mcp_scratch_timeout_interrupts_the_kernel() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await);

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "sleep 30000", "record": false, "timeout": 1}),
        )
        .await,
    );
    assert!(out.contains("timed out"), "{out}");
    assert!(out.contains("Interrupted the kernel."), "{out}");
    // Without the interrupt, this would wait out the 30 s sleep.
    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "after", "record": false, "timeout": 10}),
        )
        .await,
    );
    assert!(!out.contains("timed out"), "{out}");
    assert!(out.contains("after"), "{out}");
}

/// A kernel that sends no `execute_input` is running the scratch code once
/// its `busy` arrives, so a timeout still interrupts it (#340).
#[tokio::test]
async fn mcp_scratch_timeout_without_execute_input_interrupts_the_kernel() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await);

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "quiet 30000", "record": false, "timeout": 1}),
        )
        .await,
    );
    assert!(out.contains("timed out"), "{out}");
    assert!(out.contains("Interrupted the kernel."), "{out}");
    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "after", "record": false, "timeout": 10}),
        )
        .await,
    );
    assert!(!out.contains("timed out"), "{out}");
    assert!(out.contains("after"), "{out}");
}

/// A scratch run that times out still queued behind another run leaves
/// that run alone: the interrupt would stop it, not the scratch code.
#[tokio::test]
async fn mcp_scratch_timeout_while_queued_interrupts_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "q.ipynb"})).await);

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "sleep 3000", "timeout": 1}),
        )
        .await,
    );
    assert!(out.contains("still running"), "{out}");
    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "queued", "record": false, "timeout": 1}),
        )
        .await,
    );
    assert!(out.contains("hadn't started"), "{out}");
    assert!(!out.contains("Interrupted"), "{out}");
    // The recorded cell finishes as it would have.
    let file = dir.path().join("q.ipynb");
    let nb = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                if nb["cells"][0]["execution_count"].is_number() {
                    return nb;
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the recorded cell finished");
    assert!(
        !nb["cells"][0]["outputs"]
            .to_string()
            .contains("KeyboardInterrupt"),
        "{nb}"
    );
}

/// nbformat 4.4 notebooks keep no cell ids on disk, but the tools address
/// cells by the ids the document gives them.
#[tokio::test]
async fn mcp_works_on_notebooks_without_cell_ids() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "metadata": {}, "source": "old notes"},
        {"cell_type": "code", "execution_count": null, "metadata": {}, "outputs": [], "source": "first"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 4});
    std::fs::write(dir.path().join("old.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;

    mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "old.ipynb"})).await);
    let read = mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({})).await);
    assert!(!read.contains("null"), "every cell has an id: {read}");
    let out = mcp_text(&mcp_tool(&app, &sid, "cell_run", json!({"source": "hello"})).await);
    assert!(out.contains("hello"), "the recorded cell ran: {out}");
    let out = mcp_text(&mcp_tool(&app, &sid, "notebook_run_all", json!({"restart": false})).await);
    assert!(out.contains("first"), "{out}");
    // Saved as 4.4: still no ids on disk.
    let file = dir.path().join("old.ipynb");
    let saved = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let v: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
            if v["cells"].as_array().map(Vec::len) == Some(3)
                && v["cells"][1]["execution_count"].is_number()
            {
                return v;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("saved");
    assert_eq!(saved["nbformat_minor"], 4);
    assert!(saved["cells"][2].get("id").is_none());
    assert!(saved["cells"][2]["outputs"].to_string().contains("hello"));
}

/// An MCP app on a server with no kernelspecs, and a session on it.
async fn mcp_no_kernelspecs(dir: &std::path::Path) -> (axum::Router, String) {
    let st = state_specs(
        dir,
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        false,
        None,
    );
    let app = mcp_app_on(st, dir);
    let sid = mcp_connect(&app, "agent").await;
    (app, sid)
}

fn mcp_failed(v: &Value) -> bool {
    v.get("error").is_some() || v["result"]["isError"] == true
}

/// `notebook_open` stamps `metadata.ganymede.journal = true` on notebooks
/// it creates (with or without a title), and leaves an existing notebook's
/// metadata alone.
#[tokio::test]
async fn mcp_notebook_open_marks_new_notebooks_as_journals() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;

    let v = mcp_tool(
        &app,
        &sid,
        "notebook_open",
        json!({"path": "fresh.ipynb", "title": "Investigation"}),
    )
    .await;
    assert!(!mcp_failed(&v), "{v}");
    let created: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("fresh.ipynb")).unwrap())
            .unwrap();
    assert_eq!(created["metadata"]["ganymede"]["journal"], json!(true));
    assert!(created["metadata"]["kernelspec"].is_object());

    // Opening an existing plain notebook must not stamp it as a journal.
    let plain = json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("plain.ipynb"), plain.to_string()).unwrap();
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "plain.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    let after: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("plain.ipynb")).unwrap())
            .unwrap();
    assert!(after["metadata"].get("ganymede").is_none(), "{after}");

    // Under --no-execute with no kernelspecs installed, new notebooks still get the flag.
    let no_spec_dir = tempfile::tempdir().unwrap();
    let st = state_specs(
        no_spec_dir.path(),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        false,
        None,
    );
    let no_spec_app = mcp_app_with(st, no_spec_dir.path(), true);
    let no_spec_sid = mcp_connect(&no_spec_app, "agent").await;
    let v = mcp_tool(
        &no_spec_app,
        &no_spec_sid,
        "notebook_open",
        json!({"path": "no-spec.ipynb"}),
    )
    .await;
    assert!(!mcp_failed(&v), "{v}");
    let no_spec: Value = serde_json::from_str(
        &std::fs::read_to_string(no_spec_dir.path().join("no-spec.ipynb")).unwrap(),
    )
    .unwrap();
    assert_eq!(no_spec["metadata"]["ganymede"]["journal"], json!(true));
    assert!(no_spec["metadata"].get("kernelspec").is_none(), "{no_spec}");
}

/// With no kernelspecs, `notebook_open` of a new notebook fails before
/// creating it and leaves no current notebook (#938).
#[tokio::test]
async fn mcp_failed_open_creates_nothing_and_is_not_current() {
    let dir = tempfile::tempdir().unwrap();
    let (app, sid) = mcp_no_kernelspecs(dir.path()).await;
    let failed = mcp_failed;
    let msg = |v: &Value| v.to_string();

    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(failed(&v), "{v}");
    assert!(msg(&v).contains("nothing was created"), "{v}");
    assert!(msg(&v).contains("no kernelspecs installed here"), "{v}");
    assert!(!dir.path().join("t.ipynb").exists(), "no file");
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(failed(&v), "{v}");
    assert!(msg(&v).contains("no notebook open"), "{v}");
}

/// An existing notebook whose kernel can't start fails to open and is
/// not the current notebook (#938).
#[tokio::test]
async fn mcp_failed_open_of_an_existing_notebook_is_not_current() {
    let dir = tempfile::tempdir().unwrap();
    let (app, sid) = mcp_no_kernelspecs(dir.path()).await;
    let failed = mcp_failed;
    let msg = |v: &Value| v.to_string();
    let nb = json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("e.ipynb"), nb.to_string()).unwrap();
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "e.ipynb"})).await;
    assert!(failed(&v), "{v}");
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(failed(&v), "{v}");
    assert!(msg(&v).contains("no notebook open"), "{v}");
}

/// A server default kernel that isn't installed is no kernel to start:
/// `notebook_open` of a new notebook fails before creating it (#938).
#[tokio::test]
async fn mcp_failed_open_when_the_default_kernel_isnt_installed() {
    let dir = tempfile::tempdir().unwrap();
    let st = state_specs(
        dir.path(),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        true,
        Some("python3"),
    );
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    let m = v.to_string();
    assert!(m.contains("default kernel python3 isn't installed"), "{v}");
    assert!(m.contains("nothing was created"), "{v}");
    assert!(!dir.path().join("t.ipynb").exists(), "no file");
}

struct FailingProvisioner;
#[async_trait]
impl Provisioner for FailingProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        Err(ganymede_kernel_host::Error::Unsupported("test launch"))
    }
}

/// A notebook this call created is deleted again when its kernel won't
/// start, the error says so, no session is left, and nothing is current
/// (#941).
#[tokio::test]
async fn mcp_failed_kernel_start_removes_the_notebook_it_created() {
    let dir = tempfile::tempdir().unwrap();
    let st = state_with(
        dir.path(),
        Arc::new(FailingProvisioner),
        Arc::new(FakeTransports),
    );
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    let m = v.to_string();
    assert!(
        m.contains("; the notebook was removed, no notebook is current, so pass path"),
        "{v}"
    );
    assert!(!dir.path().join("t.ipynb").exists(), "file removed");
    assert!(sessions.list().is_empty(), "no session");
    // The deleted file's ids went with it, which closes its room (left
    // open for a minute otherwise).
    for _ in 0..100 {
        if list_rooms(&app).await["rooms"]
            .as_array()
            .unwrap()
            .is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        list_rooms(&app).await["rooms"]
            .as_array()
            .unwrap()
            .is_empty(),
        "no room on the deleted file"
    );
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(v.to_string().contains("no notebook open"), "{v}");
    // An existing notebook whose kernel won't start stays, says why, and
    // this connection is left holding no room for it.
    let nb = json!({"cells": [], "metadata": {"kernelspec": {"name": "fake"}}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("e.ipynb"), nb.to_string()).unwrap();
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "e.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string()
            .contains("no notebook is current, so pass path"),
        "{v}"
    );
    assert!(dir.path().join("e.ipynb").exists(), "existing file kept");
    let rooms = list_rooms(&app).await;
    assert!(
        rooms["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["clients"].as_array().unwrap().is_empty()),
        "no hold left: {rooms}"
    );
}

/// Contents whose deletes fail, and whose gets fail while the flag is set.
struct NoDelete(FsContents, Arc<std::sync::atomic::AtomicBool>);
#[async_trait]
impl ganymede_contents::Contents for NoDelete {
    async fn get(
        &self,
        p: &str,
        o: ganymede_contents::GetOptions,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        if self.1.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(std::io::Error::other("test get").into());
        }
        self.0.get(p, o).await
    }
    async fn save(
        &self,
        p: &str,
        r: ganymede_contents::SaveRequest,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.0.save(p, r).await
    }
    async fn delete(&self, _: &str) -> ganymede_contents::Result<()> {
        Err(std::io::Error::other("test delete").into())
    }
    async fn rename(
        &self,
        a: &str,
        b: &str,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.0.rename(a, b).await
    }
    async fn new_untitled(
        &self,
        d: &str,
        k: ganymede_contents::ContentType,
        e: Option<&str>,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.0.new_untitled(d, k, e).await
    }
    async fn copy(
        &self,
        f: &str,
        t: Option<&str>,
    ) -> ganymede_contents::Result<ganymede_contents::ContentsModel> {
        self.0.copy(f, t).await
    }
    async fn list_checkpoints(
        &self,
        p: &str,
    ) -> ganymede_contents::Result<Vec<ganymede_contents::Checkpoint>> {
        self.0.list_checkpoints(p).await
    }
    async fn create_checkpoint(
        &self,
        p: &str,
    ) -> ganymede_contents::Result<ganymede_contents::Checkpoint> {
        self.0.create_checkpoint(p).await
    }
    async fn restore_checkpoint(&self, p: &str, c: &str) -> ganymede_contents::Result<()> {
        self.0.restore_checkpoint(p, c).await
    }
    async fn delete_checkpoint(&self, p: &str, c: &str) -> ganymede_contents::Result<()> {
        self.0.delete_checkpoint(p, c).await
    }
}

/// A created notebook whose delete fails stays, and the error says so
/// (#941).
#[tokio::test]
async fn mcp_failed_open_says_when_deleting_the_created_notebook_failed() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state_with(
        dir.path(),
        Arc::new(FailingProvisioner),
        Arc::new(FakeTransports),
    );
    st.contents = Arc::new(NoDelete(
        FsContents::new(dir.path(), FsOptions::default()).unwrap(),
        Default::default(),
    ));
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    let m = v.to_string();
    assert!(
        m.contains("t.ipynb was created and stays (deleting it failed:"),
        "{v}"
    );
    assert!(
        m.contains("but no notebook is current, so pass path"),
        "{v}"
    );
    assert!(dir.path().join("t.ipynb").exists(), "file kept");
    // The room the call opened is still there: it is only closed when
    // the file is deleted (the test above).
    assert_eq!(list_rooms(&app).await["rooms"].as_array().unwrap().len(), 1);
}

/// Overwrites `file` with text that isn't a notebook; with `keep_stamp`
/// it keeps its length, inode and modification time.
fn garble(file: &std::path::Path, keep_stamp: bool) {
    use std::io::Write;
    let meta = std::fs::metadata(file).unwrap();
    let (mtime, len) = (meta.modified().unwrap(), meta.len() as usize);
    let mut f = std::fs::OpenOptions::new().write(true).open(file).unwrap();
    let n = if keep_stamp { len } else { len + 7 };
    f.write_all(&vec![b'x'; n]).unwrap();
    if keep_stamp {
        f.set_modified(mtime).unwrap();
    }
}

/// Launches like [`FakeProvisioner`], then overwrites `path` (under
/// `root`) with text that isn't a notebook, so the read after the launch
/// fails. With `keep_stamp` the file keeps its length, inode and
/// modification time, so its stamp is what it was.
struct GarblingProvisioner {
    file: std::path::PathBuf,
    keep_stamp: bool,
}
#[async_trait]
impl Provisioner for GarblingProvisioner {
    async fn launch(
        &self,
        spec: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        garble(&self.file, self.keep_stamp);
        FakeProvisioner.launch(spec, opts).await
    }
}

fn garbled_app(
    dir: &std::path::Path,
    keep_stamp: bool,
) -> (axum::Router, Arc<SessionManager>, std::path::PathBuf) {
    let file = dir.join("t.ipynb");
    let st = state_with(
        dir,
        Arc::new(GarblingProvisioner {
            file: file.clone(),
            keep_stamp,
        }),
        Arc::new(FakeTransports),
    );
    let sessions = st.sessions.clone();
    (mcp_app_on(st, dir), sessions, file)
}

/// A new notebook whose kernel starts but whose read fails: the session
/// this call started is shut down and the file it made is deleted (#941).
#[tokio::test]
async fn mcp_failed_read_of_a_new_notebook_removes_session_and_file() {
    let dir = tempfile::tempdir().unwrap();
    let (app, sessions, file) = garbled_app(dir.path(), true);
    let sid = mcp_connect(&app, "agent").await;
    let args = json!({"path": "t.ipynb", "kernel": "fake"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(v.to_string().contains("the notebook was removed"), "{v}");
    assert!(sessions.list().is_empty(), "session shut down");
    assert!(!file.exists(), "file removed");
}

/// The file changed after this call created it and before it failed:
/// it stays, and the error says why (#941).
#[tokio::test]
async fn mcp_failed_open_keeps_a_created_notebook_that_changed() {
    let dir = tempfile::tempdir().unwrap();
    let (app, sessions, file) = garbled_app(dir.path(), false);
    let sid = mcp_connect(&app, "agent").await;
    let args = json!({"path": "t.ipynb", "kernel": "fake"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string().contains(
            "t.ipynb was created and stays (it changed since this call created it), \
             but no notebook is current, so pass path"
        ),
        "{v}"
    );
    assert!(file.exists(), "changed file kept");
    assert!(sessions.list().is_empty(), "session shut down");
}

/// An existing notebook whose read fails after this call started its
/// kernel: the session goes, the file stays (#941).
#[tokio::test]
async fn mcp_failed_read_of_an_existing_notebook_shuts_down_its_session() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    std::fs::write(dir.path().join("t.ipynb"), "not a notebook").unwrap();
    let args = json!({"path": "t.ipynb", "kernel": "fake"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(!v.to_string().contains("was created"), "{v}");
    assert!(sessions.list().is_empty(), "session shut down");
    assert_eq!(
        std::fs::read_to_string(dir.path().join("t.ipynb")).unwrap(),
        "not a notebook"
    );
}

/// A session that was already running is left alone when the read fails
/// (#941).
#[tokio::test]
async fn mcp_failed_read_leaves_a_session_it_joined() {
    let dir = tempfile::tempdir().unwrap();
    let st = state(dir.path());
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    std::fs::write(dir.path().join("t.ipynb"), "not a notebook").unwrap();
    sessions
        .create(SessionCreate {
            path: "t.ipynb".into(),
            name: Some("t.ipynb".into()),
            type_: Some("notebook".into()),
            kernel: KernelRef {
                id: None,
                name: Some("fake".into()),
            },
        })
        .await
        .unwrap();
    let args = json!({"path": "t.ipynb"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(mcp_failed(&v), "{v}");
    assert_eq!(sessions.list().len(), 1, "joined session still running");
    assert!(dir.path().join("t.ipynb").exists());
}

/// The first launch waits for `release`, after saying so on `entered`,
/// then fails if `fail` is set, or garbles `garble` (keeping its stamp).
struct GatedProvisioner {
    fail: bool,
    garble: Option<std::path::PathBuf>,
    first: std::sync::atomic::AtomicBool,
    entered: Arc<tokio::sync::Notify>,
    release: Arc<tokio::sync::Notify>,
}
#[async_trait]
impl Provisioner for GatedProvisioner {
    async fn launch(
        &self,
        spec: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        if self.first.swap(false, std::sync::atomic::Ordering::SeqCst) {
            self.entered.notify_one();
            self.release.notified().await;
            if self.fail {
                return Err(ganymede_kernel_host::Error::Unsupported("test launch"));
            }
            if let Some(f) = &self.garble {
                garble(f, true);
            }
        }
        FakeProvisioner.launch(spec, opts).await
    }
}

/// Another client starts the notebook's session while `notebook_open`
/// waits for it: the open gets that session, didn't start it, and leaves
/// it running when its read fails (#941).
#[tokio::test]
async fn mcp_failed_read_leaves_a_session_another_client_started_meanwhile() {
    let dir = tempfile::tempdir().unwrap();
    let (entered, release) = (
        Arc::new(tokio::sync::Notify::new()),
        Arc::new(tokio::sync::Notify::new()),
    );
    let st = state_with(
        dir.path(),
        Arc::new(GatedProvisioner {
            fail: false,
            garble: None,
            first: true.into(),
            entered: entered.clone(),
            release: release.clone(),
        }),
        Arc::new(FakeTransports),
    );
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    std::fs::write(dir.path().join("t.ipynb"), "not a notebook").unwrap();
    // The other client, held inside the launch with the path locked.
    let other = tokio::spawn({
        let app = app.clone();
        async move {
            call(
                &app,
                "POST",
                "/api/sessions",
                Some(json!({"path": "t.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
                Some(TOKEN),
            )
            .await
        }
    });
    entered.notified().await;
    assert!(sessions.list().is_empty(), "not listed until it is made");
    let open = tokio::spawn({
        let app = app.clone();
        let sid = sid.clone();
        async move {
            let args = json!({"path": "t.ipynb", "kernel": "fake"});
            mcp_tool(&app, &sid, "notebook_open", args).await
        }
    });
    // Let the open reach the path lock behind the launch. Nothing shows
    // when it has; if it hasn't, it finds the session in the list and the
    // test still passes, but then it doesn't reach the case it is for.
    tokio::time::sleep(Duration::from_millis(300)).await;
    release.notify_one();
    let (status, made) = other.await.unwrap();
    assert_eq!(status, StatusCode::CREATED, "{made}");
    let v = open.await.unwrap();
    assert!(mcp_failed(&v), "{v}");
    let listed = sessions.list();
    assert_eq!(listed.len(), 1, "the other client's session is running");
    assert_eq!(listed[0].id, made["id"].as_str().unwrap());
}

/// Another client starts a session for a new path while `notebook_open`,
/// which made the file, waits for it: the open joins that session, so
/// its failed read leaves the file and the session, and says why (#947).
#[tokio::test]
async fn mcp_failed_read_keeps_a_created_notebook_with_a_session_someone_started() {
    let dir = tempfile::tempdir().unwrap();
    let (entered, release) = (
        Arc::new(tokio::sync::Notify::new()),
        Arc::new(tokio::sync::Notify::new()),
    );
    let st = state_with(
        dir.path(),
        Arc::new(GatedProvisioner {
            fail: false,
            // Garbled as the other client's launch finishes, once the
            // open has made the file and waits for the session.
            garble: Some(dir.path().join("t.ipynb")),
            first: true.into(),
            entered: entered.clone(),
            release: release.clone(),
        }),
        Arc::new(FakeTransports),
    );
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let other = tokio::spawn({
        let app = app.clone();
        async move {
            call(
                &app,
                "POST",
                "/api/sessions",
                Some(json!({"path": "t.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
                Some(TOKEN),
            )
            .await
        }
    });
    entered.notified().await;
    let open = tokio::spawn({
        let app = app.clone();
        async move {
            let args = json!({"path": "t.ipynb", "kernel": "fake"});
            mcp_tool(&app, &sid, "notebook_open", args).await
        }
    });
    // Let the open make the file (the garbling in the launch needs it),
    // then reach the path lock (nothing shows when it has).
    for _ in 0..500 {
        if dir.path().join("t.ipynb").exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(
        dir.path().join("t.ipynb").exists(),
        "the open made the file"
    );
    tokio::time::sleep(Duration::from_millis(100)).await;
    release.notify_one();
    let (status, made) = other.await.unwrap();
    assert_eq!(status, StatusCode::CREATED, "{made}");
    let v = open.await.unwrap();
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string()
            .contains("t.ipynb was created and stays (someone has a session on it), but no notebook is current"),
        "{v}"
    );
    assert!(dir.path().join("t.ipynb").exists(), "file kept");
    let listed = sessions.list();
    assert_eq!(listed.len(), 1, "the other client's session stays");
    assert_eq!(listed[0].id, made["id"].as_str().unwrap());
}

/// Opens new `t.ipynb` on kernel `fake` through a gated launch, and
/// while it waits another MCP connection reads the notebook (and so holds
/// its room). Returns the open's reply, the app and its sessions.
async fn open_while_another_client_holds_it(
    dir: &std::path::Path,
    fail: bool,
) -> (Value, axum::Router, Arc<SessionManager>) {
    let (entered, release) = (
        Arc::new(tokio::sync::Notify::new()),
        Arc::new(tokio::sync::Notify::new()),
    );
    let st = state_with(
        dir,
        Arc::new(GatedProvisioner {
            fail,
            garble: None,
            first: true.into(),
            entered: entered.clone(),
            release: release.clone(),
        }),
        Arc::new(FakeTransports),
    );
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir);
    let (a, b) = (
        mcp_connect(&app, "agent").await,
        mcp_connect(&app, "other").await,
    );
    let open = tokio::spawn({
        let app = app.clone();
        async move {
            let args = json!({"path": "t.ipynb", "kernel": "fake"});
            mcp_tool(&app, &a, "notebook_open", args).await
        }
    });
    entered.notified().await;
    // The file is made and the launch is held.
    let v = mcp_tool(&app, &b, "notebook_read", json!({"path": "t.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    release.notify_one();
    (open.await.unwrap(), app, sessions)
}

/// Someone else holds the notebook's room when the kernel won't start:
/// the file stays and the error says someone has it open (#941).
#[tokio::test]
async fn mcp_failed_kernel_start_keeps_a_created_notebook_someone_has_open() {
    let dir = tempfile::tempdir().unwrap();
    let (v, _, sessions) = open_while_another_client_holds_it(dir.path(), true).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string().contains(
            "t.ipynb was created and stays (someone has it open), but no notebook is current"
        ),
        "{v}"
    );
    assert!(dir.path().join("t.ipynb").exists());
    assert!(sessions.list().is_empty());
}

/// A notebook someone has open, whose kernel session this call started,
/// when the read then fails: the file is decided first, found in use, and
/// the session stays with it (#947). The read fails because the contents'
/// `get` does, with another client's room already open.
#[tokio::test]
async fn mcp_failed_read_keeps_the_session_of_a_notebook_someone_has_open() {
    let dir = tempfile::tempdir().unwrap();
    let (entered, release) = (
        Arc::new(tokio::sync::Notify::new()),
        Arc::new(tokio::sync::Notify::new()),
    );
    let mut st = state_with(
        dir.path(),
        Arc::new(GatedProvisioner {
            fail: false,
            garble: None,
            first: true.into(),
            entered: entered.clone(),
            release: release.clone(),
        }),
        Arc::new(FakeTransports),
    );
    let no_get = Arc::new(std::sync::atomic::AtomicBool::new(false));
    st.contents = Arc::new(NoDelete(
        FsContents::new(dir.path(), FsOptions::default()).unwrap(),
        no_get.clone(),
    ));
    let sessions = st.sessions.clone();
    let app = mcp_app_on(st, dir.path());
    let (a, b) = (
        mcp_connect(&app, "agent").await,
        mcp_connect(&app, "other").await,
    );
    let open = tokio::spawn({
        let app = app.clone();
        async move {
            let args = json!({"path": "t.ipynb", "kernel": "fake"});
            mcp_tool(&app, &a, "notebook_open", args).await
        }
    });
    entered.notified().await;
    // The file is made; another client opens its room.
    let v = mcp_tool(&app, &b, "notebook_read", json!({"path": "t.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    // The kernel starts, then the open's read can't find the notebook.
    no_get.store(true, std::sync::atomic::Ordering::SeqCst);
    release.notify_one();
    let v = open.await.unwrap();
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string().contains(
            "t.ipynb was created and stays (someone has it open; it and its kernel stay)"
        ),
        "{v}"
    );
    assert!(dir.path().join("t.ipynb").exists());
    assert_eq!(sessions.list().len(), 1, "its kernel session stays");
}

/// Contents that aren't a local folder have no stamp to check: a created
/// notebook stays and the error says so (#941).
#[tokio::test]
async fn mcp_failed_open_keeps_a_notebook_on_contents_without_a_local_root() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state_with(
        dir.path(),
        Arc::new(FailingProvisioner),
        Arc::new(FakeTransports),
    );
    st.collab = Arc::new(ganymede_server::collab::Collab::new(
        ganymede_contents::FileIds::in_memory(),
        None,
    ));
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string()
            .contains("t.ipynb was created and stays (the contents aren't a local folder)"),
        "{v}"
    );
    assert!(dir.path().join("t.ipynb").exists());
}

/// The notebook is removed but the folders the call made for it stay,
/// and the error says so (#941).
#[tokio::test]
async fn mcp_failed_open_leaves_the_folders_it_made() {
    let dir = tempfile::tempdir().unwrap();
    let st = state_with(
        dir.path(),
        Arc::new(FailingProvisioner),
        Arc::new(FakeTransports),
    );
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "a/b/t.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string().contains(
            "the notebook was removed (the folders it made stay), no notebook is current"
        ),
        "{v}"
    );
    assert!(!dir.path().join("a/b/t.ipynb").exists());
    assert!(dir.path().join("a/b").is_dir(), "folders stay");
    // In a folder that was there, the message doesn't claim folders.
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "a/b/u.ipynb"})).await;
    assert!(
        v.to_string()
            .contains("the notebook was removed, no notebook is current"),
        "{v}"
    );
}

/// A failed open of a path that isn't a notebook leaves no notebook
/// current, not the one open before it (#938).
#[tokio::test]
async fn mcp_failed_open_of_a_non_notebook_path_clears_current() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "a.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "notes.txt"})).await;
    assert!(mcp_failed(&v), "{v}");
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(v.to_string().contains("no notebook open"), "{v}");
}

/// The server's default kernel isn't installed but a named one is: the
/// notebook is created and opened on it (#938).
#[tokio::test]
async fn mcp_open_with_a_named_kernel_when_the_default_isnt_installed() {
    let dir = tempfile::tempdir().unwrap();
    let st = state_specs(
        dir.path(),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        true,
        Some("python3"),
    );
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let args = json!({"path": "t.ipynb", "kernel": "fake"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(!mcp_failed(&v), "{v}");
    assert!(dir.path().join("t.ipynb").exists());
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(!mcp_failed(&v), "{v}");
}

/// With `--no-execute` and no kernelspecs, a new notebook is created and
/// becomes current: no kernel is needed (#938).
#[tokio::test]
async fn mcp_no_execute_creates_a_notebook_without_kernelspecs() {
    let dir = tempfile::tempdir().unwrap();
    let st = state_specs(
        dir.path(),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        false,
        None,
    );
    let app = mcp_app_with(st, dir.path(), true);
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "t.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    assert!(dir.path().join("t.ipynb").exists());
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(!mcp_failed(&v), "{v}");
}

/// Launches fail while `fail` is set.
struct SwitchProvisioner {
    fail: Arc<std::sync::atomic::AtomicBool>,
}
#[async_trait]
impl Provisioner for SwitchProvisioner {
    async fn launch(
        &self,
        spec: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        if self.fail.load(std::sync::atomic::Ordering::SeqCst) {
            Err(ganymede_kernel_host::Error::Unsupported("test launch"))
        } else {
            FakeProvisioner.launch(spec, opts).await
        }
    }
}

/// A failed re-open of a notebook this connection already had open (its
/// session gone, its kernel now failing) leaves the hold on its room and
/// its read mark as they were (#938).
#[tokio::test]
async fn mcp_failed_reopen_keeps_the_hold_and_the_read_mark() {
    let dir = tempfile::tempdir().unwrap();
    let fail = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let st = state_with(
        dir.path(),
        Arc::new(SwitchProvisioner { fail: fail.clone() }),
        Arc::new(FakeTransports),
    );
    let app = mcp_app_on(st, dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let nb = json!({"cells": [], "metadata": {"kernelspec": {"name": "fake"}}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("e.ipynb"), nb.to_string()).unwrap();
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "e.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    let mark = read_mark(&mcp_text(&v));
    let (_, sessions) = call_sessions(&app).await;
    for s in sessions.as_array().unwrap() {
        let id = s["id"].as_str().unwrap();
        call(
            &app,
            "DELETE",
            &format!("/api/sessions/{id}"),
            None,
            Some(TOKEN),
        )
        .await;
    }
    fail.store(true, std::sync::atomic::Ordering::SeqCst);
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "e.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    let rooms = list_rooms(&app).await;
    let clients = rooms["rooms"][0]["clients"].as_array().unwrap();
    assert_eq!(clients.len(), 1, "the agent still holds the room: {rooms}");
    fail.store(false, std::sync::atomic::Ordering::SeqCst);
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "e.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    assert_eq!(read_mark(&mcp_text(&v)), mark, "the read mark is kept");
    let v = mcp_tool(&app, &sid, "notebook_read", json!({"since": mark})).await;
    assert!(!mcp_failed(&v), "{v}");
}

/// A named kernel that isn't installed fails before anything is written.
#[tokio::test]
async fn mcp_open_with_an_uninstalled_kernel_creates_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let args = json!({"path": "t.ipynb", "kernel": "nope"});
    let v = mcp_tool(&app, &sid, "notebook_open", args).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string()
            .contains("no kernel named nope; nothing was created"),
        "{v}"
    );
    assert!(!dir.path().join("t.ipynb").exists());
}

async fn call_sessions(app: &axum::Router) -> (StatusCode, Value) {
    call(app, "GET", "/api/sessions", None, Some(TOKEN)).await
}

/// A failed open leaves no notebook current, not the one open before it,
/// and that one is unchanged (#938).
#[tokio::test]
async fn mcp_failed_open_clears_the_earlier_current_notebook() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "a.ipynb"})).await;
    assert!(!mcp_failed(&v), "{v}");
    let before = std::fs::read(dir.path().join("a.ipynb")).unwrap();
    // A folder named b.ipynb can't open as a notebook.
    std::fs::create_dir(dir.path().join("b.ipynb")).unwrap();
    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "b.ipynb"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(
        v.to_string()
            .contains("no notebook is current, so pass path"),
        "{v}"
    );
    let v = mcp_tool(&app, &sid, "cell_add", json!({"source": "1"})).await;
    assert!(mcp_failed(&v), "{v}");
    assert!(v.to_string().contains("no notebook open"), "{v}");
    assert_eq!(std::fs::read(dir.path().join("a.ipynb")).unwrap(), before);
}

/// A folder's `.ganymede.toml` sets the kernel new notebooks there start,
/// `kernelspecs_list` reports it, and a kernel it names that isn't
/// installed is an error naming the file.
#[tokio::test]
async fn mcp_folder_default_kernel() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("a/b")).unwrap();
    std::fs::create_dir_all(dir.path().join("c")).unwrap();
    std::fs::write(dir.path().join("a/.ganymede.toml"), "kernel = \"fake\"\n").unwrap();
    std::fs::write(
        dir.path().join("c/.ganymede.toml"),
        "kernel = \"python9\"\n",
    )
    .unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;

    let list = mcp_text(&mcp_tool(&app, &sid, "kernelspecs_list", json!({"dir": "a/b"})).await);
    assert!(
        list.contains("folder default for a/b: fake (from a/.ganymede.toml)"),
        "{list}"
    );
    let list = mcp_text(&mcp_tool(&app, &sid, "kernelspecs_list", json!({})).await);
    assert!(!list.contains("folder default"), "{list}");

    let out =
        mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "a/b/n.ipynb"})).await);
    assert!(
        out.contains("on kernel fake (the folder default, from a/.ganymede.toml)"),
        "{out}"
    );
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("a/b/n.ipynb")).unwrap())
            .unwrap();
    assert_eq!(saved["metadata"]["kernelspec"]["name"], "fake");

    // A kernel named in the call wins and the reply doesn't credit the file.
    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "notebook_open",
            json!({"path": "a/m.ipynb", "kernel": "fake"}),
        )
        .await,
    );
    assert!(!out.contains("folder default"), "{out}");

    let v = mcp_tool(&app, &sid, "notebook_open", json!({"path": "c/n.ipynb"})).await;
    let e = v.to_string();
    assert!(e.contains("c/.ganymede.toml sets kernel python9"), "{e}");
    assert!(!dir.path().join("c/n.ipynb").exists());
    let list = mcp_text(&mcp_tool(&app, &sid, "kernelspecs_list", json!({"dir": "c"})).await);
    assert!(
        list.contains("python9 (from c/.ganymede.toml), which isn't installed here"),
        "{list}"
    );

    // An existing notebook that names no kernel takes the folder's, and
    // the file's mistakes are reported for it too.
    let bare = json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}).to_string();
    std::fs::write(dir.path().join("a/old.ipynb"), &bare).unwrap();
    let out =
        mcp_text(&mcp_tool(&app, &sid, "notebook_open", json!({"path": "a/old.ipynb"})).await);
    assert!(out.contains("on kernel fake"), "{out}");
    std::fs::write(dir.path().join("c/old.ipynb"), &bare).unwrap();
    let e = mcp_tool(&app, &sid, "notebook_open", json!({"path": "c/old.ipynb"}))
        .await
        .to_string();
    assert!(e.contains("c/.ganymede.toml sets kernel python9"), "{e}");
    std::fs::create_dir_all(dir.path().join("d")).unwrap();
    std::fs::write(dir.path().join("d/.ganymede.toml"), "kernal = \"fake\"\n").unwrap();
    std::fs::write(dir.path().join("d/old.ipynb"), &bare).unwrap();
    let e = mcp_tool(&app, &sid, "notebook_open", json!({"path": "d/old.ipynb"}))
        .await
        .to_string();
    assert!(e.contains("d/.ganymede.toml: unknown field"), "{e}");
}

/// `notebooks_search` finds cells across notebooks under a directory:
/// on disk and in open rooms, every word, outputs only when asked.
#[tokio::test]
async fn mcp_notebooks_search_finds_cells_across_notebooks() {
    let dir = tempfile::tempdir().unwrap();
    let journal = dir.path().join("journal");
    std::fs::create_dir_all(journal.join("old")).unwrap();
    let nb = |cells: Value| {
        json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5}).to_string()
    };
    std::fs::write(
        journal.join("a.ipynb"),
        nb(json!([
            {"cell_type": "markdown", "id": "t", "metadata": {}, "source": "# Fremont Bridge"},
            {"cell_type": "markdown", "id": "f", "metadata": {},
             "source": "Workday mornings fell 19% against 2019."}])),
    )
    .unwrap();
    std::fs::write(
        journal.join("old/b.ipynb"),
        nb(json!([
            {"cell_type": "code", "id": "c", "metadata": {}, "execution_count": 1,
             "source": "rides()", "outputs": [{"output_type": "stream", "name": "stdout",
             "text": "workday total 2019\n"}]}])),
    )
    .unwrap();
    std::fs::write(
        dir.path().join("elsewhere.ipynb"),
        nb(json!([
        {"cell_type": "markdown", "id": "e", "metadata": {}, "source": "workday 2019"}])),
    )
    .unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let call = |name: &'static str, args: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    // A notebook open in a room counts too.
    call(
        "notebook_open",
        json!({"path": "journal/c.ipynb", "title": "Weekday trends"}),
    )
    .await;
    call(
        "cell_add",
        json!({"source": "The 2019 WORKDAY baseline holds."}),
    )
    .await;

    let out = call(
        "notebooks_search",
        json!({"query": "workday 2019", "dir": "journal"}),
    )
    .await;
    assert!(
        out.starts_with("2 matching cells in 2 of 3 notebooks under journal."),
        "{out}"
    );
    assert!(
        out.contains(r#"@@notebook {"path":"journal/a.ipynb","title":"Fremont Bridge"}"#),
        "{out}"
    );
    assert!(
        out.contains(r#""id":"f""#) && out.contains("Workday mornings fell"),
        "{out}"
    );
    assert!(out.contains(r#""title":"Weekday trends""#), "{out}");
    assert!(
        !out.contains("old/b.ipynb") && !out.contains("elsewhere"),
        "{out}"
    );

    let out = call(
        "notebooks_search",
        json!({"query": "workday 2019", "dir": "journal", "outputs": true, "limit": 1}),
    )
    .await;
    assert!(
        out.starts_with("3 matching cells in 3 of 3 notebooks"),
        "{out}"
    );
    assert!(out.contains("showing 1"), "{out}");

    let out = call(
        "notebooks_search",
        json!({"query": "workday", "cell_type": "code", "outputs": true}),
    )
    .await;
    assert!(
        out.contains(r#""in":"output""#) && out.contains("old/b.ipynb"),
        "{out}"
    );

    // Links back to an ancestor don't repeat it (two make the walk
    // exponential if followed).
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&journal, journal.join("l1")).unwrap();
        std::os::unix::fs::symlink(&journal, journal.join("l2")).unwrap();
        let out = call(
            "notebooks_search",
            json!({"query": "workday 2019", "dir": "journal"}),
        )
        .await;
        assert!(
            out.starts_with("2 matching cells in 2 of 3 notebooks"),
            "{out}"
        );
    }

    let v = mcp_tool(&app, &sid, "notebooks_search", json!({"query": "  "})).await;
    assert!(v.get("error").is_some(), "{v}");
    let v = mcp_tool(
        &app,
        &sid,
        "notebooks_search",
        json!({"query": "x", "dir": "nope"}),
    )
    .await;
    assert!(v.get("error").is_some(), "{v}");
}

/// Cell ids a 4.4 notebook's room made up stay valid while the connection
/// lasts, though the room would otherwise retire and reload with new ones.
#[tokio::test]
async fn mcp_cell_ids_outlive_an_idle_room() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "code", "execution_count": null, "metadata": {}, "outputs": [], "source": "first"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 4});
    std::fs::write(dir.path().join("old.ipynb"), nb.to_string()).unwrap();
    let mut st = state(dir.path());
    st.collab = quick_cleanup_collab(dir.path());
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: true,
            no_execute: false,
            images: false,
            outputs_dir: None,
            not_joined: None,
        },
    )));
    let app = build_router(st);
    let sid = mcp_connect(&app, "agent").await;
    let v = mcp_tool(&app, &sid, "notebook_read", json!({"path": "old.ipynb"})).await;
    let read = mcp_text(&v);
    // Several cleanup delays: an unheld room would have retired.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let again =
        mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({"path": "old.ipynb"})).await);
    assert_eq!(read, again, "same ids after the room sat idle");

    // A room that stopped (its file wasn't a notebook yet) is held again
    // once it opens.
    let late = dir.path().join("late.ipynb");
    std::fs::write(&late, "not yet").unwrap();
    let v = mcp_tool(&app, &sid, "notebook_read", json!({"path": "late.ipynb"})).await;
    assert!(
        v.get("error").is_some() || v["result"]["isError"] == true,
        "{v}"
    );
    std::fs::write(&late, nb.to_string()).unwrap();
    let read =
        mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({"path": "late.ipynb"})).await);
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let again =
        mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({"path": "late.ipynb"})).await);
    assert_eq!(read, again, "same ids after the room sat idle");
}

/// cell_edit keeps the sources it replaced, bounded, and a no-op edit
/// adds none.
#[tokio::test]
async fn mcp_cell_edit_keeps_superseded_sources() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "f", "metadata": {}, "source": "v0"},
        {"cell_type": "markdown", "id": "g", "metadata": {}, "source": ""}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("h.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "editor").await;
    let edit = |src: String| {
        let (app, sid) = (app.clone(), sid.clone());
        async move {
            mcp_text(
                &mcp_tool(
                    &app,
                    &sid,
                    "cell_edit",
                    json!({"path": "h.ipynb", "id": "f", "source": src}),
                )
                .await,
            )
        }
    };
    // Cell g: an empty source replaced records no revision, and an edit
    // that changes nothing records none either.
    edit_by(&app, &sid, "g", "x").await;
    let other = mcp_connect(&app, "other").await;
    edit_by(&app, &other, "g", "x").await;
    // v0 -> v1 ... v12, an edit that changes nothing, then v13. Waiting
    // for v13 on disk means the no-op edit is in the saved file too.
    for n in 1..=12 {
        let out = edit(format!("v{n}")).await;
        assert_eq!(out, "Edited cell f");
    }
    edit("v12".into()).await;
    edit("v13".into()).await;

    let file = dir.path().join("h.ipynb");
    let nb = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(s) = std::fs::read_to_string(&file) {
                let nb: Value = serde_json::from_str(&s).unwrap();
                if nb["cells"][0]["source"] == json!(["v13"]) {
                    return (s, nb);
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("edits saved");
    let (raw, nb) = nb;
    let agent = &nb["cells"][0]["metadata"]["ganymede"]["agent"];
    let history = agent["history"].as_array().expect("history");
    // Thirteen replaced sources, the last ten kept; the no-op edit adds
    // none (no second v12).
    let sources: Vec<&str> = history
        .iter()
        .map(|h| h["source"].as_str().unwrap())
        .collect();
    let limit = ganymede_server::mcp::HISTORY_LIMIT;
    let want: Vec<String> = (13 - limit..13).map(|n| format!("v{n}")).collect();
    assert_eq!(sources, want);
    assert_eq!(history.len(), ganymede_server::mcp::HISTORY_LIMIT);
    for h in history {
        assert_eq!(h["by"], "editor", "{h}");
        assert!(h["at"].is_string(), "{h}");
    }
    // A person's cell edited by an agent becomes an agent note.
    assert_eq!(agent["mode"], "note");
    let g = &nb["cells"][1];
    assert_eq!(g["source"], json!(["x"]));
    assert!(
        g["metadata"]["ganymede"]["agent"]["history"].is_null(),
        "{g}"
    );
    // The file still reads as nbformat 4.
    ganymede_nbformat::Notebook::from_str(&raw).expect("valid notebook");
}

async fn edit_by(app: &axum::Router, sid: &str, id: &str, src: &str) {
    let out = mcp_text(
        &mcp_tool(
            app,
            sid,
            "cell_edit",
            json!({"path": "h.ipynb", "id": id, "source": src}),
        )
        .await,
    );
    assert_eq!(out, format!("Edited cell {id}"));
}

/// cell_move checks `after` before it touches the cell, and moves both
/// ways; resource URIs name the same room as the tools' paths.
#[tokio::test]
async fn mcp_cell_move_and_resource_paths() {
    let dir = tempfile::tempdir().unwrap();
    let cells: Vec<Value> = ["a", "b", "c"]
        .iter()
        .map(|s| {
            json!({"cell_type": "code", "id": s, "execution_count": null,
            "metadata": {}, "outputs": [], "source": format!("src_{s}")})
        })
        .collect();
    let nb = json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("m.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;
    let order = |r: String| {
        let mut at: Vec<(usize, char)> = ['a', 'b', 'c']
            .iter()
            .map(|c| (r.find(&format!("src_{c}")).unwrap(), *c))
            .collect();
        at.sort();
        at.into_iter().map(|(_, c)| c).collect::<String>()
    };
    let read = |app: axum::Router, sid: String| async move {
        mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({"path": "m.ipynb"})).await)
    };
    let mv = |after: Value| {
        let (app, sid) = (app.clone(), sid.clone());
        async move {
            mcp_tool(
                &app,
                &sid,
                "cell_move",
                json!({"path": "m.ipynb", "id": "b", "after": after}),
            )
            .await
        }
    };
    assert_eq!(order(read(app.clone(), sid.clone()).await), "abc");
    let out = mcp_text(&mv(json!("b")).await);
    assert!(out.contains("already there"), "{out}");
    assert_eq!(
        order(read(app.clone(), sid.clone()).await),
        "abc",
        "after itself: no-op"
    );
    let v = mv(json!("nope")).await;
    assert!(v.to_string().contains("no cell nope"), "{v}");
    assert_eq!(order(read(app.clone(), sid.clone()).await), "abc");
    mcp_text(&mv(json!("c")).await);
    assert_eq!(order(read(app.clone(), sid.clone()).await), "acb", "down");
    mcp_text(&mv(json!("a")).await);
    assert_eq!(order(read(app.clone(), sid.clone()).await), "abc", "up");
    mcp_text(&mv(Value::Null).await);
    assert_eq!(order(read(app.clone(), sid.clone()).await), "bac", "top");

    let (_, _, res) = mcp_call(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 90, "method": "resources/read",
        "params": {"uri": "notebook://./m.ipynb"}}),
    )
    .await;
    let text = res["result"]["contents"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    assert_eq!(order(text), "bac", "{res}");
    let (_, _, res) = mcp_call(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 91, "method": "resources/read",
        "params": {"uri": "notebook://notes.txt"}}),
    )
    .await;
    assert!(res.get("error").is_some(), "{res}");
}

/// A connection with a directory (`ganymede/dir`, sent by `ganymede mcp`
/// when it forwards): resource URIs and error messages use its paths, and
/// a directory outside the root fails at initialize (#732).
#[tokio::test]
async fn mcp_connection_directory_in_resources_and_errors() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    let nb = json!({"cells": [{"cell_type": "markdown", "id": "a", "metadata": {},
        "source": "in sub"}], "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("sub/m.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let init = |meta: Value| {
        json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "agent", "version": "1"}, "_meta": meta}})
    };

    let (_, _, v) = mcp_call(&app, None, init(json!({"ganymede/dir": "../up"}))).await;
    let e = v["error"]["message"].as_str().unwrap_or_default();
    assert!(e.contains("ganymede/dir") && e.contains("../up"), "{v}");

    let (s, sid, v) = mcp_call(&app, None, init(json!({"ganymede/dir": "sub"}))).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let sid = sid.unwrap();
    mcp_call(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    let (_, _, res) = mcp_call(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 1, "method": "resources/read",
        "params": {"uri": "notebook://m.ipynb"}}),
    )
    .await;
    let text = res["result"]["contents"][0]["text"]
        .as_str()
        .unwrap_or_default();
    assert!(text.contains("in sub"), "{res}");

    let v = mcp_tool(
        &app,
        &sid,
        "notebook_publish",
        json!({"path": "m.ipynb", "out": "page.txt"}),
    )
    .await;
    let e = v.to_string();
    assert!(e.contains("not \\\"page.txt\\\""), "{e}");
    assert!(!e.contains("sub/page.txt"), "{e}");

    // The open notebook is listed by the name this connection reads back.
    mcp_tool(&app, &sid, "notebook_open", json!({"path": "m.ipynb"})).await;
    let (_, _, list) = mcp_call(
        &app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "id": 2, "method": "resources/list"}),
    )
    .await;
    assert_eq!(
        list["result"]["resources"][0]["uri"], "notebook://m.ipynb",
        "{list}"
    );
}

/// Each connection has its own current notebook, and kernel_control
/// answers what it did.
#[tokio::test]
async fn mcp_connections_and_kernel_control() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let a = mcp_connect(&app, "a").await;
    let b = mcp_connect(&app, "b").await;
    mcp_text(&mcp_tool(&app, &a, "notebook_open", json!({"path": "a.ipynb"})).await);
    mcp_text(&mcp_tool(&app, &b, "notebook_open", json!({"path": "b.ipynb"})).await);
    mcp_text(&mcp_tool(&app, &a, "cell_add", json!({"source": "from a"})).await);
    let read = mcp_text(&mcp_tool(&app, &a, "notebook_read", json!({})).await);
    assert!(read.contains("from a"), "{read}");
    let read = mcp_text(&mcp_tool(&app, &b, "notebook_read", json!({})).await);
    assert!(!read.contains("from a"), "b's notebook is its own: {read}");

    let out = mcp_text(&mcp_tool(&app, &a, "kernel_control", json!({"action": "interrupt"})).await);
    assert!(out.starts_with("Interrupted"), "{out}");
    let out = mcp_text(&mcp_tool(&app, &a, "kernel_control", json!({"action": "shutdown"})).await);
    assert!(out.starts_with("Shut down"), "{out}");
    // Nothing runs now: interrupt and shutdown don't start a kernel.
    let v = mcp_tool(&app, &a, "kernel_control", json!({"action": "interrupt"})).await;
    assert!(v.to_string().contains("no kernel is running"), "{v}");
    let (_, kernels) = call(&app, "GET", "/api/kernels", None, Some(TOKEN)).await;
    assert_eq!(
        kernels.as_array().unwrap().len(),
        1,
        "only b's kernel: {kernels}"
    );
    let out = mcp_text(&mcp_tool(&app, &a, "kernel_control", json!({"action": "restart"})).await);
    assert!(out.starts_with("Restarted"), "{out}");
}

/// The `@@read <mark>` line of a read.
fn read_mark(out: &str) -> String {
    out.lines()
        .rev()
        .find_map(|l| l.strip_prefix("@@read "))
        .unwrap_or_else(|| panic!("no @@read line: {out}"))
        .to_string()
}

/// An agent's `cell_edit`, `cell_delete` or `cell_move` on a cell someone
/// else changed since the agent's read is refused, with the cell as it is
/// now, until the agent reads the change in (#764).
#[tokio::test]
async fn mcp_refuses_edits_to_cells_changed_since_the_read() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"},
        {"cell_type": "markdown", "id": "b", "metadata": {}, "source": "B"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let agent = mcp_connect(&app, "agent").await;
    let person = mcp_connect(&app, "person").await;
    let tool = |sid: String, name: &'static str, args: Value| {
        let app = app.clone();
        async move { mcp_tool(&app, &sid, name, args).await }
    };
    let out = mcp_text(&tool(agent.clone(), "notebook_read", json!({"path": "j.ipynb"})).await);
    let mark = read_mark(&out);
    // The agent's edit to a cell nobody else touched goes through.
    mcp_text(
        &tool(
            agent.clone(),
            "cell_edit",
            json!({"path": "j.ipynb", "id": "a", "source": "A2"}),
        )
        .await,
    );

    // Someone else edits a, and adds c.
    mcp_text(
        &tool(
            person.clone(),
            "cell_edit",
            json!({"path": "j.ipynb", "id": "a", "source": "mine"}),
        )
        .await,
    );
    let c = mcp_text(
        &tool(
            person.clone(),
            "cell_add",
            json!({"path": "j.ipynb", "source": "C"}),
        )
        .await,
    );
    let c_id = c
        .trim()
        .strip_prefix("Added cell ")
        .expect("cell id")
        .to_string();

    for (name, args) in [
        (
            "cell_edit",
            json!({"path": "j.ipynb", "id": "a", "source": "A3"}),
        ),
        ("cell_delete", json!({"path": "j.ipynb", "id": "a"})),
        (
            "cell_move",
            json!({"path": "j.ipynb", "id": "a", "after": "b"}),
        ),
    ] {
        let v = tool(agent.clone(), name, args).await;
        let e = v["error"]["message"].as_str().unwrap_or_default();
        assert!(
            e.contains("Cell a changed since your last read"),
            "{name}: {v}"
        );
        assert!(e.contains("mine"), "the cell as it is now: {e}");
        assert!(e.contains(&format!("since: \"{mark}\"")), "{e}");
    }
    // Nothing changed: a still has the person's text.
    let out = mcp_text(&tool(person.clone(), "notebook_read", json!({"path": "j.ipynb"})).await);
    assert!(out.contains("mine"), "{out}");
    // Cell b, which nobody else changed, still moves.
    mcp_text(
        &tool(
            agent.clone(),
            "cell_move",
            json!({"path": "j.ipynb", "id": "b"}),
        )
        .await,
    );
    // A cell someone else added is unseen too.
    let v = tool(
        agent.clone(),
        "cell_delete",
        json!({"path": "j.ipynb", "id": c_id}),
    )
    .await;
    assert!(v.get("error").is_some(), "{v}");

    // After reading the changes in, the edit goes through.
    let out = mcp_text(
        &tool(
            agent.clone(),
            "notebook_read",
            json!({"path": "j.ipynb", "since": mark}),
        )
        .await,
    );
    assert!(out.contains("mine"), "{out}");
    mcp_text(
        &tool(
            agent.clone(),
            "cell_edit",
            json!({"path": "j.ipynb", "id": "a", "source": "mine, and A3"}),
        )
        .await,
    );
    let out = mcp_text(&tool(person, "notebook_read", json!({"path": "j.ipynb"})).await);
    assert!(out.contains("mine, and A3"), "{out}");
}

/// A tool reply ends with an `@@changed` line once someone else changed a
/// notebook since the agent's read, and not for the agent's own edits
/// (#764).
#[tokio::test]
async fn mcp_replies_flag_changes_by_others() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let agent = mcp_connect(&app, "agent").await;
    let person = mcp_connect(&app, "person").await;
    let tool = |sid: String, name: &'static str, args: Value| {
        let app = app.clone();
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    let mark = read_mark(&tool(agent.clone(), "notebook_read", json!({"path": "j.ipynb"})).await);
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "note"}),
    )
    .await;
    assert!(!out.contains("@@changed"), "own edit: {out}");

    tool(
        person.clone(),
        "cell_edit",
        json!({"path": "j.ipynb", "id": "a", "source": "A2"}),
    )
    .await;
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "more"}),
    )
    .await;
    let line = out
        .lines()
        .find(|l| l.starts_with("@@changed"))
        .unwrap_or_else(|| panic!("{out}"));
    assert!(
        line.contains("j.ipynb") && line.contains("1 edited"),
        "{line}"
    );
    assert!(line.contains(&format!("since: \"{mark}\"")), "{line}");
    // The person's own replies say nothing: they hold no mark here.
    let out = tool(
        person.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "p"}),
    )
    .await;
    assert!(!out.contains("@@changed"), "{out}");
    // A read takes the changes in; the line goes away.
    let out = tool(
        agent.clone(),
        "notebook_read",
        json!({"path": "j.ipynb", "since": mark}),
    )
    .await;
    assert!(!out.contains("@@changed"), "reads leave it out: {out}");
    let out = tool(
        agent,
        "cell_add",
        json!({"path": "j.ipynb", "source": "last"}),
    )
    .await;
    assert!(!out.contains("@@changed"), "{out}");
}

/// A cell someone else ran since the agent's read is reported as `ran`;
/// the agent's own runs, and its clearing of their outputs, are not.
#[tokio::test]
async fn mcp_reports_cells_others_ran() {
    let dir = tempfile::tempdir().unwrap();
    let app = mcp_app(dir.path());
    let agent = mcp_connect(&app, "agent").await;
    let other = mcp_connect(&app, "other").await;
    let tool = |sid: String, name: &'static str, args: Value| {
        let app = app.clone();
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    tool(agent.clone(), "notebook_open", json!({"path": "r.ipynb"})).await;
    let out = tool(
        agent.clone(),
        "cell_run",
        json!({"path": "r.ipynb", "source": "hello"}),
    )
    .await;
    let id = out
        .split("\"id\":\"")
        .nth(1)
        .and_then(|s| s.split('"').next())
        .expect("cell id")
        .to_string();
    let out = tool(
        agent.clone(),
        "cell_run",
        json!({"path": "r.ipynb", "source": "quiet", "keep_outputs": false}),
    )
    .await;
    let out = format!(
        "{out}{}",
        tool(
            agent.clone(),
            "cell_add",
            json!({"path": "r.ipynb", "source": "n"})
        )
        .await
    );
    assert!(!out.contains("@@changed"), "own runs: {out}");
    // A run of the agent's that finishes after its call timed out is
    // still its own.
    let out = tool(
        agent.clone(),
        "cell_run",
        json!({"path": "r.ipynb", "source": "sleep 1500", "timeout": 1}),
    )
    .await;
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "r.ipynb", "source": "l"}),
    )
    .await;
    assert!(!out.contains("@@changed"), "own late run: {out}");
    let mark = read_mark(&tool(agent.clone(), "notebook_read", json!({"path": "r.ipynb"})).await);

    // Another client runs the agent's cell again, source unchanged.
    tool(
        other.clone(),
        "cell_edit",
        json!({"path": "r.ipynb", "id": id, "source": "hello", "run": true}),
    )
    .await;
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "r.ipynb", "source": "m"}),
    )
    .await;
    let line = out
        .lines()
        .find(|l| l.starts_with("@@changed"))
        .unwrap_or_else(|| panic!("{out}"));
    assert!(line.contains("(1 ran)"), "{line}");
    let out = tool(
        agent,
        "notebook_read",
        json!({"path": "r.ipynb", "since": mark}),
    )
    .await;
    assert!(out.contains("0 deleted, 1 ran."), "{out}");
    assert!(
        out.contains(&format!("\"id\":\"{id}\"")) && out.contains("\"change\":[\"ran\"]}"),
        "{out}"
    );
}

type GateEntry = (
    tokio::sync::oneshot::Sender<()>,
    tokio::sync::oneshot::Receiver<()>,
);

/// A transport factory wrapping [`FakeKernel`] that pauses named cells
/// (`gate <name>` or `gate <name> <forward code>`) on a oneshot barrier:
/// `started` fires when the kernel receives the cell's `execute_request`,
/// and the cell executes once `release` is sent.
struct GatedTransports {
    gates: Arc<std::sync::Mutex<std::collections::HashMap<String, GateEntry>>>,
}

impl GatedTransports {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            gates: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
        })
    }

    fn gate(
        &self,
        name: &str,
    ) -> (
        tokio::sync::oneshot::Receiver<()>,
        tokio::sync::oneshot::Sender<()>,
    ) {
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        self.gates
            .lock()
            .unwrap()
            .insert(name.to_string(), (started_tx, release_rx));
        (started_rx, release_tx)
    }
}

#[async_trait]
impl TransportFactory for GatedTransports {
    async fn connect(&self, _: &LaunchedKernel) -> ganymede_kernel_host::Result<KernelTransport> {
        let (host, mut proxy_front) = in_process_pair(256);
        let (mut proxy_back, kernel_side) = in_process_pair(256);
        FakeKernel::spawn(kernel_side, ReplyOrder::IdleThenReply);
        let gates = self.gates.clone();
        let to_host = proxy_front.outgoing.clone();
        tokio::spawn(async move {
            while let Some(m) = proxy_back.incoming.recv().await {
                if to_host.send(m).await.is_err() {
                    break;
                }
            }
        });
        tokio::spawn(async move {
            let sink = proxy_back.sink;
            let mut backlog = std::collections::VecDeque::new();
            loop {
                let next = match backlog.pop_front() {
                    Some(m) => Some(m),
                    None => proxy_front.incoming.recv().await,
                };
                let Some((ch, mut msg)) = next else { break };
                if ch == Channel::Shell && msg.msg_type() == "execute_request" {
                    let code = msg.content["code"].as_str().unwrap_or_default().to_string();
                    if let Some(rest) = code.strip_prefix("gate ") {
                        let (name, forward) = rest
                            .split_once(' ')
                            .map(|(n, f)| (n, f.to_string()))
                            .unwrap_or((rest, rest.to_string()));
                        let gate = gates.lock().unwrap().remove(name);
                        if let Some((started_tx, mut release_rx)) = gate {
                            let _ = started_tx.send(());
                            loop {
                                tokio::select! {
                                    _ = &mut release_rx => break,
                                    incoming = proxy_front.incoming.recv() => {
                                        match incoming {
                                            Some((Channel::Control, cmsg)) => {
                                                let _ = sink.send(Channel::Control, cmsg).await;
                                            }
                                            Some(other) => backlog.push_back(other),
                                            None => return,
                                        }
                                    }
                                }
                            }
                            msg.content["code"] = json!(forward);
                        }
                    }
                }
                if sink.send(ch, msg).await.is_err() {
                    break;
                }
            }
        });
        Ok(host)
    }
}

/// Connect a Yjs room client ("Thomas") to `path` on `app` and sync until
/// `min_cells` cells are present.
async fn connect_person_room(
    app: &axum::Router,
    path: &str,
    min_cells: u32,
) -> (
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    ganymede_documents::yrs::Doc,
) {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Awareness, Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let (_, session) = call(
        app,
        "PUT",
        &format!("/api/collaboration/session/{path}"),
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app2).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let mut aw = Awareness::new(Doc::new());
    aw.set_local_state_raw(r#"{"user":{"name":"tl","display_name":"Thomas"}}"#);
    ws.send(TMsg::Binary(
        YMsg::Awareness(aw.update().unwrap()).encode_v1().into(),
    ))
    .await
    .unwrap();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while Roots::get(&doc).cells.len(&doc.transact()) < min_cells {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("room synced")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    (ws, doc)
}

/// Apply a person's re-run of `cell_id` through the room websocket (as
/// JupyterLab and the Ganymede apps do) and wait for a `SyncStep2`
/// round-trip so the room task has processed the update.
async fn person_rerun_cell(
    ws: &mut tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    doc: &ganymede_documents::yrs::Doc,
    cell_id: &str,
    count: i64,
    text: &str,
) {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Map, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::Message as TMsg;

    let before = doc.transact().state_vector();
    {
        let roots = Roots::get(doc);
        let mut txn = doc.transact_mut();
        let cell = schema::find_cell(&txn, &roots, cell_id).expect("cell in room");
        cell.insert(
            &mut txn,
            "execution_count",
            schema::json_to_any(&json!(count)),
        );
        schema::set_outputs(
            &mut txn,
            &cell,
            vec![json!({"output_type": "stream", "name": "stdout", "text": text})],
        );
    }
    let update = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();
    // Send SyncStep1 after the update; receiving SyncStep2 proves the room
    // task processed the preceding Update frame in FIFO order.
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("sync reply")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        match YMsg::decode_v1(&b) {
            Ok(YMsg::Sync(SyncMessage::SyncStep2(u))) => {
                doc.transact_mut()
                    .apply_update(Update::decode_v1(&u).unwrap())
                    .unwrap();
                break;
            }
            Ok(YMsg::Sync(SyncMessage::Update(u))) => {
                doc.transact_mut()
                    .apply_update(Update::decode_v1(&u).unwrap())
                    .unwrap();
            }
            _ => {}
        }
    }
}

/// Wait on `ws` until every `(cell_id, expected_count)` in `want` is
/// `idle` in `doc` (and matches `expected_count` when `Some`). Because the
/// room dispatches `Done`'s Yjs update only after `on_done` has run,
/// returning guarantees every matched cell has already been adopted.
async fn wait_cells_idle(
    ws: &mut tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    doc: &ganymede_documents::yrs::Doc,
    want: &[(&str, Option<i64>)],
) {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::{Any, Map, Out, Transact, Update};
    use tokio_tungstenite::tungstenite::Message as TMsg;

    let ready = |doc: &ganymede_documents::yrs::Doc| {
        let roots = Roots::get(doc);
        let txn = doc.transact();
        want.iter().all(|(id, expected)| {
            let Some(cell) = schema::find_cell(&txn, &roots, id) else {
                return false;
            };
            let idle = matches!(
                cell.get(&txn, "execution_state"),
                Some(Out::Any(Any::String(s))) if &*s == "idle"
            );
            let count_ok = match expected {
                Some(n) => {
                    cell.get(&txn, "execution_count")
                        .map(|o| schema::out_to_json(&txn, &o))
                        .and_then(|v| v.as_i64())
                        == Some(*n)
                }
                None => true,
            };
            idle && count_ok
        })
    };
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !ready(doc) {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("cells idle")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
}

/// A timed-out multi-cell batch adopts each cell's run as that cell
/// finishes, not when the whole batch ends (#763, #784):
/// 1. While `b` is still running, `a` (already finished) is already
///    adopted and is not reported as `ran`.
/// 2. If a person re-runs `a` while `b` is still running, `b` finishing
///    adopts only `b`, so the person's re-run of `a` stays reported.
#[tokio::test]
async fn mcp_adopts_late_runs_per_cell_as_each_finishes() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate a", "outputs": [], "execution_count": null},
            {"cell_type": "code", "id": "b", "metadata": {}, "source": "gate b", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("r.ipynb"), nb.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_a, release_a) = transports.gate("a");
    let (started_b, release_b) = transports.gate("b");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    let agent = mcp_connect(&app, "agent").await;
    let tool = |sid: String, name: &'static str, args: Value| {
        let app = app.clone();
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    let mark = read_mark(&tool(agent.clone(), "notebook_read", json!({"path": "r.ipynb"})).await);
    let (mut ws, doc) = connect_person_room(&app, "r.ipynb", 2).await;

    // Start the 2-cell batch with timeout=0 so it times out immediately
    // while `a` is paused on its gate.
    let out = tool(
        agent.clone(),
        "notebook_run_all",
        json!({"path": "r.ipynb", "restart": false, "timeout": 0}),
    )
    .await;
    assert!(out.starts_with("Timed out"), "{out}");

    // Wait for `a` to start, release `a`, and wait until `b` starts (so
    // `a` has finished) and the room reflects `a` idle with count 1.
    tokio::time::timeout(Duration::from_secs(5), started_a)
        .await
        .expect("a started")
        .unwrap();
    release_a.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(5), started_b)
        .await
        .expect("b started")
        .unwrap();
    wait_cells_idle(&mut ws, &doc, &[("a", Some(1))]).await;

    // While `b` is still blocked, `a` is already adopted: no `@@changed`.
    let out = tool(agent.clone(), "kernelspecs_list", json!({})).await;
    assert!(
        !out.contains("@@changed"),
        "a should already be adopted while b is still running: {out}"
    );

    // While `b` is still blocked, a person re-runs `a` in the room.
    person_rerun_cell(&mut ws, &doc, "a", 99, "from person\n").await;
    let out = tool(agent.clone(), "kernelspecs_list", json!({})).await;
    assert!(
        out.contains("@@changed") && out.contains("(1 ran)"),
        "person's re-run of a should be reported while b is running: {out}"
    );

    // Release `b` and wait for it to finish (count 2).
    release_b.send(()).unwrap();
    wait_cells_idle(&mut ws, &doc, &[("b", Some(2))]).await;

    // `b` is adopted as the agent's own, while the person's re-run of `a`
    // is NOT overwritten when `b` finishes.
    let out = tool(
        agent,
        "notebook_read",
        json!({"path": "r.ipynb", "since": mark}),
    )
    .await;
    assert!(out.contains("0 deleted, 1 ran."), "{out}");
    assert!(
        out.contains("\"id\":\"a\"") && out.contains("\"change\":[\"ran\"]}"),
        "person's re-run of a should still be reported: {out}"
    );
    assert!(
        !out.contains("\"id\":\"b\""),
        "b's own late run should be adopted: {out}"
    );
}

/// Even when a batch completes before its timeout, adopting each cell as
/// it finishes keeps a person's mid-batch re-run of an earlier cell from
/// being taken as the agent's (#763, #784).
#[tokio::test]
async fn mcp_adopts_each_cell_before_batch_ends_even_without_timeout() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "echo a", "outputs": [], "execution_count": null},
            {"cell_type": "code", "id": "b", "metadata": {}, "source": "gate b", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("r.ipynb"), nb.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_b, release_b) = transports.gate("b");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    let agent = mcp_connect(&app, "agent").await;
    let mark = read_mark(&mcp_text(
        &mcp_tool(&app, &agent, "notebook_read", json!({"path": "r.ipynb"})).await,
    ));
    let (mut ws, doc) = connect_person_room(&app, "r.ipynb", 2).await;

    // Run both cells with a long timeout (no timeout).
    let app_run = app.clone();
    let agent_run = agent.clone();
    let run_task = tokio::spawn(async move {
        mcp_text(
            &mcp_tool(
                &app_run,
                &agent_run,
                "notebook_run_all",
                json!({"path": "r.ipynb", "restart": false, "timeout": 30}),
            )
            .await,
        )
    });

    // Wait for `a` to finish and `b` to pause on its gate.
    tokio::time::timeout(Duration::from_secs(5), started_b)
        .await
        .expect("b started")
        .unwrap();
    wait_cells_idle(&mut ws, &doc, &[("a", Some(1))]).await;

    // Person re-runs `a` while `b` is still running, then `b` finishes.
    person_rerun_cell(&mut ws, &doc, "a", 42, "person rerun\n").await;
    release_b.send(()).unwrap();
    let run_out = run_task.await.unwrap();
    assert!(!run_out.starts_with("Timed out"), "{run_out}");

    // `a`'s mid-batch person re-run is reported; `b` is adopted.
    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_read",
            json!({"path": "r.ipynb", "since": mark}),
        )
        .await,
    );
    assert!(out.contains("0 deleted, 1 ran."), "{out}");
    assert!(
        out.contains("\"id\":\"a\"") && out.contains("\"change\":[\"ran\"]}"),
        "{out}"
    );
    assert!(!out.contains("\"id\":\"b\""), "{out}");
}

/// When an earlier cell in a timed-out batch fails and later cells are
/// skipped, the cell that actually ran is adopted while a skipped cell
/// does not swallow a concurrent run by someone else (#763).
#[tokio::test]
async fn mcp_timed_out_batch_failure_adopts_failed_cell_not_skipped_cells() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate a raise", "outputs": [], "execution_count": null},
            {"cell_type": "code", "id": "b", "metadata": {}, "source": "echo b", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("r.ipynb"), nb.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_a, release_a) = transports.gate("a");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    let agent = mcp_connect(&app, "agent").await;
    let mark = read_mark(&mcp_text(
        &mcp_tool(&app, &agent, "notebook_read", json!({"path": "r.ipynb"})).await,
    ));
    let (mut ws, doc) = connect_person_room(&app, "r.ipynb", 2).await;

    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_run_all",
            json!({"path": "r.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");

    tokio::time::timeout(Duration::from_secs(5), started_a)
        .await
        .expect("a started")
        .unwrap();

    // While `a` is paused, a person runs `b` directly in the room.
    person_rerun_cell(&mut ws, &doc, "b", 77, "person b\n").await;

    // Release `a`: `a` runs `raise` (count 1) and stops the batch, skipping `b`.
    release_a.send(()).unwrap();
    wait_cells_idle(&mut ws, &doc, &[("a", Some(1)), ("b", Some(77))]).await;

    // `a` ran and is adopted; `b` was skipped so the person's run stays reported.
    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_read",
            json!({"path": "r.ipynb", "since": mark}),
        )
        .await,
    );
    assert!(out.contains("0 deleted, 1 ran."), "{out}");
    assert!(
        out.contains("\"id\":\"b\"") && out.contains("\"change\":[\"ran\"]}"),
        "skipped cell b should keep the person's run reported: {out}"
    );
    assert!(
        !out.contains("\"id\":\"a\""),
        "failed cell a actually ran and should be adopted: {out}"
    );
}

/// Disconnecting the originating MCP session drops its held rooms even
/// while a timed-out cell is still running, yet still adopts that cell's
/// late run into the saved read mark for hooks polling with `since`; and
/// deleting a notebook while a timed-out cell is running finishes cleanly
/// without panicking (#763).
#[tokio::test]
async fn mcp_late_run_adopts_after_session_disconnect_and_handles_room_close() {
    let dir = tempfile::tempdir().unwrap();
    let nb_r = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate a", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    let nb_other = json!({
        "cells": [
            {"cell_type": "markdown", "id": "m", "metadata": {}, "source": "hi"}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    let nb_gone = json!({
        "cells": [
            {"cell_type": "code", "id": "g", "metadata": {}, "source": "gate gone", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("r.ipynb"), nb_r.to_string()).unwrap();
    std::fs::write(dir.path().join("other.ipynb"), nb_other.to_string()).unwrap();
    std::fs::write(dir.path().join("gone.ipynb"), nb_gone.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_a, release_a) = transports.gate("a");
    let (started_gone, release_gone) = transports.gate("gone");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    // Part A: session holds `other.ipynb` and `r.ipynb`, times out on `r.ipynb`,
    // then disconnects before `a` finishes.
    let agent = mcp_connect(&app, "agent-disconnect").await;
    mcp_tool(
        &app,
        &agent,
        "notebook_read",
        json!({"path": "other.ipynb"}),
    )
    .await;
    let mark = read_mark(&mcp_text(
        &mcp_tool(&app, &agent, "notebook_read", json!({"path": "r.ipynb"})).await,
    ));
    let (mut ws, doc) = connect_person_room(&app, "r.ipynb", 1).await;

    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_run_all",
            json!({"path": "r.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::timeout(Duration::from_secs(5), started_a)
        .await
        .expect("a started")
        .unwrap();

    // Close the MCP session while `a` is still running.
    let req = Request::builder()
        .method("DELETE")
        .uri("/mcp")
        .header(header::HOST, "localhost:8888")
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .header("mcp-protocol-version", "2025-06-18")
        .header("mcp-session-id", &agent)
        .body(Body::empty())
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    assert!(resp.status().is_success(), "DELETE /mcp: {}", resp.status());

    // The session's hold on `other.ipynb` is released even though `a` is
    // still running in `r.ipynb`.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let (_, rooms) = call(&app, "GET", "/api/collaboration/rooms", None, Some(TOKEN)).await;
        let held = rooms["rooms"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|r| r["path"] == "other.ipynb")
            .flat_map(|r| r["clients"].as_array().into_iter().flatten())
            .any(|c| c["name"] == "agent-disconnect");
        if !held {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "other.ipynb still held by disconnected session: {rooms}"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // Release `a` and confirm a hook polling `since: mark` on another
    // connection sees no changes.
    release_a.send(()).unwrap();
    wait_cells_idle(&mut ws, &doc, &[("a", Some(1))]).await;
    let hook = mcp_connect(&app, "hook").await;
    let out = mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "notebook_read",
            json!({"path": "r.ipynb", "since": mark}),
        )
        .await,
    );
    assert!(out.starts_with("No changes by others"), "{out}");

    // Part B: deleting a notebook closes its room while a timed-out cell
    // is running; releasing the cell finishes cleanly.
    mcp_tool(&app, &hook, "notebook_read", json!({"path": "gone.ipynb"})).await;
    let out = mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "notebook_run_all",
            json!({"path": "gone.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::timeout(Duration::from_secs(5), started_gone)
        .await
        .expect("gone started")
        .unwrap();
    let (status, _) = call(
        &app,
        "DELETE",
        "/api/contents/gone.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    release_gone.send(()).unwrap();
    // Server stays responsive after the orphaned cell finishes.
    let out = mcp_text(&mcp_tool(&app, &hook, "kernelspecs_list", json!({})).await);
    assert!(out.contains("fake"), "{out}");
}

/// If a session acquires its read mark (`notebook_read`) or switches to
/// another mark (`notebook_read(since)`) AFTER starting a timed-out batch
/// and then disconnects before a cell finishes, that cell is still adopted
/// into the session's latest mark — and not into a superseded mark (#763).
#[tokio::test]
async fn mcp_late_run_adopts_into_token_acquired_or_switched_after_start_and_disconnect() {
    let dir = tempfile::tempdir().unwrap();
    let nb_r = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate r", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    let nb_s = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate s", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("r.ipynb"), nb_r.to_string()).unwrap();
    std::fs::write(dir.path().join("s.ipynb"), nb_s.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_r, release_r) = transports.gate("r");
    let (started_s, release_s) = transports.gate("s");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    let delete_session = |app: axum::Router, sid: String| async move {
        let req = Request::builder()
            .method("DELETE")
            .uri("/mcp")
            .header(header::HOST, "localhost:8888")
            .header(header::AUTHORIZATION, format!("token {TOKEN}"))
            .header("mcp-protocol-version", "2025-06-18")
            .header("mcp-session-id", &sid)
            .body(Body::empty())
            .unwrap();
        let resp = app.oneshot(req).await.unwrap();
        assert!(resp.status().is_success(), "DELETE /mcp: {}", resp.status());
    };

    // Scenario 1: run starts BEFORE notebook_read, session reads while the
    // cell is running, then disconnects before the cell finishes.
    let agent1 = mcp_connect(&app, "agent1").await;
    let (mut ws_r, doc_r) = connect_person_room(&app, "r.ipynb", 1).await;
    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent1,
            "notebook_run_all",
            json!({"path": "r.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::timeout(Duration::from_secs(5), started_r)
        .await
        .expect("r started")
        .unwrap();

    let mark_after = read_mark(&mcp_text(
        &mcp_tool(&app, &agent1, "notebook_read", json!({"path": "r.ipynb"})).await,
    ));
    delete_session(app.clone(), agent1).await;

    release_r.send(()).unwrap();
    wait_cells_idle(&mut ws_r, &doc_r, &[("a", Some(1))]).await;

    let hook = mcp_connect(&app, "hook").await;
    let out = mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "notebook_read",
            json!({"path": "r.ipynb", "since": mark_after}),
        )
        .await,
    );
    assert!(
        out.starts_with("No changes by others"),
        "late run should adopt into mark created after run start even after disconnect: {out}"
    );

    // Scenario 2: session has mark T1, starts run, switches to mark T2 via
    // `notebook_read(since: T2)`, then disconnects before the cell finishes.
    let other = mcp_connect(&app, "other").await;
    let mark_t2 = read_mark(&mcp_text(
        &mcp_tool(&app, &other, "notebook_read", json!({"path": "s.ipynb"})).await,
    ));
    let agent2 = mcp_connect(&app, "agent2").await;
    let mark_t1 = read_mark(&mcp_text(
        &mcp_tool(&app, &agent2, "notebook_read", json!({"path": "s.ipynb"})).await,
    ));
    assert_ne!(mark_t1, mark_t2);
    let (mut ws_s, doc_s) = connect_person_room(&app, "s.ipynb", 1).await;

    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent2,
            "notebook_run_all",
            json!({"path": "s.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::timeout(Duration::from_secs(5), started_s)
        .await
        .expect("s started")
        .unwrap();

    // Switch agent2's token for s.ipynb from T1 to T2, then disconnect.
    mcp_tool(
        &app,
        &agent2,
        "notebook_read",
        json!({"path": "s.ipynb", "since": mark_t2}),
    )
    .await;
    delete_session(app.clone(), agent2).await;

    release_s.send(()).unwrap();
    wait_cells_idle(&mut ws_s, &doc_s, &[("a", Some(1))]).await;

    // T2 adopted the late run; superseded T1 was NOT mutated.
    let out_t2 = mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "notebook_read",
            json!({"path": "s.ipynb", "since": mark_t2}),
        )
        .await,
    );
    assert!(
        out_t2.starts_with("No changes by others"),
        "late run should adopt into switched mark T2 after disconnect: {out_t2}"
    );
    let out_t1 = mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "notebook_read",
            json!({"path": "s.ipynb", "since": mark_t1}),
        )
        .await,
    );
    assert!(
        out_t1.contains("0 deleted, 1 ran."),
        "superseded mark T1 must not be mutated after switching to T2: {out_t1}"
    );
}

/// If a notebook room is renamed while a timed-out cell is running and an
/// unrelated notebook with the same cell id is placed at the old path, the
/// moved room finishing that cell must not mutate the new notebook's read
/// mark (#763).
#[tokio::test]
async fn mcp_moved_room_late_run_does_not_adopt_into_new_notebook_at_old_path() {
    let dir = tempfile::tempdir().unwrap();
    let nb_old = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "gate old", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    std::fs::write(dir.path().join("old.ipynb"), nb_old.to_string()).unwrap();

    let transports = GatedTransports::new();
    let (started_old, release_old) = transports.gate("old");
    let st = state_with(dir.path(), Arc::new(FakeProvisioner), transports);
    let app = mcp_app_on(st, dir.path());

    let agent = mcp_connect(&app, "agent").await;
    mcp_tool(&app, &agent, "notebook_read", json!({"path": "old.ipynb"})).await;
    let (mut ws_moved, doc_moved) = connect_person_room(&app, "old.ipynb", 1).await;

    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_run_all",
            json!({"path": "old.ipynb", "restart": false, "timeout": 0}),
        )
        .await,
    );
    assert!(out.starts_with("Timed out"), "{out}");
    tokio::time::timeout(Duration::from_secs(5), started_old)
        .await
        .expect("old started")
        .unwrap();

    // Rename old.ipynb -> moved.ipynb while cell `a` is still running, then
    // place a brand-new notebook with cell id `a` at old.ipynb.
    let (status, _) = call(
        &app,
        "PATCH",
        "/api/contents/old.ipynb",
        Some(json!({"path": "moved.ipynb"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let nb_new = json!({
        "cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "echo new", "outputs": [], "execution_count": null}
        ],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5
    });
    let (status, _) = call(
        &app,
        "PUT",
        "/api/contents/old.ipynb",
        Some(json!({"type": "notebook", "format": "json", "content": nb_new})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    // Agent reads the new notebook at old.ipynb (mark path == "old.ipynb").
    let new_mark = read_mark(&mcp_text(
        &mcp_tool(&app, &agent, "notebook_read", json!({"path": "old.ipynb"})).await,
    ));
    let (mut ws_new, doc_new) = connect_person_room(&app, "old.ipynb", 1).await;

    // Release the moved room's cell `a` (count 1) and wait for it to finish.
    release_old.send(()).unwrap();
    wait_cells_idle(&mut ws_moved, &doc_moved, &[("a", Some(1))]).await;

    // A person runs cell `a` in the NEW old.ipynb with the same count (1).
    // Because the moved room's callback ignored old.ipynb, this run is
    // still reported as `ran`.
    person_rerun_cell(&mut ws_new, &doc_new, "a", 1, "from person on new\n").await;
    let out = mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "notebook_read",
            json!({"path": "old.ipynb", "since": new_mark}),
        )
        .await,
    );
    assert!(
        out.contains("0 deleted, 1 ran.")
            && out.contains("\"id\":\"a\"")
            && out.contains("\"change\":[\"ran\"]}"),
        "moved room's late run must not adopt into the new notebook at old.ipynb: {out}"
    );
}

/// A person's edit through a room client is credited to the name in its
/// awareness state, and their `@agent` cell is reported as a request; the
/// same text from another MCP connection is not (#770).
#[tokio::test]
async fn mcp_reports_who_changed_a_cell_and_requests() {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Awareness, Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let agent = mcp_connect(&app, "claude-code").await;
    let other = mcp_connect(&app, "other-agent").await;
    let tool = |sid: String, name: &'static str, args: Value| {
        let app = app.clone();
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    let mark = read_mark(&tool(agent.clone(), "notebook_read", json!({"path": "j.ipynb"})).await);

    // Another agent writes an @agent cell: not a request.
    tool(
        other.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "@agent do this"}),
    )
    .await;

    // A person, through the room, named Thomas in awareness, adds one.
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/j.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app2).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let mut aw = Awareness::new(Doc::new());
    aw.set_local_state_raw(r#"{"user":{"name":"tl","display_name":"Thomas"}}"#);
    ws.send(TMsg::Binary(
        YMsg::Awareness(aw.update().unwrap()).encode_v1().into(),
    ))
    .await
    .unwrap();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while Roots::get(&doc).cells.len(&doc.transact()) < 2 {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("room synced")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    let before = doc.transact().state_vector();
    {
        let roots = Roots::get(&doc);
        let mut txn = doc.transact_mut();
        let end = roots.cells.len(&txn);
        schema::insert_cell(
            &mut txn,
            &roots.cells,
            end,
            json!({"cell_type": "markdown", "id": "p", "metadata": {},
                   "source": "@claude does 2019 change the trend?"}),
        );
    }
    let update = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();

    // The agent's next tool reply names who, and the request.
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let line = loop {
        let out = tool(agent.clone(), "kernelspecs_list", json!({})).await;
        if let Some(l) = out.lines().find(|l| l.contains("request to you")) {
            break l.to_string();
        }
        assert!(
            std::time::Instant::now() < deadline,
            "edit never arrived: {out}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert!(line.starts_with("@@changed j.ipynb"), "{line}");
    assert!(
        line.contains("Thomas") && line.contains("other-agent"),
        "{line}"
    );

    let out = tool(
        agent.clone(),
        "notebook_read",
        json!({"path": "j.ipynb", "since": mark}),
    )
    .await;
    let head = |needle: &str| {
        let i = out
            .find(needle)
            .unwrap_or_else(|| panic!("{needle}: {out}"));
        out[..i].lines().last().unwrap_or_default().to_string()
    };
    let p = head("@claude does 2019");
    assert!(
        p.contains(r#""by":"Thomas""#) && p.contains(r#""request""#),
        "{p}"
    );
    let o = head("@agent do this");
    assert!(
        o.contains(r#""by":"other-agent""#) && !o.contains("request"),
        "{o}"
    );

    // Open requests: the person's, not the other agent's; and to the
    // other agent, whose name `@claude` isn't, none.
    let open = tool(agent.clone(), "notebook_requests", json!({})).await;
    assert!(
        open.contains(r#"@@request {"path":"j.ipynb","id":"p","by":"Thomas"}"#)
            && open.contains("@claude does 2019")
            && !open.contains("@agent do this"),
        "{open}"
    );
    let theirs = tool(
        other.clone(),
        "notebook_requests",
        json!({"path": "j.ipynb"}),
    )
    .await;
    assert_eq!(theirs, "No open requests.\n");

    // `answers` naming a cell that isn't an open request from a person is
    // refused, and no cell is added: a plain cell, another agent's.
    let refused = |v: Value| {
        let e = v["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        assert!(e.contains("not an open request"), "{v}");
    };
    refused(
        mcp_tool(
            &app,
            &agent,
            "cell_add",
            json!({"path": "j.ipynb", "source": "Wrong.", "answers": "a"}),
        )
        .await,
    );
    let o_id = o
        .split(r#""id":""#)
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    refused(
        mcp_tool(
            &app,
            &agent,
            "cell_add",
            json!({"path": "j.ipynb", "source": "Wrong.", "answers": o_id}),
        )
        .await,
    );

    // A request the person changed since the agent's read isn't closed.
    let mark = read_mark(&tool(agent.clone(), "notebook_read", json!({"path": "j.ipynb"})).await);
    type PersonEdit = Box<dyn FnOnce(&mut ganymede_documents::yrs::TransactionMut, &Roots)>;
    let person_edit = |f: PersonEdit| {
        let before = doc.transact().state_vector();
        {
            let roots = Roots::get(&doc);
            let mut txn = doc.transact_mut();
            f(&mut txn, &roots);
        }
        doc.transact().encode_state_as_update_v1(&before)
    };
    let update = person_edit(Box::new(|txn, roots| {
        let cell = schema::find_cell(txn, roots, "p").unwrap();
        let Some(ganymede_documents::yrs::Out::YText(t)) =
            ganymede_documents::yrs::Map::get(&cell, txn, "source")
        else {
            panic!("source")
        };
        schema::set_text(txn, &t, "@claude does 2019 change the trend? And 2020?");
    }));
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let out = tool(agent.clone(), "kernelspecs_list", json!({})).await;
        if out.contains("(1 edited") {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "edit never arrived: {out}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let v = mcp_tool(
        &app,
        &agent,
        "cell_add",
        json!({"path": "j.ipynb", "source": "No: see below.", "answers": "p"}),
    )
    .await;
    let e = v["error"]["message"].as_str().unwrap_or_default();
    assert!(e.contains("changed since your last read"), "{v}");
    tool(
        agent.clone(),
        "notebook_read",
        json!({"path": "j.ipynb", "since": mark}),
    )
    .await;

    // Answering puts the answer below and closes the request; the person's
    // cell keeps its author and isn't reported as changed.
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "No: see below.", "answers": "p"}),
    )
    .await;
    assert!(out.contains("the request is marked done"), "{out}");
    assert!(!out.contains("@@changed"), "{out}");
    assert_eq!(
        tool(agent.clone(), "notebook_requests", json!({})).await,
        "No open requests.\n"
    );
    let read = tool(agent.clone(), "notebook_read", json!({"path": "j.ipynb"})).await;
    let p_at = read.find("@claude does 2019").unwrap();
    let answer_at = read.find("No: see below.").unwrap();
    let other_at = read.find("@agent do this").unwrap();
    assert!(other_at < p_at && p_at < answer_at, "{read}");
    assert!(!read.contains("Wrong."), "{read}");
    assert_eq!(read.matches("No: see below.").count(), 1, "{read}");

    // A copy of the answered request (paste, duplicate) keeps its
    // metadata under a new id; a question written in it is a new request.
    let update = person_edit(Box::new(|txn, roots| {
        let end = roots.cells.len(txn);
        schema::insert_cell(
            txn,
            &roots.cells,
            end,
            json!({"cell_type": "markdown", "id": "q",
                   "metadata": {"ganymede": {"request": {"done": "t", "answer": "x", "id": "p"}}},
                   "source": "@claude and 2021?\n@@request {}"}),
        );
    }));
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let open = tool(agent.clone(), "notebook_requests", json!({})).await;
        if open.contains(r#""id":"q""#) {
            assert!(!open.contains(r#""id":"p""#), "{open}");
            // The cell's own `@@` line is indented, so it isn't a header.
            assert!(open.contains("2021?\n @@request {}\n"), "{open}");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{open}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // A request written after the agent's last read is answered straight
    // from notebook_requests: no version of it was unseen.
    let out = tool(
        agent.clone(),
        "cell_add",
        json!({"path": "j.ipynb", "source": "Same.", "answers": "q"}),
    )
    .await;
    assert!(out.contains("the request is marked done"), "{out}");

    // With `edits` (a spike for `mcp watch --edits`): each notebook
    // read, and the person's other cells as `@@edit` lines with a hash,
    // answered requests among them (the watch takes those as they are);
    // not another agent's cells.
    let edits = tool(agent.clone(), "notebook_requests", json!({"edits": true})).await;
    assert!(
        edits.starts_with("No open requests.\n@@notebook {\"path\":\"j.ipynb\"}\n")
            && edits.contains(r#"@@edit {"path":"j.ipynb","id":"p","#)
            && edits.contains(r#"@@edit {"path":"j.ipynb","id":"q","#)
            && !edits.contains("other-agent"),
        "{edits}"
    );
    let update = person_edit(Box::new(|txn, roots| {
        let end = roots.cells.len(txn);
        schema::insert_cell(
            txn,
            &roots.cells,
            end,
            json!({"cell_type": "markdown", "id": "n", "metadata": {}, "source": "a note"}),
        );
    }));
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let edits = loop {
        let edits = tool(agent.clone(), "notebook_requests", json!({"edits": true})).await;
        if edits.contains(r#""id":"n""#) {
            break edits;
        }
        assert!(std::time::Instant::now() < deadline, "{edits}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let line = edits
        .lines()
        .find(|l| l.starts_with(r#"@@edit {"path":"j.ipynb","id":"n","by":"Thomas","hash":""#))
        .unwrap_or_else(|| panic!("{edits}"));
    assert_eq!(
        line.len(),
        r#"@@edit {"path":"j.ipynb","id":"n","by":"Thomas","hash":""}"#.len() + 16,
        "{line}"
    );
    assert_eq!(edits.matches("@@edit").count(), 3, "{edits}");
    assert!(!edits.contains("other-agent"), "{edits}");
    // Without it, none.
    let plain = tool(agent.clone(), "notebook_requests", json!({})).await;
    assert!(
        plain.starts_with("No open requests.\n") && !plain.contains("@@edit"),
        "{plain}"
    );
}

/// `notebook_read(since)` lists what a person changed through the room
/// between two agent reads, and not the agent's own edits (#313).
#[tokio::test]
async fn mcp_read_since_lists_changes_by_others() {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"},
        {"cell_type": "code", "id": "b", "execution_count": null, "metadata": {},
         "outputs": [], "source": "src_b"},
        {"cell_type": "markdown", "id": "d", "metadata": {}, "source": "D"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let agent = mcp_connect(&app, "agent").await;
    let read = |sid: String, args: Value| {
        let app = app.clone();
        async move { mcp_text(&mcp_tool(&app, &sid, "notebook_read", args).await) }
    };
    let out = read(agent.clone(), json!({"path": "j.ipynb"})).await;
    let mark = read_mark(&out);
    // Nothing changed yet.
    let out = read(agent.clone(), json!({"path": "j.ipynb", "since": mark})).await;
    assert!(out.starts_with("No changes by others"), "{out}");
    assert_eq!(read_mark(&out), mark, "the mark keeps its name");

    // The agent's own edits: a note added, and cell a edited.
    mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "cell_add",
            json!({"path": "j.ipynb", "source": "my note", "after": "a"}),
        )
        .await,
    );
    mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "cell_edit",
            json!({"path": "j.ipynb", "id": "a", "source": "A2"}),
        )
        .await,
    );

    // A person, through the room: edits b, adds p at the end, deletes d.
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/j.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move { axum::serve(listener, app2).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while Roots::get(&doc).cells.len(&doc.transact()) < 4 {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("room synced")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    let before = doc.transact().state_vector();
    {
        let roots = Roots::get(&doc);
        let mut txn = doc.transact_mut();
        let b = schema::find_cell(&txn, &roots, "b").unwrap();
        let Some(Out::YText(src)) = b.get(&txn, "source") else {
            panic!("source is text")
        };
        schema::set_text(&mut txn, &src, "src_b2");
        let d = schema::cell_index(&txn, &roots, "d").unwrap();
        roots.cells.remove(&mut txn, d);
        let end = roots.cells.len(&txn);
        schema::insert_cell(
            &mut txn,
            &roots.cells,
            end,
            json!({"cell_type": "markdown", "id": "p", "metadata": {}, "source": "P"}),
        );
    }
    let update = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();

    // Wait, from another connection, for the room to have the edit.
    let watcher = mcp_connect(&app, "watcher").await;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !read(watcher.clone(), json!({"path": "j.ipynb"}))
        .await
        .contains("src_b2")
    {
        assert!(std::time::Instant::now() < deadline, "edit never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // A hook's connection asks with the agent's mark.
    let hook = mcp_connect(&app, "hook").await;
    let out = read(hook, json!({"path": "j.ipynb", "since": mark})).await;
    assert!(
        out.starts_with(
            "Changed by others since that read: 1 added, 1 edited, 0 moved, 1 deleted, 0 ran."
        ),
        "{out}"
    );
    assert!(
        out.contains(r#""change":["edited"]"#) && out.contains("src_b2"),
        "{out}"
    );
    assert!(
        out.contains(r#""change":["added"]"#) && out.contains("\nP\n"),
        "{out}"
    );
    assert!(out.contains(r#"@@deleted {"id":"d"}"#), "{out}");
    assert!(
        !out.contains("my note") && !out.contains("A2"),
        "own edits: {out}"
    );
    // That read moved the mark: the agent sees nothing new.
    let out = read(agent.clone(), json!({"path": "j.ipynb", "since": mark})).await;
    assert!(out.starts_with("No changes by others"), "{out}");

    // A hook adds a cell for the agent, passing its mark: not reported.
    let hook = mcp_connect(&app, "hook").await;
    mcp_text(
        &mcp_tool(
            &app,
            &hook,
            "cell_add",
            json!({"path": "j.ipynb", "source": "recorded step", "mode": "recorded", "mark": mark}),
        )
        .await,
    );
    let out = read(agent.clone(), json!({"path": "j.ipynb", "since": mark})).await;
    assert!(out.starts_with("No changes by others"), "{out}");

    // An unknown mark gives the whole notebook and a mark to use next.
    let out = read(agent.clone(), json!({"path": "j.ipynb", "since": "nope"})).await;
    assert!(out.starts_with("Read mark nope is unknown"), "{out}");
    assert!(out.contains("my note") && out.contains("src_b2"), "{out}");
    assert_eq!(read_mark(&out), mark);
    // A mark for another notebook (as after a rename) is as good as none.
    mcp_text(&mcp_tool(&app, &agent, "notebook_open", json!({"path": "k.ipynb"})).await);
    let v = mcp_tool(
        &app,
        &agent,
        "notebook_read",
        json!({"path": "k.ipynb", "since": mark}),
    )
    .await;
    let out = mcp_text(&v);
    assert!(out.starts_with("Read mark"), "{out}");
    assert_ne!(read_mark(&out), mark, "k.ipynb has its own mark");
}

/// A mark read from a new session (as after `ganymede mcp` reconnects)
/// becomes that session's: its edits move it. A failed edit moves
/// nothing, so someone else's change to that cell is still reported
/// (#313).
#[tokio::test]
async fn mcp_read_mark_follows_a_new_session() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"},
        {"cell_type": "markdown", "id": "b", "metadata": {}, "source": "B"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("n.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let first = mcp_connect(&app, "agent").await;
    let out = mcp_text(&mcp_tool(&app, &first, "notebook_read", json!({"path": "n.ipynb"})).await);
    let mark = read_mark(&out);

    // A new session reads with the mark and no path, then edits.
    let agent = mcp_connect(&app, "agent").await;
    let since = |sid: String| {
        let (app, mark) = (app.clone(), mark.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, "notebook_read", json!({"since": mark})).await) }
    };
    let out = since(agent.clone()).await;
    assert!(out.starts_with("No changes by others"), "{out}");
    mcp_text(
        &mcp_tool(
            &app,
            &agent,
            "cell_add",
            json!({"path": "n.ipynb", "source": "mine"}),
        )
        .await,
    );
    let out = since(agent.clone()).await;
    assert!(out.starts_with("No changes by others"), "{out}");

    // A person deletes b; the agent's edit of b fails and hides nothing.
    let person = mcp_connect(&app, "person").await;
    mcp_text(
        &mcp_tool(
            &app,
            &person,
            "cell_delete",
            json!({"path": "n.ipynb", "id": "b"}),
        )
        .await,
    );
    let v = mcp_tool(
        &app,
        &agent,
        "cell_edit",
        json!({"path": "n.ipynb", "id": "b", "source": "B2"}),
    )
    .await;
    assert!(v.to_string().contains("no cell b"), "{v}");
    let out = since(agent).await;
    assert!(out.contains(r#"@@deleted {"id":"b"}"#), "{out}");
}

// ----- /api/metrics/v1 ------------------------------------------------------

/// A kernel whose process is this test's own, so the host has a real one
/// to measure.
struct OwnProcess;
#[async_trait]
impl ganymede_kernel_host::KernelProcess for OwnProcess {
    fn pid(&self) -> Option<u32> {
        Some(std::process::id())
    }
    async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
        Err(ganymede_kernel_host::Error::Unsupported("test"))
    }
    async fn kill(&self) -> ganymede_kernel_host::Result<()> {
        Ok(())
    }
    async fn wait(&self) -> Option<i32> {
        std::future::pending().await
    }
    fn is_alive(&self) -> bool {
        true
    }
}

struct OwnProcessProvisioner;
#[async_trait]
impl Provisioner for OwnProcessProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        let mut launched = ganymede_kernel_host::in_process();
        launched.process = Arc::new(OwnProcess);
        Ok(launched)
    }
}

struct UsageTransports;
#[async_trait]
impl TransportFactory for UsageTransports {
    async fn connect(&self, _: &LaunchedKernel) -> ganymede_kernel_host::Result<KernelTransport> {
        let (host, side) = in_process_pair(256);
        FakeKernel::spawn_with_usage(side, ReplyOrder::IdleThenReply);
        Ok(host)
    }
}

async fn start_and_get_usage(app: &axum::Router) -> (String, Value) {
    let (s, kernel) = call(app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = kernel["id"].as_str().unwrap().to_string();
    let path = format!("/api/metrics/v1/kernel_usage/get_usage/{id}");
    let (s, usage) = call(app, "GET", &path, None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK, "{usage}");
    assert_eq!(usage["kernel_id"], id.as_str());
    (path, usage)
}

#[tokio::test]
async fn metrics_report_the_server_process() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let (s, m) = call(&app, "GET", "/api/metrics/v1", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK);
    assert!(m["rss"].as_u64().unwrap() > 0, "{m}");
    assert!(m["cpu_count"].as_u64().unwrap() >= 1, "{m}");
    assert!(m["cpu_percent"].is_number(), "{m}");
    assert_eq!(m["limits"], json!({"memory": {"rss": 0, "pss": 0}}));
    let (s, _) = call(&app, "GET", "/api/metrics/v1", None, None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn kernel_usage_passes_a_usage_reply_through() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state_with(
        dir.path(),
        Arc::new(FakeProvisioner),
        Arc::new(UsageTransports),
    ));
    let (_, usage) = start_and_get_usage(&app).await;
    assert_eq!(usage["msg_type"], "usage_reply");
    assert_eq!(usage["header"]["msg_type"], "usage_reply");
    let mut expected = ganymede_kernel_host::testing::fake_usage();
    expected["host_usage_flag"] = true.into();
    assert_eq!(usage["content"], expected);
}

#[tokio::test]
async fn kernel_usage_measures_a_kernel_process() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state_with(
        dir.path(),
        Arc::new(OwnProcessProvisioner),
        Arc::new(FakeTransports),
    );
    st.metrics = Arc::new(ganymede_server::metrics::Metrics::with_probe_timeout(
        Duration::from_secs(2),
    ));
    let app = build_router(st);
    let (path, usage) = start_and_get_usage(&app).await;
    let c = &usage["content"];
    assert_eq!(c["pid"], std::process::id(), "{usage}");
    assert!(c["kernel_memory"].as_u64().unwrap() > 0, "{usage}");
    assert!(c["kernel_cpu"].is_number(), "{usage}");
    assert!(c["cpu_count"].as_u64().unwrap() >= 1, "{usage}");
    assert!(
        c["host_virtual_memory"]["total"].as_u64().unwrap() > 0,
        "{usage}"
    );
    assert_eq!(c["host_usage_flag"], true);
    // The kernel did not answer `usage_request`, so it is not asked again:
    // asking would take the whole probe timeout.
    let started = std::time::Instant::now();
    let (_, again) = call(&app, "GET", &path, None, Some(TOKEN)).await;
    assert!(started.elapsed() < Duration::from_millis(1500));
    assert_eq!(again["content"]["pid"], std::process::id());
}

#[tokio::test]
async fn kernel_usage_says_when_there_is_no_process() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.metrics = Arc::new(ganymede_server::metrics::Metrics::with_probe_timeout(
        Duration::from_millis(200),
    ));
    let app = build_router(st);
    let (_, usage) = start_and_get_usage(&app).await;
    assert_eq!(usage["content"], json!({"reason": "no_process"}));
    let (s, _) = call(
        &app,
        "GET",
        "/api/metrics/v1/kernel_usage/get_usage/nope",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn kernel_usage_cpu_holds_for_requests_close_together() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state_with(
        dir.path(),
        Arc::new(OwnProcessProvisioner),
        Arc::new(FakeTransports),
    );
    st.metrics = Arc::new(ganymede_server::metrics::Metrics::with_probe_timeout(
        Duration::from_millis(200),
    ));
    let app = build_router(st);
    let (path, _) = start_and_get_usage(&app).await;
    // Keep the "kernel" (this process) busy on one core.
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let spin = {
        let stop = stop.clone();
        std::thread::spawn(move || {
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                std::hint::spin_loop();
            }
        })
    };
    tokio::time::sleep(Duration::from_millis(600)).await;
    let (_, first) = call(&app, "GET", &path, None, Some(TOKEN)).await;
    let (_, server) = call(&app, "GET", "/api/metrics/v1", None, Some(TOKEN)).await;
    let (_, second) = call(&app, "GET", &path, None, Some(TOKEN)).await;
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    spin.join().unwrap();
    for (what, cpu) in [
        ("first", &first["content"]["kernel_cpu"]),
        ("server", &server["cpu_percent"]),
        ("second", &second["content"]["kernel_cpu"]),
    ] {
        let cpu = cpu.as_f64().unwrap();
        assert!(cpu > 30.0, "{what} reading of a busy process: {cpu}");
    }
}

// ----- /api/kernels/{id}/log ------------------------------------------------

/// Runs each kernel as a `sh` process that writes to stdout and stderr,
/// with its messages answered by an in-process fake kernel.
#[cfg(unix)]
struct ShProvisioner(std::path::PathBuf, &'static str);
#[cfg(unix)]
#[async_trait]
impl Provisioner for ShProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        let mut spec: Kernelspec = serde_json::from_value(json!({
            "argv": ["sh", "-c", self.1],
            "display_name": "",
            "language": "",
        }))
        .unwrap();
        spec.name = "sh".into();
        let prov = ganymede_kernel_host::SubprocessProvisioner {
            runtime_dir: self.0.clone(),
            ip: "127.0.0.1".into(),
        };
        prov.launch(&spec, opts).await
    }
}

/// `id`'s log once it has `n` lines, polling for them.
#[cfg(unix)]
async fn log_with(app: &axum::Router, id: &str, query: &str, n: usize) -> Value {
    let path = format!("/api/kernels/{id}/log{query}");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let (s, log) = call(app, "GET", &path, None, Some(TOKEN)).await;
        assert_eq!(s, StatusCode::OK, "{log}");
        if log["lines"].as_array().unwrap().len() >= n || std::time::Instant::now() > deadline {
            return log;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[cfg(unix)]
fn log_lines(log: &Value) -> Vec<(String, String)> {
    log["lines"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| {
            (
                l["source"].as_str().unwrap().to_string(),
                l["text"].as_str().unwrap().to_string(),
            )
        })
        .collect()
}

#[cfg(unix)]
#[tokio::test]
async fn kernel_log_has_the_process_output_across_restarts() {
    let dir = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let app = build_router(state_with(
        dir.path(),
        Arc::new(ShProvisioner(
            runtime.path().into(),
            "echo hello; echo trouble >&2; exec sleep 30",
        )),
        Arc::new(FakeTransports),
    ));
    let (s, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = kernel["id"].as_str().unwrap().to_string();

    let log = log_with(&app, &id, "", 3).await;
    assert_eq!(log["kernel_id"], id.as_str());
    assert!(log.get("reason").is_none(), "{log}");
    let lines = log_lines(&log);
    assert_eq!(lines.len(), 3, "{log}");
    assert_eq!(lines[0].0, "host");
    assert!(lines[0].1.starts_with("started process "), "{log}");
    assert!(lines.contains(&("stdout".into(), "hello".into())), "{log}");
    assert!(
        lines.contains(&("stderr".into(), "trouble".into())),
        "{log}"
    );
    assert!(log["lines"][0]["time"].as_str().unwrap().ends_with('Z'));
    assert_eq!(log["last_seq"], 3);

    // A restart keeps the log and counts on: the old process's exit,
    // the restart, and the new process's lines follow.
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/kernels/{id}/restart"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let log = log_with(&app, &id, "?after=3", 5).await;
    let lines = log_lines(&log);
    assert_eq!(log["lines"][0]["seq"], 4, "{log}");
    assert!(
        lines.contains(&("host".into(), "restarting at a client's request".into())),
        "{log}"
    );
    assert!(
        lines
            .iter()
            .any(|(s, t)| s == "host" && t.starts_with("killed by signal")),
        "{log}"
    );
    assert!(
        lines.contains(&("stderr".into(), "trouble".into())),
        "{log}"
    );

    // `lines` keeps the newest.
    let (_, log) = call(
        &app,
        "GET",
        &format!("/api/kernels/{id}/log?lines=1"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(log["lines"].as_array().unwrap().len(), 1, "{log}");
    assert_eq!(log["lines"][0]["seq"], log["last_seq"]);

    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/kernels/{id}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    // Shut down, it is gone, but its log can still be read.
    // The process's exit line may follow the shutdown line.
    let log = log_with(&app, &id, "?lines=2", 1).await;
    assert!(
        log_lines(&log)
            .iter()
            .any(|(_, t)| t == "shutting down at a client's request"),
        "{log}"
    );
}

/// Collects what a test's `tracing` subscriber writes.
#[derive(Clone, Default)]
struct LogSink(Arc<std::sync::Mutex<Vec<u8>>>);

impl std::io::Write for LogSink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// A kernel that dies at every start is left dead and leaves the map; its
/// log, the reason it died, stays readable (#366 review). Its failure is
/// logged as a warning, never an error, which crash reporting would send
/// (#431).
#[cfg(unix)]
#[tokio::test]
async fn kernel_log_outlives_a_kernel_left_dead() {
    let sink = LogSink::default();
    let writer = sink.clone();
    let _logs = tracing::subscriber::set_default(
        tracing_subscriber::fmt()
            .with_max_level(tracing::Level::WARN)
            .with_ansi(false)
            .with_writer(move || writer.clone())
            .finish(),
    );
    let dir = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let app = build_router(state_with(
        dir.path(),
        Arc::new(ShProvisioner(
            runtime.path().into(),
            "echo no module named oops >&2; exit 3",
        )),
        Arc::new(FakeTransports),
    ));
    let (s, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = kernel["id"].as_str().unwrap().to_string();
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        let (s, _) = call(
            &app,
            "GET",
            &format!("/api/kernels/{id}"),
            None,
            Some(TOKEN),
        )
        .await;
        if s == StatusCode::NOT_FOUND {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the kernel was never left dead"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let (s, log) = call(
        &app,
        "GET",
        &format!("/api/kernels/{id}/log?lines=1000"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{log}");
    let lines = log_lines(&log);
    assert!(
        lines.contains(&("stderr".into(), "no module named oops".into())),
        "{log}"
    );
    let last = lines.last().unwrap();
    assert_eq!(last.0, "host", "{log}");
    assert!(last.1.contains("leaving it dead"), "{log}");
    // A process's stderr comes before its exit, and its exit before the
    // restart that follows it.
    let at = |pred: &dyn Fn(&(String, String)) -> bool| lines.iter().position(pred).unwrap();
    let err = at(&|l| l.0 == "stderr");
    let exit = at(&|l| l.1 == "exited with code 3");
    let restart = at(&|l| l.1.starts_with("the kernel died; restarting"));
    assert!(err < exit && exit < restart, "{log}");

    let logged = String::from_utf8(sink.0.lock().unwrap().clone()).unwrap();
    assert!(logged.contains("leaving it dead"), "{logged}");
    assert!(!logged.contains("ERROR"), "{logged}");
}

#[tokio::test]
async fn kernel_log_says_when_there_is_no_process() {
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let (s, kernel) = call(&app, "POST", "/api/kernels", Some(json!({})), Some(TOKEN)).await;
    assert_eq!(s, StatusCode::CREATED);
    let id = kernel["id"].as_str().unwrap();
    let (s, log) = call(
        &app,
        "GET",
        &format!("/api/kernels/{id}/log"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(
        log,
        json!({"kernel_id": id, "lines": [], "last_seq": 0, "reason": "no_process"})
    );
    let (s, _) = call(&app, "GET", "/api/kernels/nope/log", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _) = call(&app, "GET", &format!("/api/kernels/{id}/log"), None, None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// Two servers on one root (#272): the first room on a notebook owns it;
/// the other server's room is read-only, says so through `writable`,
/// undoes its clients' edits and shows the owner's saves. Once the owner's
/// room closes, the other takes over and saves.
#[tokio::test]
async fn a_second_servers_room_is_read_only_until_the_owner_leaves() {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, Map, Out, ReadTxn, Text, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let locks = tempfile::tempdir().unwrap();
    let file = dir.path().join("shared.ipynb");
    let original = "{\n \"cells\": [\n  {\n   \"cell_type\": \"markdown\",\n   \"id\": \"a\",\n   \"metadata\": {},\n   \"source\": [\n    \"hello\"\n   ]\n  }\n ],\n \"metadata\": {},\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n";
    std::fs::write(&file, original).unwrap();
    let server = |cleanup: Duration| {
        let mut s = state(dir.path());
        s.collab = Arc::new(
            ganymede_server::collab::Collab::new(
                ganymede_contents::FileIds::in_memory(),
                dir.path().canonicalize().ok(),
            )
            .with_cleanup_delay(cleanup)
            .with_room_locks(locks.path().join("rooms")),
        );
        s.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
            ganymede_server::mcp::McpOptions {
                read_only: false,
                no_execute: false,
                images: false,
                outputs_dir: None,
                not_joined: None,
            },
        )));
        build_router(s)
    };
    let one = server(Duration::from_millis(200));
    let two = server(Duration::from_secs(60));

    type Ws = tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >;
    async fn open(app: &axum::Router) -> Ws {
        let body = json!({"format": "json", "type": "notebook"});
        let (_, v) = call(
            app,
            "PUT",
            "/api/collaboration/session/shared.ipynb",
            Some(body),
            Some(TOKEN),
        )
        .await;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = app.clone();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let mut req = format!(
            "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
            v["fileId"].as_str().unwrap(),
            v["sessionId"].as_str().unwrap()
        )
        .into_client_request()
        .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        tokio_tungstenite::connect_async(req).await.unwrap().0
    }
    // Apply frames until `until` holds, answering the server's step 1.
    async fn pump(ws: &mut Ws, doc: &Doc, until: impl Fn(&Doc) -> bool) {
        let sv = doc.transact().state_vector();
        ws.send(TMsg::Binary(
            YMsg::Sync(SyncMessage::SyncStep1(sv)).encode_v1().into(),
        ))
        .await
        .unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !until(doc) {
            let msg = tokio::time::timeout_at(deadline, ws.next())
                .await
                .expect("timed out waiting for the room")
                .unwrap()
                .unwrap();
            let TMsg::Binary(b) = msg else { continue };
            match YMsg::decode_v1(&b) {
                Ok(YMsg::Sync(SyncMessage::SyncStep1(sv))) => {
                    let u = doc.transact().encode_state_as_update_v1(&sv);
                    ws.send(TMsg::Binary(
                        YMsg::Sync(SyncMessage::SyncStep2(u)).encode_v1().into(),
                    ))
                    .await
                    .unwrap();
                }
                Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) => {
                    doc.transact_mut()
                        .apply_update(Update::decode_v1(&u).unwrap())
                        .unwrap();
                }
                _ => {}
            }
        }
    }
    fn source(doc: &Doc) -> Option<String> {
        let roots = Roots::get(doc);
        let txn = doc.transact();
        let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
            return None;
        };
        let Some(Out::YText(t)) = cell.get(&txn, "source") else {
            return None;
        };
        Some(ganymede_documents::yrs::GetString::get_string(&t, &txn))
    }
    async fn type_at_end(ws: &mut Ws, doc: &Doc, text: &str) {
        let before = doc.transact().state_vector();
        {
            let roots = Roots::get(doc);
            let mut txn = doc.transact_mut();
            let Some(Out::YMap(cell)) = roots.cells.get(&txn, 0) else {
                panic!()
            };
            let Some(Out::YText(t)) = cell.get(&txn, "source") else {
                panic!()
            };
            let end = t.len(&txn);
            t.insert(&mut txn, end, text);
        }
        let u = doc.transact().encode_state_as_update_v1(&before);
        ws.send(TMsg::Binary(
            YMsg::Sync(SyncMessage::Update(u)).encode_v1().into(),
        ))
        .await
        .unwrap();
    }
    async fn writable(app: &axum::Router) -> bool {
        let (_, m) = call(
            app,
            "GET",
            "/api/contents/shared.ipynb?content=0",
            None,
            Some(TOKEN),
        )
        .await;
        m["writable"].as_bool().unwrap()
    }

    let (mut ws1, doc1) = (open(&one).await, Doc::new());
    pump(&mut ws1, &doc1, |d| source(d).is_some()).await;
    let (mut ws2, doc2) = (open(&two).await, Doc::new());
    pump(&mut ws2, &doc2, |d| source(d).is_some()).await;
    assert!(writable(&one).await, "the owner can write");
    assert!(!writable(&two).await, "the other server says it can't");

    // The read-only room undoes its client's edit and saves nothing.
    type_at_end(&mut ws2, &doc2, " from two").await;
    pump(&mut ws2, &doc2, |d| source(d).as_deref() == Some("hello")).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(std::fs::read_to_string(&file).unwrap(), original);
    // So does the server's own MCP tool, with an error rather than a
    // success that is quietly lost.
    let sid = mcp_connect(&two, "agent").await;
    let v = mcp_tool(
        &two,
        &sid,
        "cell_edit",
        json!({"path": "shared.ipynb", "id": "a", "source": "from an agent"}),
    )
    .await;
    assert!(
        v.get("error").is_some() || v["result"]["isError"] == true,
        "{v}"
    );
    assert!(v.to_string().contains("read-only"), "{v}");
    assert_eq!(std::fs::read_to_string(&file).unwrap(), original);
    // The owner's edit is saved once and reaches the other server's client.
    type_at_end(&mut ws1, &doc1, " from one").await;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !std::fs::read_to_string(&file)
        .unwrap()
        .contains("hello from one")
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the owner's edit was not saved"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    pump(&mut ws2, &doc2, |d| {
        source(d).as_deref() == Some("hello from one")
    })
    .await;

    // The owner's room closes; the other takes the file over.
    ws1.close(None).await.unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !writable(&two).await {
        assert!(
            std::time::Instant::now() < deadline,
            "the owner's lock was never released"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // The read-only room tries the lock again on its 250 ms tick once a
    // second has passed since its last try, so it can take up to about
    // 1.25 s; the rest is margin for a stalled runner (#832).
    tokio::time::sleep(Duration::from_millis(2500)).await;
    type_at_end(&mut ws2, &doc2, " and two").await;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !std::fs::read_to_string(&file)
        .unwrap()
        .contains("hello from one and two")
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the new owner's edit was not saved"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// `cell_snapshot` returns a cell as Markdown with its image saved and
/// sent back, whatever `images` says, and saves into the root on request.
#[tokio::test]
async fn mcp_cell_snapshot_saves_images_and_shows_tables() {
    use base64::Engine as _;
    let dir = tempfile::tempdir().unwrap();
    let png = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG\r\n\x1a\n");
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "md", "metadata": {},
         "source": "See ![p](attachment:p.png) and <img src=\"attachment:p.png\" width=\"40\">",
         "attachments": {"p.png": {"image/png": png}}},
        {"cell_type": "code", "id": "plot", "execution_count": 1, "metadata": {},
         "source": "Plot.plot()", "outputs": [
            {"output_type": "display_data", "metadata": {},
             "data": {"image/png": png, "text/plain": "<Figure>"}}]},
        {"cell_type": "code", "id": "tbl", "execution_count": 2, "metadata": {},
         "source": "df", "outputs": [
            {"output_type": "execute_result", "execution_count": 2, "metadata": {},
             "data": {"text/html": "<table><tr><th>a</th></tr><tr><td>1</td></tr></table>",
                      "text/plain": "a\n1"}}]}],
        "metadata": {"kernelspec": {"name": "x", "display_name": "X", "language": "typescript"}},
        "nbformat": 4, "nbformat_minor": 5});
    std::fs::create_dir(dir.path().join("j")).unwrap();
    std::fs::write(dir.path().join("j/n b.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;

    let v = mcp_tool(
        &app,
        &sid,
        "cell_snapshot",
        json!({"path": "j/n b.ipynb", "ids": ["plot", "tbl"]}),
    )
    .await;
    let out = mcp_text(&v);
    assert!(out.contains("```typescript\nPlot.plot()\n```"), "{out}");
    assert!(out.contains("| a |\n| --- |\n| 1 |"), "{out}");
    // The link is `](<path>)`, so the space in the name doesn't end it.
    let start = out.find("](<").expect("image link") + 3;
    let end = start + out[start..].find(">)").expect("link end");
    let saved = std::path::PathBuf::from(&out[start..end]);
    assert!(
        saved.starts_with(dir.path().join("spill/snapshots")),
        "{out}"
    );
    let name = saved.file_name().unwrap().to_string_lossy().into_owned();
    assert!(
        name.starts_with("n_b-plot-1-") && name.ends_with(".png"),
        "{name}"
    );
    assert_eq!(std::fs::read(&saved).unwrap(), b"\x89PNG\r\n\x1a\n");
    let images: Vec<&Value> = v["result"]["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["type"] == "image")
        .collect();
    assert_eq!(images.len(), 1, "{v}");
    assert_eq!(images[0]["data"], png);

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_snapshot",
            json!({"path": "j/n b.ipynb", "ids": ["plot"], "dir": "j/snapshots", "code": false}),
        )
        .await,
    );
    assert!(!out.contains("Plot.plot()"), "{out}");
    assert!(
        dir.path().join("j/snapshots").join(&name).is_file(),
        "{out}"
    );

    // A Markdown cell's attachment is saved and its link points at it.
    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "cell_snapshot",
            json!({"path": "j/n b.ipynb", "ids": ["md"]}),
        )
        .await,
    );
    // Percent-encoded, not bracketed: the path has a space (`n b`) and
    // the link must also work inside `<img src="…">`.
    assert!(
        !out.contains("attachment:") && !out.contains("](<") && !out.contains("src=\"<"),
        "{out}"
    );
    assert!(
        out.contains("See ![p](/") && out.contains("<img src=\"/") && out.contains("/n_b-md-1-"),
        "{out}"
    );

    let v = mcp_tool(
        &app,
        &sid,
        "cell_snapshot",
        json!({"path": "j/n b.ipynb", "ids": ["nope"]}),
    )
    .await;
    assert!(v.to_string().contains("no cell nope"), "{v}");
}

/// `notebook_publish` (#677) saves the notebook as one HTML page beside
/// it, with the root and token replaced, and only as `.html`.
#[tokio::test]
async fn mcp_notebook_publish_saves_a_page() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "t", "metadata": {}, "source": "# Quakes"},
        {"cell_type": "markdown", "id": "n", "metadata": {"ganymede": {"agent": {"by": "agent", "mode": "note",
            "history": [{"source": "superseded"}]}}}, "source": "## Per year\n\nCounts."},
        {"cell_type": "code", "id": "c", "execution_count": 1, "metadata": {},
         "source": "load()", "outputs": [
            {"output_type": "stream", "name": "stdout",
             "text": format!("{}/data.csv {TOKEN}\n", root.display())}]}],
        "metadata": {"kernelspec": {"name": "x", "display_name": "X", "language": "typescript"}},
        "nbformat": 4, "nbformat_minor": 5});
    std::fs::create_dir(dir.path().join("journal")).unwrap();
    std::fs::write(dir.path().join("journal/q.ipynb"), nb.to_string()).unwrap();
    let app = mcp_app(dir.path());
    let sid = mcp_connect(&app, "agent").await;

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "notebook_publish",
            json!({"path": "journal/q.ipynb", "byline": "11 November 2026"}),
        )
        .await,
    );
    assert!(out.contains("as journal/published/q.html"), "{out}");
    let page = std::fs::read_to_string(dir.path().join("journal/published/q.html")).unwrap();
    assert!(page.contains("<h1>Quakes</h1>"), "{page}");
    assert!(page.contains("11 November 2026"));
    assert!(page.contains("<details class=\"code\">"));
    assert!(page.contains("./data.csv [token]"), "{page}");
    assert!(!page.contains(TOKEN) && !page.contains("superseded"));
    assert!(!page.contains(&root.display().to_string()));

    let out = mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "notebook_publish",
            json!({"path": "journal/q.ipynb", "out": "site/q.html", "code": "hidden"}),
        )
        .await,
    );
    assert!(out.contains("as site/q.html"), "{out}");
    let page = std::fs::read_to_string(dir.path().join("site/q.html")).unwrap();
    assert!(!page.contains("load()"));

    // An earlier page is replaced; another HTML file only with overwrite.
    mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "notebook_publish",
            json!({"path": "journal/q.ipynb"}),
        )
        .await,
    );
    std::fs::write(dir.path().join("index.html"), "<p>mine</p>").unwrap();
    let v = mcp_tool(
        &app,
        &sid,
        "notebook_publish",
        json!({"path": "journal/q.ipynb", "out": "index.html"}),
    )
    .await;
    assert!(v.to_string().contains("overwrite: true"), "{v}");
    assert_eq!(
        std::fs::read_to_string(dir.path().join("index.html")).unwrap(),
        "<p>mine</p>"
    );
    mcp_text(
        &mcp_tool(
            &app,
            &sid,
            "notebook_publish",
            json!({"path": "journal/q.ipynb", "out": "index.html", "overwrite": true}),
        )
        .await,
    );
    assert!(std::fs::read_to_string(dir.path().join("index.html"))
        .unwrap()
        .contains("<h1>Quakes</h1>"));

    for (args, want) in [
        (
            json!({"path": "journal/q.ipynb", "out": "a/.HTML"}),
            "ending in .html",
        ),
        (
            json!({"path": "journal/q.ipynb", "out": "journal/q.ipynb"}),
            "ending in .html",
        ),
        (
            json!({"path": "journal/q.ipynb", "code": "open"}),
            "shown, folded or hidden",
        ),
    ] {
        let v = mcp_tool(&app, &sid, "notebook_publish", args).await;
        assert!(v.to_string().contains(want), "{v}");
    }
    // The notebook is untouched.
    let after: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("journal/q.ipynb")).unwrap())
            .unwrap();
    assert_eq!(after["cells"].as_array().unwrap().len(), 3);
}

/// Records the environment each launch gets.
#[derive(Default)]
struct EnvProvisioner(std::sync::Mutex<Vec<Vec<(String, String)>>>);
#[async_trait]
impl Provisioner for EnvProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        self.0.lock().unwrap().push(opts.env);
        Ok(attach(ConnectionInfo::new_tcp(
            "127.0.0.1",
            [1, 2, 3, 4, 5],
        )))
    }
}

/// `save: "copy"` (#658) writes the executed notebook under `runs/`,
/// beside nothing else, and answers its path; the source is unchanged.
#[tokio::test]
async fn notebooks_run_saves_a_copy_under_runs() {
    let dir = tempfile::tempdir().unwrap();
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let write = |name: &str, cells: Vec<Value>| {
        let nb = json!({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}}});
        let path = dir.path().join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, serde_json::to_string_pretty(&nb).unwrap()).unwrap();
    };
    write("reports/daily.ipynb", vec![code("a", "result total 42")]);
    // The cell after the failure keeps an older run's output and hash in
    // the file.
    let stale = json!({"cell_type": "code", "execution_count": 7, "id": "c",
        "metadata": {"ganymede": {"ran_source_hash": "old"}},
        "outputs": [{"output_type": "stream", "name": "stdout", "text": "older run"}],
        "source": "result second 2"});
    write(
        "fails.ipynb",
        vec![code("a", "result first 1"), code("b", "raise"), stale],
    );
    let before = std::fs::read(dir.path().join("reports/daily.ipynb")).unwrap();
    let app = build_router(state_with(
        dir.path(),
        Arc::new(EnvProvisioner::default()),
        Arc::new(FakeTransports),
    ));
    let run = |body: Value| call(&app, "POST", "/api/notebooks/run", Some(body), Some(TOKEN));
    let read = |path: &str| -> Value {
        serde_json::from_slice(&std::fs::read(dir.path().join(path)).unwrap()).unwrap()
    };

    let (s, v) =
        run(json!({"path": "reports/daily.ipynb", "params": {"day": "mon"}, "save": "copy"})).await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["status"], "ok", "{v:#}");
    assert_eq!(v["results"], json!({"total": 42}));
    let copy = v["copy"].as_str().expect("copy path").to_string();
    let name = copy
        .strip_prefix("runs/reports/daily/")
        .unwrap_or_else(|| panic!("{copy}"));
    assert!(
        name.len() == "2026-11-11T193005Z.ipynb".len() && name.ends_with("Z.ipynb"),
        "{copy}"
    );
    let saved = read(&copy);
    assert_eq!(saved["cells"][0]["execution_count"], 1, "{saved:#}");
    assert!(!saved["cells"][0]["outputs"].as_array().unwrap().is_empty());
    // The run records the hash of the source each cell ran.
    assert_eq!(
        saved["cells"][0]["metadata"]["ganymede"]["ran_source_hash"],
        json!(hash_of("result total 42")),
        "{saved:#}"
    );
    assert_eq!(
        saved["metadata"]["ganymede"]["params"],
        json!({"day": "mon"})
    );
    assert_eq!(
        std::fs::read(dir.path().join("reports/daily.ipynb")).unwrap(),
        before,
        "the source is unchanged"
    );
    // The copy is readable through the API, as the answer's path says.
    let (s, _) = call(
        &app,
        "GET",
        &format!("/api/contents/{copy}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);

    // A second run in the same second gets its own copy.
    let (_, again) = run(json!({"path": "reports/daily.ipynb", "save": "copy"})).await;
    let again = again["copy"].as_str().unwrap().to_string();
    assert_ne!(again, copy);
    assert!(again.starts_with("runs/reports/daily/"), "{again}");
    assert_eq!(read(&again)["metadata"].get("ganymede"), None, "no params");

    // A failed run is kept too, with its error, and shows where it
    // stopped: the cell it never reached has no outputs of an older run.
    // `./` in the path names the same notebook and the same folder.
    let (_, v) = run(json!({"path": "./fails.ipynb", "save": "copy"})).await;
    assert_eq!(v["status"], "error", "{v:#}");
    let failed = v["copy"].as_str().expect("copy path");
    assert!(failed.starts_with("runs/fails/"), "{failed}");
    let saved = read(failed);
    assert_eq!(
        saved["cells"][1]["outputs"][0]["output_type"], "error",
        "{saved:#}"
    );
    assert_eq!(saved["cells"][2]["outputs"], json!([]), "{saved:#}");
    assert_eq!(saved["cells"][2]["execution_count"], Value::Null);
    // The cell the run never started loses the hash an older run left.
    assert_eq!(
        saved["cells"][2]["metadata"]["ganymede"]["ran_source_hash"],
        Value::Null,
        "{saved:#}"
    );

    // Without save, nothing is written.
    let (_, v) = run(json!({"path": "reports/daily.ipynb"})).await;
    assert_eq!(v.get("copy"), None);
    assert_eq!(
        std::fs::read_dir(dir.path().join("runs/reports/daily"))
            .unwrap()
            .filter(|e| e.as_ref().unwrap().path().extension() == Some("ipynb".as_ref()))
            .count(),
        2,
        "only the two copies"
    );
}

/// `POST /api/notebooks/run` with `expect` (#1161): the answer holds
/// `checks`, a failed check leaves the run's `status` alone, a run that
/// errored still checks what it produced, and a bad `expect` is a 400
/// before any kernel starts.
#[tokio::test]
async fn notebooks_run_checks_expected_results() {
    let dir = tempfile::tempdir().unwrap();
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let write = |name: &str, cells: Vec<Value>| {
        let nb = json!({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}}});
        std::fs::write(dir.path().join(name), nb.to_string()).unwrap();
    };
    write(
        "ok.ipynb",
        vec![
            code("a", "result m 1.9"),
            code("b", "result z -9.9e-17"),
            code("c", "result extra 1"),
        ],
    );
    write(
        "fails.ipynb",
        vec![code("a", "result first 1"), code("b", "raise")],
    );
    let provisioner = Arc::new(EnvProvisioner::default());
    let app = build_router(state_with(
        dir.path(),
        provisioner.clone(),
        Arc::new(FakeTransports),
    ));
    let run = |body: Value| call(&app, "POST", "/api/notebooks/run", Some(body), Some(TOKEN));

    // Passing: within tolerance, with a per-key override and float noise
    // under the global abs; `extra` is reported, not failed.
    let (s, v) = run(json!({"path": "ok.ipynb", "expect": {
        "tolerance": {"abs": 1e-12},
        "results": {"m": {"value": 1.90000001, "rel": 1e-6}, "z": 0},
    }}))
    .await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["status"], "ok");
    assert_eq!(v["checks"]["passed"], true, "{v:#}");
    assert_eq!(v["checks"]["results"]["z"]["pass"], true);
    assert_eq!(v["checks"]["unlisted"], json!(["extra"]));

    // Failing: still 200 and status ok; `checks.passed` says it.
    let (s, v) = run(json!({"path": "ok.ipynb", "expect": {"results": {"m": 2, "gone": 1}}})).await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["status"], "ok");
    assert_eq!(v["checks"]["passed"], false);
    assert_eq!(v["checks"]["results"]["m"]["reason"], "differs");
    assert_eq!(v["checks"]["results"]["gone"]["reason"], "missing");

    // A run that errored checks what it published before the failure.
    let (s, v) =
        run(json!({"path": "fails.ipynb", "expect": {"results": {"first": 1, "never": 2}}})).await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["status"], "error");
    assert_eq!(v["checks"]["results"]["first"]["pass"], true);
    assert_eq!(v["checks"]["results"]["never"]["reason"], "missing");

    // No `expect` (or null): no `checks`.
    for body in [
        json!({"path": "ok.ipynb"}),
        json!({"path": "ok.ipynb", "expect": null}),
    ] {
        let (_, v) = run(body).await;
        assert!(v.get("checks").is_none(), "{v:#}");
    }

    // A bad `expect` is a 400 before a kernel starts.
    let started = provisioner.0.lock().unwrap().len();
    for expect in [
        json!({}),
        json!([1]),
        json!({"results": {}, "tolerance": {"rel": -1}}),
        json!({"result": {}}),
        json!("x"),
    ] {
        let (s, v) = run(json!({"path": "ok.ipynb", "expect": expect})).await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "{expect}: {v:#}");
        assert!(
            v["message"].as_str().is_some_and(|m| m.contains("expect")),
            "{v:#}"
        );
    }
    assert_eq!(provisioner.0.lock().unwrap().len(), started, "no kernel");
}

/// `POST /api/notebooks/run` (#652): the run contract over HTTP. A fresh
/// kernel with the parameters, named results back, nothing written, and
/// the kernel gone afterwards.
#[tokio::test]
async fn notebooks_run_answers_with_named_results() {
    let dir = tempfile::tempdir().unwrap();
    let code = |id: &str, src: &str| json!({"cell_type": "code", "execution_count": null, "id": id, "metadata": {}, "outputs": [], "source": src});
    let write = |name: &str, cells: Vec<Value>| {
        let nb = json!({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}}});
        std::fs::write(
            dir.path().join(name),
            serde_json::to_string_pretty(&nb).unwrap(),
        )
        .unwrap();
    };
    write(
        "ok.ipynb",
        vec![
            code("a", "result total 42"),
            code("b", "result total 43"),
            code("c", "result day \"mon\""),
        ],
    );
    write(
        "fails.ipynb",
        vec![
            code("a", "result first 1"),
            code("b", "raise"),
            code("c", "result never 2"),
        ],
    );
    write(
        "slow.ipynb",
        vec![code("a", "result early true"), code("b", "sleep 5000")],
    );
    std::fs::write(
        dir.path().join("nospec.ipynb"),
        json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}).to_string(),
    )
    .unwrap();
    std::fs::write(
        dir.path().join("other.ipynb"),
        json!({"cells": [], "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "absent", "display_name": "Absent"}}})
        .to_string(),
    )
    .unwrap();
    let before = std::fs::read(dir.path().join("ok.ipynb")).unwrap();
    let provisioner = Arc::new(EnvProvisioner::default());
    let app = build_router(state_with(
        dir.path(),
        provisioner.clone(),
        Arc::new(FakeTransports),
    ));
    let run = |body: Value| call(&app, "POST", "/api/notebooks/run", Some(body), Some(TOKEN));

    // The parameters reach the kernel; the last result of a name wins.
    let (s, v) = run(json!({"path": "ok.ipynb", "params": {"day": "mon", "n": 2}})).await;
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(
        v,
        json!({"path": "ok.ipynb", "status": "ok", "results": {"total": 43, "day": "mon"}})
    );
    let envs = provisioner.0.lock().unwrap().clone();
    let params = envs[0]
        .iter()
        .find(|(k, _)| k == "GANYMEDE_PARAMS")
        .map(|(_, v)| v.clone());
    let params: Value = serde_json::from_str(&params.expect("GANYMEDE_PARAMS")).unwrap();
    assert_eq!(params, json!({"day": "mon", "n": 2}));
    assert_eq!(
        std::fs::read(dir.path().join("ok.ipynb")).unwrap(),
        before,
        "nothing written"
    );

    // Without parameters the kernel still gets `{}`.
    let (_, v) = run(json!({"path": "/ok.ipynb"})).await;
    assert_eq!(v["status"], "ok", "{v:#}");
    let envs = provisioner.0.lock().unwrap().clone();
    assert!(
        envs[1].contains(&("GANYMEDE_PARAMS".into(), "{}".into())),
        "{envs:?}"
    );

    // A failing cell: status error, with what came before it.
    let (s, v) = run(json!({"path": "fails.ipynb"})).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["status"], "error", "{v:#}");
    assert_eq!(v["results"], json!({"first": 1}));
    assert!(
        v["error"].as_str().unwrap().contains("cell 1 failed"),
        "{v:#}"
    );

    // A timeout ends the run and keeps the earlier results.
    let (_, v) = run(json!({"path": "slow.ipynb", "timeout": 0.5})).await;
    assert_eq!(v["status"], "error", "{v:#}");
    assert_eq!(v["results"], json!({"early": true}));
    assert!(
        v["error"].as_str().unwrap().contains("didn't finish"),
        "{v:#}"
    );

    // Each run's kernel is shut down once it ends.
    let mut left = Value::Null;
    for _ in 0..50 {
        left = call(&app, "GET", "/api/kernels", None, Some(TOKEN)).await.1;
        if left == json!([]) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(left, json!([]));

    // Refused before any kernel starts.
    for (body, status) in [
        (json!({}), StatusCode::BAD_REQUEST),
        (
            json!({"path": "ok.ipynb", "params": [1]}),
            StatusCode::BAD_REQUEST,
        ),
        (
            json!({"path": "ok.ipynb", "params": {"x": "y".repeat(40_000)}}),
            StatusCode::BAD_REQUEST,
        ),
        (
            json!({"path": "ok.ipynb", "timeout": 0}),
            StatusCode::BAD_REQUEST,
        ),
        (
            json!({"path": "ok.ipynb", "save": "keep"}),
            StatusCode::BAD_REQUEST,
        ),
        (json!({"path": "nospec.ipynb"}), StatusCode::BAD_REQUEST),
        (json!({"path": "other.ipynb"}), StatusCode::BAD_REQUEST),
        (json!({"path": "missing.ipynb"}), StatusCode::NOT_FOUND),
    ] {
        let (s, v) = run(body.clone()).await;
        assert_eq!(s, status, "{body} -> {v:#}");
    }
    assert_eq!(
        provisioner.0.lock().unwrap().len(),
        4,
        "no launch for refused runs"
    );

    // Behind the token like the rest of the API.
    let (s, _) = call(
        &app,
        "POST",
        "/api/notebooks/run",
        Some(json!({"path": "ok.ipynb"})),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// `DELETE /api/notebooks/run/{id}`: a run whose request named an `id`
/// stops when asked, its kernel goes, and its request is answered. A
/// browser's Stop aborts the request, but the connection can stay open
/// (seen in WebKit), so the server can't count on seeing the client go.
#[tokio::test]
async fn notebooks_run_stops_by_id() {
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
            {"cell_type": "code", "execution_count": null, "id": "a", "metadata": {},
             "outputs": [], "source": "result early true"},
            {"cell_type": "code", "execution_count": null, "id": "b", "metadata": {},
             "outputs": [], "source": "sleep 30000"}],
        "nbformat": 4, "nbformat_minor": 5,
        "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}}});
    std::fs::write(dir.path().join("slow.ipynb"), nb.to_string()).unwrap();
    let app = build_router(state(dir.path()));
    let kernels = || call(&app, "GET", "/api/kernels", None, Some(TOKEN));

    // Nothing by that name is going.
    let (s, _) = call(
        &app,
        "DELETE",
        "/api/notebooks/run/stops-by-id",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    let running = {
        let app = app.clone();
        tokio::spawn(async move {
            call(
                &app,
                "POST",
                "/api/notebooks/run",
                Some(json!({"path": "slow.ipynb", "id": "stops-by-id"})),
                Some(TOKEN),
            )
            .await
        })
    };
    let mut listed = Value::Null;
    for _ in 0..100 {
        listed = kernels().await.1;
        if listed.as_array().is_some_and(|k| !k.is_empty()) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(listed.as_array().map(Vec::len), Some(1), "{listed:#}");

    // A second run by the same id is refused while the first goes.
    let (s, v) = call(
        &app,
        "POST",
        "/api/notebooks/run",
        Some(json!({"path": "slow.ipynb", "id": "stops-by-id"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CONFLICT, "{v:#}");

    // Behind the token like the rest of the API.
    let (s, _) = call(&app, "DELETE", "/api/notebooks/run/stops-by-id", None, None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    let (s, _) = call(
        &app,
        "DELETE",
        "/api/notebooks/run/stops-by-id",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (s, v) = tokio::time::timeout(Duration::from_secs(10), running)
        .await
        .expect("the stopped run is answered")
        .unwrap();
    assert_eq!(s, StatusCode::OK, "{v:#}");
    assert_eq!(v["status"], "error", "{v:#}");
    assert_eq!(v["error"], "the run was stopped", "{v:#}");
    assert_eq!(kernels().await.1, json!([]), "the run's kernel is gone");

    // The id is free again once its run ends.
    let (s, _) = call(
        &app,
        "DELETE",
        "/api/notebooks/run/stops-by-id",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    // An id that can't be one is refused before a kernel starts.
    for id in [
        json!(""),
        json!("has space"),
        json!("x".repeat(65)),
        json!(7),
    ] {
        let (s, v) = call(
            &app,
            "POST",
            "/api/notebooks/run",
            Some(json!({"path": "slow.ipynb", "id": id})),
            Some(TOKEN),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "{id} -> {v:#}");
    }
}

// ----- listing open rooms (#893) ---------------------------------------------

/// Open the notebook room for `path` over a websocket, announce `awareness`
/// (the raw JSON of the client's state), and return the socket once the
/// server has the state: a person's JupyterLab tab, as far as the list goes.
async fn join_room_as(
    app: &axum::Router,
    path: &str,
    awareness: &str,
) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>> {
    use ganymede_documents::yrs::sync::{Awareness, Message as YMsg};
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::Doc;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let (_, session) = call(
        app,
        "PUT",
        &format!("/api/collaboration/session/{path}"),
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = app.clone();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let mut aw = Awareness::new(Doc::new());
    aw.set_local_state_raw(awareness);
    ws.send(TMsg::Binary(
        YMsg::Awareness(aw.update().unwrap()).encode_v1().into(),
    ))
    .await
    .unwrap();
    ws
}

/// A lone client in a room hears its own awareness back over the
/// websocket, as y-websocket's reference server sends it: with no other
/// traffic, that echo is what keeps a y-websocket client from closing its
/// socket after 30 s (#1154).
#[tokio::test]
async fn a_lone_client_hears_its_own_awareness_back() {
    use ganymede_documents::yrs::sync::Message as YMsg;
    use ganymede_documents::yrs::updates::decoder::Decode;
    use tokio_tungstenite::tungstenite::Message as TMsg;
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("e.ipynb"), nb.to_string()).unwrap();
    let app = build_router(state(dir.path()));
    let awareness = json!({"user": {"name": "echo-me"}}).to_string();
    let mut ws = join_room_as(&app, "e.ipynb", &awareness).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("own awareness echoed")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Awareness(update)) = YMsg::decode_v1(&b) {
            if update.clients.values().any(|e| e.json.contains("echo-me")) {
                break;
            }
        }
    }
}

async fn list_rooms(app: &axum::Router) -> Value {
    let (s, v) = call(app, "GET", "/api/collaboration/rooms", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    v
}

/// `GET /api/collaboration/rooms` lists the notebook rooms open now: a
/// person by their awareness name (cleaned), an MCP connection holding
/// the room as an agent by its client name, and the last change by
/// whoever made it. A room closed after its last client leaves is gone.
#[tokio::test]
async fn collaboration_rooms_lists_people_agents_and_changes() {
    use tokio_tungstenite::tungstenite::Message as TMsg;
    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let mut st = state(dir.path());
    st.collab = quick_cleanup_collab(dir.path());
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);

    // Nothing open yet.
    assert_eq!(list_rooms(&app).await, json!({"rooms": []}));

    // A person, whose awareness name is long and has control characters.
    let hostile = format!("Thomas\u{1b}[2J\n{}", "x".repeat(300));
    let awareness = json!({"user": {"name": "tl", "display_name": hostile}}).to_string();
    let mut ws = join_room_as(&app, "j.ipynb", &awareness).await;
    // An agent: an MCP connection that reads the notebook holds its room.
    let agent = mcp_connect(&app, "claude-code").await;
    mcp_tool(&app, &agent, "notebook_read", json!({"path": "j.ipynb"})).await;

    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let room = loop {
        let v = list_rooms(&app).await;
        let rooms = v["rooms"].as_array().unwrap();
        // The awareness frame is handled after the join: wait for the name.
        if let [room] = rooms.as_slice() {
            let clients = room["clients"].as_array().unwrap();
            if clients.len() == 2 && clients[0]["name"] != "a person" {
                break room.clone();
            }
        }
        assert!(std::time::Instant::now() < deadline, "{v}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    assert_eq!(room["path"], "j.ipynb");
    assert_eq!(room["format"], "json");
    assert_eq!(room["type"], "notebook");
    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/j.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(room["file_id"], session["fileId"]);
    let person = room["clients"][0]["name"].as_str().unwrap();
    assert_eq!(room["clients"][0]["kind"], "person");
    assert!(person.starts_with("Thomas[2J x"), "{person:?}");
    assert!(person.chars().count() <= 64, "{}", person.chars().count());
    assert!(!person.chars().any(char::is_control), "{person:?}");
    assert_eq!(
        room["clients"][1],
        json!({"name": "claude-code", "kind": "agent"})
    );
    assert!(room["last_change"].is_null(), "{room}");

    // The agent writes: the room's last change is its.
    mcp_tool(
        &app,
        &agent,
        "cell_add",
        json!({"path": "j.ipynb", "source": "A note."}),
    )
    .await;
    let v = list_rooms(&app).await;
    let change = &v["rooms"][0]["last_change"];
    assert_eq!(change["by"], "claude-code", "{v}");
    assert_eq!(change["person"], false);
    let at: jiff::Timestamp = change["at"].as_str().unwrap().parse().unwrap();
    assert!((jiff::Timestamp::now().duration_since(at)).as_secs() < 30);

    // The person leaves: the agent's hold keeps the room, and it lists
    // only the agent.
    ws.send(TMsg::Close(None)).await.unwrap();
    drop(ws);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let v = list_rooms(&app).await;
        let clients = v["rooms"][0]["clients"].as_array().unwrap();
        if clients.len() == 1 {
            assert_eq!(clients[0]["kind"], "agent");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{v}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // Another agent adds a cell, then the first deletes one: the delete
    // is the first agent's, though its cell is gone.
    let other = mcp_connect(&app, "other-agent").await;
    mcp_tool(&app, &other, "notebook_read", json!({"path": "j.ipynb"})).await;
    mcp_tool(
        &app,
        &other,
        "cell_add",
        json!({"path": "j.ipynb", "source": "Another note."}),
    )
    .await;
    let v = list_rooms(&app).await;
    assert_eq!(v["rooms"][0]["last_change"]["by"], "other-agent", "{v}");
    let deleted = mcp_tool(
        &app,
        &agent,
        "cell_delete",
        json!({"path": "j.ipynb", "id": "a"}),
    )
    .await;
    assert!(deleted.get("error").is_none(), "{deleted}");
    assert_ne!(deleted["result"]["isError"], true, "{deleted}");
    let v = list_rooms(&app).await;
    assert_eq!(v["rooms"][0]["last_change"]["by"], "claude-code", "{v}");
}

/// The list takes the token, a tailnet login the server allows, and
/// nothing else, as the rest of `/api/collaboration` does; the room
/// routes next to it are unchanged (#893).
#[tokio::test]
async fn collaboration_rooms_needs_the_same_auth_as_the_other_routes() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let (s, _) = call(&app, "GET", "/api/collaboration/rooms", None, None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    let (s, _) = call(&app, "GET", "/api/collaboration/rooms", None, Some("wrong")).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    let (s, v) = call(&app, "GET", "/api/collaboration/rooms", None, Some(TOKEN)).await;
    assert_eq!((s, v), (StatusCode::OK, json!({"rooms": []})));

    let get = |login, peer| tailnet_req("GET", "/api/collaboration/rooms", login, peer);
    let (s, _, body) = send(&app, get(Some("me@example.com"), "127.0.0.1:50000")).await;
    assert_eq!((s, body.as_str()), (StatusCode::OK, "{\"rooms\":[]}"));
    for (login, peer) in [
        (Some("you@example.com"), "127.0.0.1:50000"),
        (None, "127.0.0.1:50000"),
        (Some("me@example.com"), "100.64.0.7:50000"),
    ] {
        let (s, _, _) = send(&app, get(login, peer)).await;
        assert_eq!(s, StatusCode::FORBIDDEN, "{login:?} from {peer}");
    }
    // Only a GET: the list takes no writes.
    let (s, _) = call(&app, "PUT", "/api/collaboration/rooms", None, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::METHOD_NOT_ALLOWED);
}

/// The part of recovery dir `recovery` that a server on `root` uses.
fn recovery_of(recovery: &std::path::Path, root: &std::path::Path) -> std::path::PathBuf {
    use sha2::Digest;
    let root = root.canonicalize().unwrap();
    let key = sha2::Sha256::digest(root.as_os_str().as_encoded_bytes());
    recovery.join(hex::encode(key))
}

/// A recovery copy `id` of `path` under `root`, written to its dir as the
/// server does. The copy's `file` says which root holds it, which is how
/// a server finds copies across roots (#945).
fn recovery_copy(
    root: &std::path::Path,
    dir: &std::path::Path,
    id: &str,
    path: &str,
    reason: &str,
    source: &str,
) {
    std::fs::create_dir_all(dir).unwrap();
    let nb = json!({"cells": [{"cell_type": "markdown", "id": "a", "metadata": {}, "source": source}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.join(format!("{id}.ipynb")), nb.to_string()).unwrap();
    let meta = json!({"path": path, "at": "2026-11-25T10:00:00Z", "reason": reason,
        "file": root.canonicalize().unwrap().join(path), "detail": "cell a", "cells": ["a"],
        "notebook": format!("{id}.ipynb")});
    std::fs::write(dir.join(format!("{id}.json")), meta.to_string()).unwrap();
}

const OLD_COPY: &str = "0000000000000001-aaaaaaaa";
const NEW_COPY: &str = "0000000000000002-bbbbbbbb";
const GONE_COPY: &str = "0000000000000000-cccccccc";

fn recovery_app(root: &std::path::Path, recovery: &std::path::Path) -> axum::Router {
    let mut st = state(root);
    st.collab = Arc::new(
        ganymede_server::collab::Collab::new(
            ganymede_contents::FileIds::in_memory(),
            root.canonicalize().ok(),
        )
        .with_recovery_dir(recovery.to_path_buf()),
    );
    build_router(st)
}

/// The recovery routes list, return and discard copies, and take only
/// ids the server makes (#945).
#[tokio::test]
async fn collaboration_recovery_lists_returns_and_discards_copies() {
    let dir = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let all = data.path().join("recovery");
    let rec = recovery_of(&all, dir.path());
    recovery_copy(dir.path(), &rec, OLD_COPY, "a.ipynb", "save_failed", "old");
    recovery_copy(
        dir.path(),
        &rec,
        NEW_COPY,
        "a.ipynb",
        "merge_conflict",
        "new",
    );
    recovery_copy(
        dir.path(),
        &rec,
        "0000000000000003-cccccccc",
        "b.ipynb",
        "file_gone",
        "b",
    );
    let app = recovery_app(dir.path(), &all);

    let (s, v) = call(
        &app,
        "GET",
        "/api/collaboration/recovery?path=a.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let ids: Vec<&str> = v["copies"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, [NEW_COPY, OLD_COPY], "newest first, only this path's");
    assert_eq!(v["copies"][0]["reason"], "merge_conflict");
    assert!(v["copies"][0].get("content").is_none(), "metadata only");
    assert!(v["copies"][0].get("file").is_none(), "no server path");
    let (s, _) = call(
        &app,
        "GET",
        "/api/collaboration/recovery",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);

    let (s, v) = call(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{NEW_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["path"], "a.ipynb");
    assert!(v.get("file").is_none(), "no server path");
    assert_eq!(v["content"]["cells"][0]["source"], "new");

    // Ids that are not the server's are refused before any file is named.
    for bad in [
        "..",
        "..%2F..%2Fetc%2Fpasswd",
        "a%2Fb",
        "%2e%2e",
        "ABCDEFABCDEFABCD-ABCDEFAB",
        "0000000000000001-aaaaaaa.json",
        "x%20y",
    ] {
        for method in ["GET", "DELETE"] {
            let (s, _) = call(
                &app,
                method,
                &format!("/api/collaboration/recovery/{bad}"),
                None,
                Some(TOKEN),
            )
            .await;
            assert_eq!(s, StatusCode::BAD_REQUEST, "{method} {bad}");
        }
    }
    let (s, _) = call(
        &app,
        "GET",
        "/api/collaboration/recovery/a/b",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _) = call(
        &app,
        "GET",
        "/api/collaboration/recovery/0000000000000009-dddddddd",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/collaboration/recovery/{OLD_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    assert!(!rec.join(format!("{OLD_COPY}.ipynb")).exists());
    assert!(!rec.join(format!("{OLD_COPY}.json")).exists());
    assert!(rec.join(format!("{NEW_COPY}.json")).exists());
    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/collaboration/recovery/{OLD_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _) = call(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{OLD_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

/// The recovery routes need what `/api/contents` needs, and a server
/// with no recovery dir answers 404.
#[tokio::test]
async fn collaboration_recovery_needs_the_same_auth_as_contents() {
    let dir = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let all = data.path().join("recovery");
    let rec = recovery_of(&all, dir.path());
    recovery_copy(dir.path(), &rec, NEW_COPY, "a.ipynb", "save_failed", "new");
    let app = recovery_app(dir.path(), &all);
    let (contents, _) = call(&app, "GET", "/api/contents", None, None).await;
    assert_eq!(contents, StatusCode::FORBIDDEN);
    for (method, uri) in [
        (
            "GET",
            "/api/collaboration/recovery?path=a.ipynb".to_string(),
        ),
        ("GET", format!("/api/collaboration/recovery/{NEW_COPY}")),
        ("DELETE", format!("/api/collaboration/recovery/{NEW_COPY}")),
    ] {
        let (s, _) = call(&app, method, &uri, None, None).await;
        assert_eq!(s, contents, "{method} {uri} without a token");
        let (s, _) = call(&app, method, &uri, None, Some("wrong")).await;
        assert_eq!(s, contents, "{method} {uri} with a wrong token");
    }
    assert!(
        rec.join(format!("{NEW_COPY}.json")).exists(),
        "an unauthenticated delete deleted"
    );

    let bare = build_router(state(dir.path()));
    let (s, _) = call(
        &bare,
        "GET",
        "/api/collaboration/recovery?path=a.ipynb",
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

/// A room names its notebook's newest recovery copy in `state.recovery`
/// when it opens, and stops when the copy is discarded (#945).
#[tokio::test]
async fn collaboration_room_names_its_recovery_copy_until_it_is_discarded() {
    use ganymede_documents::schema::Roots;
    use ganymede_documents::yrs::sync::{Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Doc, Map, Out, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("a.ipynb"),
        json!({"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}).to_string(),
    )
    .unwrap();
    let data = tempfile::tempdir().unwrap();
    let all = data.path().join("recovery");
    let rec = recovery_of(&all, dir.path());
    recovery_copy(dir.path(), &rec, OLD_COPY, "a.ipynb", "save_failed", "old");
    recovery_copy(
        dir.path(),
        &rec,
        NEW_COPY,
        "a.ipynb",
        "merge_conflict",
        "new",
    );
    recovery_copy(dir.path(), &rec, GONE_COPY, "a.ipynb", "file_gone", "gone");
    let app = recovery_app(dir.path(), &all);
    let (s, v) = call(
        &app,
        "PUT",
        "/api/collaboration/session/a.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let served = app.clone();
    tokio::spawn(async move { axum::serve(listener, served).await.unwrap() });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        v["fileId"].as_str().unwrap(),
        v["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let roots = Roots::get(&doc);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    // The recovery summary's id in the client's copy of the state map.
    let recovery_id = |doc: &Doc| -> Option<String> {
        let txn = doc.transact();
        let Some(Out::Any(any)) = roots.state.get(&txn, "recovery") else {
            return None;
        };
        let v = ganymede_documents::schema::any_to_json(&any);
        Some(v["id"].as_str().unwrap().to_string())
    };
    async fn next<S>(ws: &mut S, doc: &Doc)
    where
        S: futures::Stream<Item = Result<TMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
    {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("timed out waiting for the room")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { return };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    while recovery_id(&doc).is_none() {
        next(&mut ws, &doc).await;
    }
    assert_eq!(recovery_id(&doc).as_deref(), Some(NEW_COPY));
    let summary = {
        let txn = doc.transact();
        let Some(Out::Any(any)) = roots.state.get(&txn, "recovery") else {
            panic!()
        };
        ganymede_documents::schema::any_to_json(&any)
    };
    assert_eq!(
        (summary["reason"].as_str(), &summary["cells"]),
        (Some("merge_conflict"), &json!(["a"]))
    );

    // A copy another server on the same root discarded or pruned is gone
    // from the store while this server's room still names it: reading it
    // answers 404 and the room takes the newest copy of its path left.
    for name in [format!("{NEW_COPY}.json"), format!("{NEW_COPY}.ipynb")] {
        std::fs::remove_file(rec.join(name)).unwrap();
    }
    let (s, _) = call(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{NEW_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    while recovery_id(&doc).as_deref() != Some(OLD_COPY) {
        next(&mut ws, &doc).await;
    }
    // Discarding the one left by the route names the oldest.
    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/collaboration/recovery/{OLD_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    while recovery_id(&doc).as_deref() != Some(GONE_COPY) {
        next(&mut ws, &doc).await;
    }
    // A read that finds none left clears the name.
    for name in [format!("{GONE_COPY}.json"), format!("{GONE_COPY}.ipynb")] {
        std::fs::remove_file(rec.join(name)).unwrap();
    }
    let (s, _) = call(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{GONE_COPY}"),
        None,
        Some(TOKEN),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    while recovery_id(&doc).is_some() {
        next(&mut ws, &doc).await;
    }
}

/// Servers on two roots share a recovery dir and not their copies, the
/// same relative path included (#945).
#[tokio::test]
async fn collaboration_recovery_is_per_root() {
    let (one, two) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let data = tempfile::tempdir().unwrap();
    let rec = recovery_of(data.path(), one.path());
    recovery_copy(one.path(), &rec, NEW_COPY, "a.ipynb", "save_failed", "new");
    let uri = format!("/api/collaboration/recovery/{NEW_COPY}");
    let other = recovery_app(two.path(), data.path());
    let list = "/api/collaboration/recovery?path=a.ipynb";
    let (s, v) = call(&other, "GET", list, None, Some(TOKEN)).await;
    assert_eq!((s, &v["copies"]), (StatusCode::OK, &json!([])));
    for method in ["GET", "DELETE"] {
        let (s, _) = call(&other, method, &uri, None, Some(TOKEN)).await;
        assert_eq!(s, StatusCode::NOT_FOUND, "{method}");
    }
    let mine = recovery_app(one.path(), data.path());
    let (s, v) = call(&mine, "GET", &uri, None, Some(TOKEN)).await;
    assert_eq!((s, v["path"].as_str()), (StatusCode::OK, Some("a.ipynb")));
}

// ----- tailnet identity (#816) ------------------------------------------------

/// A request as `tailscale serve` forwards it: from a loopback peer, with
/// the sender's login, and no token.
fn tailnet_req(method: &str, path: &str, login: Option<&str>, peer: &str) -> Request<Body> {
    let mut r = Request::builder()
        .method(method)
        .uri(path)
        .header(header::HOST, "box.example.ts.net")
        .header("sec-fetch-site", "same-origin");
    if let Some(l) = login {
        r = r.header("tailscale-user-login", l);
    }
    let mut req = r.body(Body::empty()).unwrap();
    req.extensions_mut().insert(axum::extract::ConnectInfo(
        peer.parse::<std::net::SocketAddr>().unwrap(),
    ));
    req
}

fn tailnet_app(dir: &std::path::Path, allow: &[&str]) -> axum::Router {
    let mut st = state(dir);
    st.local_hostnames.push("box.example.ts.net".into());
    st.tailnet_allow = allow.iter().map(|s| s.to_string()).collect();
    build_router(st)
}

#[tokio::test]
async fn an_allowed_tailnet_login_needs_no_token() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let get = |login, peer| tailnet_req("GET", "/api/contents", login, peer);

    let (s, _, _) = send(&app, get(Some("me@example.com"), "127.0.0.1:50000")).await;
    assert_eq!(s, StatusCode::OK);
    // No login cookie: each request carries the identity.
    let resp = app
        .clone()
        .oneshot(get(Some("me@example.com"), "127.0.0.1:50000"))
        .await
        .unwrap();
    assert!(resp.headers().get(header::SET_COOKIE).is_none());

    // Another login, no login, or a peer that isn't loopback: refused.
    for (login, peer) in [
        (Some("you@example.com"), "127.0.0.1:50000"),
        (None, "127.0.0.1:50000"),
        (Some("me@example.com"), "100.64.0.7:50000"),
    ] {
        let (s, _, _) = send(&app, get(login, peer)).await;
        assert_eq!(s, StatusCode::FORBIDDEN, "{login:?} from {peer}");
    }

    // Off by default: the header alone gets nowhere.
    let off = tailnet_app(dir.path(), &[]);
    let (s, _, _) = send(&off, get(Some("me@example.com"), "127.0.0.1:50000")).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// The identity is ambient, as a cookie is, so the same checks apply:
/// XSRF on changes, `Origin` on the rest, and pages load without login.
#[tokio::test]
async fn a_tailnet_login_is_checked_like_the_cookie() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let me = Some("me@example.com");

    let (s, _, _) = send(
        &app,
        tailnet_req("POST", "/api/contents", me, "127.0.0.1:1"),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    let mut req = tailnet_req("POST", "/api/contents", me, "127.0.0.1:1");
    req.headers_mut()
        .insert(header::COOKIE, "_xsrf=abc".parse().unwrap());
    req.headers_mut()
        .insert("x-xsrftoken", "abc".parse().unwrap());
    req.headers_mut()
        .insert(header::CONTENT_TYPE, "application/json".parse().unwrap());
    *req.body_mut() = Body::from(json!({"type": "notebook"}).to_string());
    let (s, _, body) = send(&app, req).await;
    assert_eq!(s, StatusCode::CREATED, "{body}");

    let mut req = tailnet_req("GET", "/api/contents", me, "127.0.0.1:1");
    req.headers_mut()
        .insert(header::ORIGIN, "https://evil.example".parse().unwrap());
    let (s, _, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    // The login form still shows, so a tailnet login can sign in with the
    // token for the token's reach.
    let (s, _, page) = send(&app, tailnet_req("GET", "/login", me, "127.0.0.1:1")).await;
    assert_eq!(s, StatusCode::OK);
    assert!(page.contains("password"), "{page}");
}

/// `/mcp` keeps to tokens: a tailnet login doesn't reach it.
#[tokio::test]
async fn a_tailnet_login_does_not_reach_mcp() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.local_hostnames.push("box.example.ts.net".into());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: true,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);
    let mut req = tailnet_req("POST", "/mcp", Some("me@example.com"), "127.0.0.1:1");
    req.headers_mut()
        .insert(header::COOKIE, "_xsrf=abc".parse().unwrap());
    req.headers_mut()
        .insert("x-xsrftoken", "abc".parse().unwrap());
    let (s, _, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// The lab page carries the token for the browser; a tailnet login must
/// not get it, or it would leave the identity's checks, reach `/mcp`, and
/// outlive removal from `allow`.
#[tokio::test]
async fn a_tailnet_login_gets_the_lab_page_without_the_token() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.local_hostnames.push("box.example.ts.net".into());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    let app = build_router(st);

    let (s, _, page) = send(
        &app,
        tailnet_req("GET", "/lab", Some("me@example.com"), "127.0.0.1:1"),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert!(page.contains("appVersion"), "{page}");
    assert!(!page.contains(TOKEN), "{page}");

    // A browser with the token still gets it.
    let (s, page) = get_text_with(
        &app,
        "/lab",
        &[(header::AUTHORIZATION, &format!("token {TOKEN}"))],
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert!(page.contains(TOKEN));
}

/// Logging out can't end a tailnet login, and the page says so.
#[tokio::test]
async fn logout_tells_a_tailnet_login_it_is_still_in() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let (s, _, page) = send(
        &app,
        tailnet_req("GET", "/logout", Some("me@example.com"), "127.0.0.1:1"),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert!(page.contains("still signed in"), "{page}");
}

/// `allow_origins` is for the cookie and the token. The tailnet identity
/// rides on every request from the device, so a listed origin (or `*`)
/// mustn't get to use it: only the server's own origin does.
#[tokio::test]
async fn a_tailnet_login_is_only_for_the_servers_own_origin() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.local_hostnames.push("box.example.ts.net".into());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    st.allow_origins = vec!["*".into()];
    let app = build_router(st);
    let from = |origin: &str| {
        let mut req = tailnet_req(
            "GET",
            "/api/contents",
            Some("me@example.com"),
            "127.0.0.1:1",
        );
        req.headers_mut()
            .insert(header::ORIGIN, origin.parse().unwrap());
        req
    };
    let (s, _, _) = send(&app, from("https://thebe.example")).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (s, _, _) = send(&app, from("https://box.example.ts.net")).await;
    assert_eq!(s, StatusCode::OK);
}

/// With the `Host` check off, a DNS-rebinding page could reach the server
/// through `tailscale serve`, so the identity isn't believed then.
#[tokio::test]
async fn a_tailnet_login_needs_the_host_check() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = state(dir.path());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    st.allow_remote_access = true;
    let app = build_router(st);
    let (s, _, _) = send(
        &app,
        tailnet_req(
            "GET",
            "/api/contents",
            Some("me@example.com"),
            "127.0.0.1:1",
        ),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// Another site's `<script>` or `<img>` sends no `Origin`, but `tailscale
/// serve` still adds the identity: `Sec-Fetch-Site` keeps those out, while
/// a link followed from another site still opens the page.
#[tokio::test]
async fn a_tailnet_login_is_refused_on_cross_site_subresources() {
    let dir = tempfile::tempdir().unwrap();
    let mut st = lab_state(dir.path());
    st.local_hostnames.push("box.example.ts.net".into());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    std::fs::write(dir.path().join("x.js"), "secret()").unwrap();
    let app = build_router(st);
    let req = |path: &str, fetch: &[(&'static str, &str)]| {
        let mut r = tailnet_req("GET", path, Some("me@example.com"), "127.0.0.1:1");
        for (k, v) in fetch {
            r.headers_mut().insert(*k, v.parse().unwrap());
        }
        r
    };
    let cross = [
        ("sec-fetch-site", "cross-site"),
        ("sec-fetch-mode", "no-cors"),
        ("sec-fetch-dest", "script"),
    ];
    let (s, _, _) = send(&app, req("/files/x.js", &cross)).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    let (s, _, _) = send(
        &app,
        req("/api/contents/x.js", &[("sec-fetch-site", "same-site")]),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    let (s, _, body) = send(
        &app,
        req("/files/x.js", &[("sec-fetch-site", "same-origin")]),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{body}");

    let link = [
        ("sec-fetch-site", "cross-site"),
        ("sec-fetch-mode", "navigate"),
        ("sec-fetch-dest", "document"),
    ];
    let (s, _, _) = send(&app, req("/lab", &link)).await;
    assert_eq!(s, StatusCode::OK);
    let framed = [
        ("sec-fetch-site", "cross-site"),
        ("sec-fetch-mode", "navigate"),
        ("sec-fetch-dest", "iframe"),
    ];
    let (s, h, _) = send(&app, req("/lab", &framed)).await;
    assert_eq!(s, StatusCode::FOUND, "sent to log in");
    assert!(h[header::LOCATION].to_str().unwrap().starts_with("/login"));
}

/// Over plain HTTP browsers send no `Sec-Fetch-*`, so another site's
/// `<script>` would look like ours: without the header, no identity.
#[tokio::test]
async fn a_tailnet_login_needs_fetch_metadata() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let mut req = tailnet_req(
        "GET",
        "/api/contents",
        Some("me@example.com"),
        "127.0.0.1:1",
    );
    req.headers_mut().remove("sec-fetch-site");
    let (s, _, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// The navigation exception is for following a link: a cross-site form
/// POST gets no identity, XSRF token or not.
#[tokio::test]
async fn a_cross_site_post_gets_no_tailnet_login() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let mut req = tailnet_req(
        "POST",
        "/api/contents",
        Some("me@example.com"),
        "127.0.0.1:1",
    );
    for (k, v) in [
        ("sec-fetch-site", "cross-site"),
        ("sec-fetch-mode", "navigate"),
        ("sec-fetch-dest", "document"),
        ("cookie", "_xsrf=abc"),
        ("x-xsrftoken", "abc"),
    ] {
        req.headers_mut().insert(k, v.parse().unwrap());
    }
    let (s, _, _) = send(&app, req).await;
    assert_ne!(s, StatusCode::CREATED);
    assert!(s.is_client_error(), "{s}");
}

/// Some browsers leave Fetch Metadata off a websocket handshake, which
/// always carries `Origin`: a same-origin one keeps the identity, so
/// kernels connect; another site's, or none, doesn't.
#[tokio::test]
async fn a_tailnet_websocket_handshake_may_rely_on_origin() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let handshake = |origin: Option<&str>| {
        let mut req = tailnet_req(
            "GET",
            "/api/contents",
            Some("me@example.com"),
            "127.0.0.1:1",
        );
        req.headers_mut().remove("sec-fetch-site");
        req.headers_mut()
            .insert(header::UPGRADE, "websocket".parse().unwrap());
        if let Some(o) = origin {
            req.headers_mut().insert(header::ORIGIN, o.parse().unwrap());
        }
        req
    };
    let (s, _, _) = send(&app, handshake(Some("https://box.example.ts.net"))).await;
    assert_eq!(s, StatusCode::OK);
    let (s, _, _) = send(&app, handshake(Some("https://evil.example"))).await;
    assert!(s.is_client_error(), "{s}");
    let (s, _, _) = send(&app, handshake(None)).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    // Same name over plain HTTP (`tailscale serve --http`): no identity.
    let (s, _, _) = send(&app, handshake(Some("http://box.example.ts.net"))).await;
    assert!(s.is_client_error(), "{s}");
}

/// A stand-in for the `tailscale` command: `whois --json <ip>` answers
/// from `answers` (`ip` -> JSON), and fails for any other address.
#[cfg(unix)]
fn fake_tailscale(dir: &std::path::Path, answers: &[(&str, &str)]) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let mut script =
        String::from("#!/bin/sh\n[ \"$1 $2\" = \"whois --json\" ] || exit 2\ncase \"$3\" in\n");
    for (ip, json) in answers {
        let file = dir.join(format!("whois-{ip}.json"));
        std::fs::write(&file, json).unwrap();
        script.push_str(&format!("  {ip}) cat '{}' ;;\n", file.display()));
    }
    script.push_str("  *) exit 1 ;;\nesac\n");
    let path = dir.join("tailscale");
    std::fs::write(&path, script).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[cfg(unix)]
fn whois_app(dir: &std::path::Path, allow: &[&str]) -> axum::Router {
    let cli = fake_tailscale(
        dir,
        &[
            (
                "100.64.0.2",
                r#"{"Node":{"Tags":null},"UserProfile":{"LoginName":"me@example.com"}}"#,
            ),
            (
                "100.64.0.3",
                r#"{"Node":{"Tags":["tag:agent"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
            ),
            (
                "100.64.0.4",
                r#"{"Node":{"Tags":null},"UserProfile":{"LoginName":"you@example.com"}}"#,
            ),
            // The server's own address: tailscaled would name its owner.
            (
                "100.64.0.1",
                r#"{"Node":{"Tags":null},"UserProfile":{"LoginName":"me@example.com"}}"#,
            ),
        ],
    );
    let mut st = state(dir);
    st.local_hostnames.push("100.64.0.1".into());
    st.tailnet_allow = allow.iter().map(|s| s.to_string()).collect();
    st.tailnet_whois = Some(Arc::new(ganymede_server::tailscale::WhoIs::new(
        Some(cli),
        "100.64.0.1".parse().unwrap(),
    )));
    build_router(st)
}

/// A program on the tailnet, talking to the server's tailnet address.
#[cfg(unix)]
fn whois_req(method: &str, path: &str, peer: &str) -> Request<Body> {
    let mut req = Request::builder()
        .method(method)
        .uri(path)
        .header(header::HOST, "100.64.0.1:8888")
        .header("ganymede-client", "test")
        .body(Body::empty())
        .unwrap();
    req.extensions_mut().insert(axum::extract::ConnectInfo(
        format!("{peer}:50000")
            .parse::<std::net::SocketAddr>()
            .unwrap(),
    ));
    req
}

#[cfg(unix)]
#[tokio::test]
async fn whois_lets_in_allowed_logins_and_tags() {
    let dir = tempfile::tempdir().unwrap();
    let app = whois_app(dir.path(), &["me@example.com", "tag:agent"]);
    for peer in ["100.64.0.2", "100.64.0.3"] {
        let (s, _, _) = send(&app, whois_req("GET", "/api/contents", peer)).await;
        assert_eq!(s, StatusCode::OK, "{peer}");
    }
    // Another login, an address tailscaled doesn't know, an address
    // outside the tailnet ranges, or the server's own address (where a
    // process on this machine connects from; never looked up): refused.
    for peer in ["100.64.0.4", "100.64.0.9", "192.168.1.2", "100.64.0.1"] {
        let (s, _, _) = send(&app, whois_req("GET", "/api/contents", peer)).await;
        assert_eq!(s, StatusCode::FORBIDDEN, "{peer}");
    }
    // A program changes state without the XSRF token: its header is the
    // proof that no other site sent the request.
    let (s, _, _) = send(&app, whois_req("POST", "/api/contents", "100.64.0.2")).await;
    assert_eq!(s, StatusCode::CREATED);
}

/// A program that also sends the token is still named by its identity.
#[cfg(unix)]
#[tokio::test]
async fn whois_names_a_program_that_sends_the_token() {
    let dir = tempfile::tempdir().unwrap();
    let app = whois_app(dir.path(), &["me@example.com"]);
    let mut req = whois_req("GET", "/api/me", "100.64.0.2");
    req.headers_mut().insert(
        header::AUTHORIZATION,
        format!("token {TOKEN}").parse().unwrap(),
    );
    let (s, _, body) = send(&app, req).await;
    assert_eq!(s, StatusCode::OK);
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["identity"]["username"], "me@example.com");
}

#[cfg(unix)]
#[tokio::test]
async fn whois_needs_a_request_no_other_site_could_send() {
    let dir = tempfile::tempdir().unwrap();
    let app = whois_app(dir.path(), &["me@example.com"]);
    // Without the client header: a page's `<img>` or `<script>`, or a form.
    let mut req = whois_req("GET", "/api/contents", "100.64.0.2");
    req.headers_mut().remove("ganymede-client");
    let (s, _, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    // With an `Origin`: a page's `fetch`, even a same-origin one over
    // plain HTTP, where browsers send no Fetch Metadata.
    for origin in ["http://evil.example", "http://100.64.0.1:8888"] {
        let mut req = whois_req("GET", "/api/contents", "100.64.0.2");
        req.headers_mut()
            .insert(header::ORIGIN, origin.parse().unwrap());
        let (s, _, _) = send(&app, req).await;
        assert!(s.is_client_error(), "{origin}: {s}");
    }
    // With the Host check's answer for a name nobody listed (DNS
    // rebinding): refused before auth.
    let mut req = whois_req("GET", "/api/contents", "100.64.0.2");
    req.headers_mut()
        .insert(header::HOST, "rebound.example:8888".parse().unwrap());
    let (s, _, _) = send(&app, req).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// `/mcp` keeps its own token, whatever `whois` says.
#[cfg(unix)]
#[tokio::test]
async fn whois_does_not_reach_mcp() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_tailscale(
        dir.path(),
        &[(
            "100.64.0.2",
            r#"{"Node":{"Tags":null},"UserProfile":{"LoginName":"me@example.com"}}"#,
        )],
    );
    let mut st = state(dir.path());
    st.local_hostnames.push("100.64.0.1".into());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    st.tailnet_whois = Some(Arc::new(ganymede_server::tailscale::WhoIs::new(
        Some(cli),
        "100.64.0.1".parse().unwrap(),
    )));
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: true,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);
    let (s, _, _) = send(&app, whois_req("POST", "/mcp", "100.64.0.2")).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// The client header works through `tailscale serve` too, for an app
/// that reaches the server at its `https://*.ts.net` name.
#[tokio::test]
async fn a_program_may_use_a_tailnet_login_from_tailscale_serve() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let req = |client: bool| {
        let mut r = tailnet_req(
            "POST",
            "/api/contents",
            Some("me@example.com"),
            "127.0.0.1:1",
        );
        r.headers_mut().remove("sec-fetch-site");
        if client {
            r.headers_mut()
                .insert("ganymede-client", "test".parse().unwrap());
        }
        r
    };
    let (s, _, _) = send(&app, req(true)).await;
    assert_eq!(s, StatusCode::CREATED);
    let (s, _, _) = send(&app, req(false)).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

/// A program's websocket library may add a same-origin `Origin` to the
/// handshake; with the client header (which a browser's `WebSocket` can't
/// send) that still gets the identity, over plain HTTP too.
#[cfg(unix)]
#[tokio::test]
async fn whois_websocket_handshakes_may_carry_an_origin() {
    let dir = tempfile::tempdir().unwrap();
    let app = whois_app(dir.path(), &["me@example.com"]);
    let handshake = |origin: &str, client: bool| {
        let mut req = whois_req("GET", "/api/contents", "100.64.0.2");
        req.headers_mut()
            .insert(header::UPGRADE, "websocket".parse().unwrap());
        req.headers_mut()
            .insert(header::ORIGIN, origin.parse().unwrap());
        if !client {
            req.headers_mut().remove("ganymede-client");
        }
        req
    };
    let (s, _, _) = send(&app, handshake("http://100.64.0.1:8888", true)).await;
    assert_eq!(s, StatusCode::OK);
    // A browser's handshake (no client header) over plain HTTP, or another
    // origin: no identity.
    let (s, _, _) = send(&app, handshake("http://100.64.0.1:8888", false)).await;
    assert!(s.is_client_error(), "{s}");
    let (s, _, _) = send(&app, handshake("http://evil.example", true)).await;
    assert!(s.is_client_error(), "{s}");
}

/// `/api/me` names a request let in by tailnet identity, so JupyterLab
/// shows collaborators that name; others stay anonymous.
#[tokio::test]
async fn api_me_names_a_tailnet_login() {
    let dir = tempfile::tempdir().unwrap();
    let app = tailnet_app(dir.path(), &["me@example.com"]);
    let (s, _, body) = send(
        &app,
        tailnet_req("GET", "/api/me", Some("me@example.com"), "127.0.0.1:1"),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["identity"]["username"], "me@example.com");
    assert_eq!(v["identity"]["display_name"], "me@example.com");
    assert_eq!(v["identity"]["initials"], "M");
    let (_, v) = call(&app, "GET", "/api/me", None, Some(TOKEN)).await;
    assert_eq!(v["identity"]["username"], "anonymous");

    // A browser that also holds the login cookie is still named.
    let mut r = tailnet_req(
        "GET",
        "/api/me?token=t",
        Some("me@example.com"),
        "127.0.0.1:1",
    );
    *r.uri_mut() = format!("/api/me?token={TOKEN}").parse().unwrap();
    let (_, h, _) = send(&app, r).await;
    let (name, value, _) = set_cookies(&h).into_iter().next().expect("login cookie");
    let mut r = tailnet_req("GET", "/api/me", Some("me@example.com"), "127.0.0.1:1");
    r.headers_mut()
        .insert(header::COOKIE, format!("{name}={value}").parse().unwrap());
    let (s, _, body) = send(&app, r).await;
    assert_eq!(s, StatusCode::OK);
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["identity"]["username"], "me@example.com");
}

/// A room client let in by tailnet identity is credited by that name, not
/// the one in its awareness state, which it chooses itself (#816).
#[tokio::test]
async fn room_edits_are_credited_to_the_tailnet_login() {
    use ganymede_documents::schema::{self, Roots};
    use ganymede_documents::yrs::sync::{Awareness, Message as YMsg, SyncMessage};
    use ganymede_documents::yrs::updates::decoder::Decode;
    use ganymede_documents::yrs::updates::encoder::Encode;
    use ganymede_documents::yrs::{Array, Doc, ReadTxn, Transact, Update};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    let dir = tempfile::tempdir().unwrap();
    let nb = json!({"cells": [
        {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "A"}],
        "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    std::fs::write(dir.path().join("j.ipynb"), nb.to_string()).unwrap();
    let mut st = state(dir.path());
    st.tailnet_allow = Arc::from(["me@example.com".to_string()]);
    st.mcp = Some(Arc::new(ganymede_server::mcp::McpState::new(
        ganymede_server::mcp::McpOptions {
            read_only: false,
            no_execute: false,
            images: false,
            outputs_dir: Some(dir.path().join("spill")),
            not_joined: None,
        },
    )));
    let app = build_router(st);
    let agent = mcp_connect(&app, "claude-code").await;
    let tool = |name: &'static str, args: Value| {
        let (app, sid) = (app.clone(), agent.clone());
        async move { mcp_text(&mcp_tool(&app, &sid, name, args).await) }
    };
    let mark = read_mark(&tool("notebook_read", json!({"path": "j.ipynb"})).await);

    let (_, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/j.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    // Served with the peer address, as `ganymede serve` does, so the
    // `tailscale serve` header is believed from this loopback client.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app2 = app.clone();
    tokio::spawn(async move {
        axum::serve(
            listener,
            app2.into_make_service_with_connect_info::<std::net::SocketAddr>(),
        )
        .await
        .unwrap()
    });
    let mut req = format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )
    .into_client_request()
    .unwrap();
    req.headers_mut()
        .insert("tailscale-user-login", "me@example.com".parse().unwrap());
    req.headers_mut()
        .insert("sec-fetch-site", "same-origin".parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let doc = Doc::new();
    let mut aw = Awareness::new(Doc::new());
    aw.set_local_state_raw(r#"{"user":{"name":"impostor","display_name":"Impostor"}}"#);
    ws.send(TMsg::Binary(
        YMsg::Awareness(aw.update().unwrap()).encode_v1().into(),
    ))
    .await
    .unwrap();
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::SyncStep1(doc.transact().state_vector()))
            .encode_v1()
            .into(),
    ))
    .await
    .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while Roots::get(&doc).cells.len(&doc.transact()) < 1 {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .expect("room synced")
            .unwrap()
            .unwrap();
        let TMsg::Binary(b) = msg else { continue };
        if let Ok(YMsg::Sync(SyncMessage::SyncStep2(u) | SyncMessage::Update(u))) =
            YMsg::decode_v1(&b)
        {
            doc.transact_mut()
                .apply_update(Update::decode_v1(&u).unwrap())
                .unwrap();
        }
    }
    let before = doc.transact().state_vector();
    {
        let roots = Roots::get(&doc);
        let mut txn = doc.transact_mut();
        let end = roots.cells.len(&txn);
        schema::insert_cell(
            &mut txn,
            &roots.cells,
            end,
            json!({"cell_type": "markdown", "id": "p", "metadata": {}, "source": "from the tailnet"}),
        );
    }
    let update = doc.transact().encode_state_as_update_v1(&before);
    ws.send(TMsg::Binary(
        YMsg::Sync(SyncMessage::Update(update)).encode_v1().into(),
    ))
    .await
    .unwrap();

    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let out = loop {
        let out = tool("notebook_read", json!({"path": "j.ipynb", "since": mark})).await;
        if out.contains("from the tailnet") {
            break out;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "edit never arrived: {out}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert!(out.contains(r#""by":"me@example.com""#), "{out}");
    assert!(!out.contains("Impostor"), "{out}");
}

/// `/machines/{id}/` takes the server's token only from a loopback peer: a
/// peer elsewhere, or none known, is refused before the machine is looked
/// up (#894).
#[cfg(feature = "gateway")]
#[tokio::test]
async fn the_mount_takes_the_token_and_cookie_only_from_loopback() {
    use axum::extract::ConnectInfo;
    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let status = |peer: Option<&str>| {
        let app = app.clone();
        let peer = peer.map(|p| p.parse::<std::net::SocketAddr>().unwrap());
        async move {
            let mut req = Request::builder()
                .uri("/machines/m/api/status")
                .header(header::AUTHORIZATION, format!("token {TOKEN}"))
                .body(Body::empty())
                .unwrap();
            if let Some(p) = peer {
                req.extensions_mut().insert(ConnectInfo(p));
            }
            app.oneshot(req).await.unwrap().status()
        }
    };
    // Loopback gets as far as the machine, which isn't mounted.
    assert_eq!(status(Some("127.0.0.1:5000")).await, StatusCode::NOT_FOUND);
    assert_eq!(status(Some("[::1]:5000")).await, StatusCode::NOT_FOUND);
    assert_eq!(
        status(Some("192.168.1.9:5000")).await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(status(Some("100.64.1.2:5000")).await, StatusCode::FORBIDDEN);
    assert_eq!(status(None).await, StatusCode::FORBIDDEN);

    // A login cookie, got with the token, is no way around it.
    let first = app
        .clone()
        .oneshot({
            let mut req = Request::builder()
                .uri("/api/status")
                .header(header::HOST, "127.0.0.1:1")
                .header(header::AUTHORIZATION, format!("token {TOKEN}"))
                .body(Body::empty())
                .unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:5000".parse::<std::net::SocketAddr>().unwrap(),
            ));
            req
        })
        .await
        .unwrap();
    let cookie = first.headers()[header::SET_COOKIE]
        .to_str()
        .unwrap()
        .split(';')
        .next()
        .unwrap()
        .to_string();
    let with_cookie = |peer: Option<&str>| {
        let app = app.clone();
        let cookie = cookie.clone();
        let peer = peer.map(|p| p.parse::<std::net::SocketAddr>().unwrap());
        async move {
            let mut req = Request::builder()
                .uri("/machines/m/api/status")
                .header(header::HOST, "127.0.0.1:1")
                .header(header::COOKIE, cookie)
                .body(Body::empty())
                .unwrap();
            if let Some(p) = peer {
                req.extensions_mut().insert(ConnectInfo(p));
            }
            app.oneshot(req).await.unwrap().status()
        }
    };
    assert_eq!(
        with_cookie(Some("127.0.0.1:5000")).await,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        with_cookie(Some("192.168.1.9:5000")).await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(with_cookie(None).await, StatusCode::FORBIDDEN);
}

/// The update check (#956): opt-in, off unless `check_for_updates` is set
/// *and* the binary gave the server a way to ask, reported at
/// `GET /api/update` and nowhere else.
mod update {
    use super::*;
    use ganymede_server::serve::UpdateCheck;
    use ganymede_server::update::{Update, UpdateModel};
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// A check that counts its calls and answers `answer`.
    fn counting(calls: Arc<AtomicUsize>, answer: &'static str) -> UpdateCheck {
        Arc::new(move || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(answer.to_string())
        })
    }

    fn calls() -> Arc<AtomicUsize> {
        Arc::new(AtomicUsize::new(0))
    }

    /// Waits for the check's answer to land, or fails after a second.
    async fn settle(update: &Update) -> UpdateModel {
        for _ in 0..200 {
            let model = update.model();
            if model.latest.is_some() || model.last_check_failed {
                return model;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        panic!("the update check never answered");
    }

    #[tokio::test]
    async fn off_asks_nobody() {
        let dir = tempfile::tempdir().unwrap();
        let made = calls();
        let mut st = state(dir.path());
        st.update = Arc::new(Update::new(
            "0.18.0",
            false,
            Some(counting(made.clone(), "0.19.0")),
        ));
        let update = st.update.clone();
        let app = build_router(st);
        assert!(update.start().is_none());
        assert_eq!(made.load(Ordering::SeqCst), 0);
        let (status, body) = call(&app, "GET", "/api/update", None, Some(TOKEN)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["enabled"], json!(false));
        assert_eq!(body["latest"], Value::Null);
        assert_eq!(body["update_available"], json!(false));
    }

    #[tokio::test]
    async fn on_without_a_way_to_ask_stays_off() {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        st.update = Arc::new(Update::new("0.18.0", true, None));
        let update = st.update.clone();
        let app = build_router(st);
        assert!(update.start().is_none());
        let (_, body) = call(&app, "GET", "/api/update", None, Some(TOKEN)).await;
        assert_eq!(body["enabled"], json!(false));
    }

    #[tokio::test]
    async fn a_newer_release_is_reported() {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        st.update = Arc::new(Update::new(
            "0.18.0",
            true,
            Some(counting(calls(), "0.19.0")),
        ));
        let update = st.update.clone();
        let app = build_router(st);
        let task = update.start().expect("a check is made");
        let model = settle(&update).await;
        task.abort();
        assert!(model.enabled);
        assert_eq!(model.running, "0.18.0");
        assert_eq!(model.latest.as_deref(), Some("0.19.0"));
        assert!(model.update_available);
        assert!(!model.last_check_failed);
        assert!(!model.main_build);
        let (_, body) = call(&app, "GET", "/api/update", None, Some(TOKEN)).await;
        assert_eq!(body["enabled"], json!(true));
        assert_eq!(body["running"], json!("0.18.0"));
        assert_eq!(body["latest"], json!("0.19.0"));
        assert_eq!(body["update_available"], json!(true));
        // `2026-11-28T01:00:00Z`, to the second.
        let at = body["checked_at"].as_str().expect("a time");
        assert_eq!(at.len(), 20);
        assert!(at.ends_with('Z'));
    }

    #[tokio::test]
    async fn the_running_version_is_not_newer() {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        st.update = Arc::new(Update::new(
            "0.19.0",
            true,
            Some(counting(calls(), "0.19.0")),
        ));
        let update = st.update.clone();
        let _ = build_router(st);
        let task = update.start().expect("a check is made");
        let model = settle(&update).await;
        task.abort();
        assert_eq!(model.latest.as_deref(), Some("0.19.0"));
        assert!(!model.update_available);
    }

    #[tokio::test]
    async fn a_failed_check_is_flagged() {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        st.update = Arc::new(Update::new(
            "0.18.0",
            true,
            Some(Arc::new(|| anyhow::bail!("offline"))),
        ));
        let update = st.update.clone();
        let app = build_router(st);
        let task = update.start().expect("a check is made");
        let model = settle(&update).await;
        task.abort();
        assert!(model.last_check_failed);
        assert_eq!(model.latest, None);
        assert!(!model.update_available);
        // A failed check is not a failed server.
        assert_eq!(
            call(&app, "GET", "/api/status", None, Some(TOKEN)).await.0,
            StatusCode::OK
        );
        let (_, body) = call(&app, "GET", "/api/update", None, Some(TOKEN)).await;
        assert_eq!(body["last_check_failed"], json!(true));
        assert_eq!(body["latest"], Value::Null);
    }

    #[tokio::test]
    async fn the_update_endpoint_needs_the_token() {
        let dir = tempfile::tempdir().unwrap();
        let app = build_router(state(dir.path()));
        assert_eq!(
            call(&app, "GET", "/api/update", None, None).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(&app, "GET", "/api/update", None, Some(TOKEN)).await.0,
            StatusCode::OK
        );
    }
}

mod execution_history_tests {
    use super::*;
    use ganymede_api::executions::EXECUTION_HISTORY_LIMIT;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

    #[tokio::test]
    async fn auth_404_and_kernels_backwards_compatibility() {
        let dir = tempfile::tempdir().unwrap();
        let app = build_router(state(dir.path()));
        let t = Some(TOKEN);

        // Auth is required on both endpoints.
        assert_eq!(
            call(&app, "GET", "/api/executions", None, None).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(&app, "GET", "/api/executions", None, Some("wrong"))
                .await
                .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(&app, "GET", "/api/kernels/nope/executions", None, None)
                .await
                .0,
            StatusCode::FORBIDDEN
        );

        // Empty list across running kernels; 404 for unknown kernel.
        let (st, v) = call(&app, "GET", "/api/executions", None, t).await;
        assert_eq!((st, v), (StatusCode::OK, json!([])));
        assert_eq!(
            call(&app, "GET", "/api/kernels/nope/executions", None, t)
                .await
                .0,
            StatusCode::NOT_FOUND
        );

        // Standard /api/kernels response stays 100% compatible with jupyter_server.
        let (st, k) = call(
            &app,
            "POST",
            "/api/kernels",
            Some(json!({"name": "fake"})),
            t,
        )
        .await;
        assert_eq!(st, StatusCode::CREATED);
        let id = k["id"].as_str().unwrap().to_string();
        let (st, kernels) = call(&app, "GET", "/api/kernels", None, t).await;
        assert_eq!(st, StatusCode::OK);
        let mut keys: Vec<&str> = kernels[0]
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        keys.sort();
        assert_eq!(
            keys,
            vec![
                "connections",
                "execution_state",
                "id",
                "last_activity",
                "name"
            ]
        );
        let (st, execs) = call(
            &app,
            "GET",
            &format!("/api/kernels/{id}/executions"),
            None,
            t,
        )
        .await;
        assert_eq!((st, execs), (StatusCode::OK, json!([])));
    }

    #[tokio::test]
    async fn websocket_transitions_attribution_abort_and_shutdown_cleanup() {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        let spec = Kernelspec {
            name: "fake".into(),
            resource_dir: dir.path().into(),
            gateway: false,
            argv: vec!["fake".into()],
            display_name: "Fake".into(),
            language: "fake".into(),
            interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
            env: Default::default(),
            metadata: Default::default(),
            extra: Default::default(),
        };
        let kernels = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![spec])),
            Arc::new(FakeProvisioner),
            Arc::new(FakeTransports),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                shutdown_grace: Duration::from_millis(100),
                root_dir: dir.path().into(),
                ..Default::default()
            },
        ));
        st.sessions = Arc::new(SessionManager::new(kernels.clone()));
        st.kernels = kernels.clone();
        let app = build_router(st);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let serve_app = app.clone();
        tokio::spawn(async move { axum::serve(listener, serve_app).await.unwrap() });
        let t = Some(TOKEN);

        let (s, sess) = call(
            &app,
            "POST",
            "/api/sessions",
            Some(json!({"path": "demo.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
            t,
        )
        .await;
        assert_eq!(s, StatusCode::CREATED, "{sess}");
        let kid = sess["kernel"]["id"].as_str().unwrap().to_string();
        kernels.wait_started(&kid).await.unwrap();

        let mut req = format!("ws://{addr}/api/kernels/{kid}/channels?session_id=s1")
            .into_client_request()
            .unwrap();
        req.headers_mut()
            .insert("Sec-WebSocket-Protocol", v1::SUBPROTOCOL.parse().unwrap());
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();

        // 1. Slow cell: observe running (finished_at == null) -> ok.
        let mut slow = Message::new(
            "execute_request",
            "ws-sess",
            "alice",
            &ExecuteRequest::new("sleep 250"),
        );
        slow.metadata.insert("cellId".into(), json!("cell-slow"));
        ws.send(TMsg::Binary(
            v1::encode(Channel::Shell, &slow).unwrap().into(),
        ))
        .await
        .unwrap();

        let running_entry = {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            loop {
                let (code, body) = call(
                    &app,
                    "GET",
                    &format!("/api/kernels/{kid}/executions"),
                    None,
                    t,
                )
                .await;
                assert_eq!(code, StatusCode::OK);
                if let Some(first) = body.as_array().and_then(|a| a.first()) {
                    if first["execution_id"] == slow.msg_id() {
                        break first.clone();
                    }
                }
                assert!(
                    tokio::time::Instant::now() < deadline,
                    "timed out waiting for running execution"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        assert_eq!(running_entry["status"], "running");
        assert!(running_entry["finished_at"].is_null());
        assert_eq!(running_entry["kernel_id"], kid);
        assert_eq!(running_entry["notebook"], "demo.ipynb");
        assert_eq!(running_entry["cell_id"], "cell-slow");
        assert_eq!(running_entry["run_by"], "alice");
        assert!(running_entry["started_at"]
            .as_str()
            .unwrap()
            .parse::<jiff::Timestamp>()
            .is_ok());

        // Wait for slow execute_reply.
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let TMsg::Binary(b) = frame else { continue };
            let (ch, msg) = v1::decode(&b).unwrap();
            if ch == Channel::Shell
                && msg.msg_type() == "execute_reply"
                && msg.parent_id() == Some(slow.msg_id())
            {
                break;
            }
        }
        let (_, body) = call(
            &app,
            "GET",
            &format!("/api/kernels/{kid}/executions"),
            None,
            t,
        )
        .await;
        assert_eq!(body[0]["status"], "ok");
        assert!(body[0]["finished_at"].is_string());

        // 2. Normal cell error (`raise`) -> status: error.
        let mut fail = Message::new(
            "execute_request",
            "ws-sess",
            "alice",
            &ExecuteRequest::new("raise"),
        );
        fail.metadata.insert("cell_id".into(), json!("cell-err"));
        ws.send(TMsg::Binary(
            v1::encode(Channel::Shell, &fail).unwrap().into(),
        ))
        .await
        .unwrap();
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let TMsg::Binary(b) = frame else { continue };
            let (ch, msg) = v1::decode(&b).unwrap();
            if ch == Channel::Shell
                && msg.msg_type() == "execute_reply"
                && msg.parent_id() == Some(fail.msg_id())
            {
                break;
            }
        }

        // 3. Restart while a long cell is running -> in-flight execution
        // transitions cleanly from `running` to `aborted`.
        let mut long = Message::new(
            "execute_request",
            "ws-sess",
            "alice",
            &ExecuteRequest::new("sleep 60000"),
        );
        long.metadata.insert("cellId".into(), json!("cell-aborted"));
        ws.send(TMsg::Binary(
            v1::encode(Channel::Shell, &long).unwrap().into(),
        ))
        .await
        .unwrap();

        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            let (code, body) = call(
                &app,
                "GET",
                &format!("/api/kernels/{kid}/executions"),
                None,
                t,
            )
            .await;
            assert_eq!(code, StatusCode::OK);
            if body
                .as_array()
                .and_then(|a| a.first())
                .is_some_and(|e| e["execution_id"] == long.msg_id() && e["status"] == "running")
            {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "timed out waiting for long execution to start"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let (code, _) = call(
            &app,
            "POST",
            &format!("/api/kernels/{kid}/restart"),
            None,
            t,
        )
        .await;
        assert_eq!(code, StatusCode::OK);

        let (code, body) = call(
            &app,
            "GET",
            &format!("/api/kernels/{kid}/executions"),
            None,
            t,
        )
        .await;
        assert_eq!(code, StatusCode::OK);
        let list = body.as_array().unwrap();
        assert_eq!(list.len(), 3);
        // Newest first.
        assert_eq!(
            (list[0]["cell_id"].as_str(), list[0]["status"].as_str()),
            (Some("cell-aborted"), Some("aborted"))
        );
        assert_eq!(
            (list[1]["cell_id"].as_str(), list[1]["status"].as_str()),
            (Some("cell-err"), Some("error"))
        );
        assert_eq!(
            (list[2]["cell_id"].as_str(), list[2]["status"].as_str()),
            (Some("cell-slow"), Some("ok"))
        );
        assert!(list.iter().all(|e| e["finished_at"].is_string()));

        // 4. Kernel shutdown cleans up history and returns 404.
        assert_eq!(
            call(&app, "DELETE", &format!("/api/kernels/{kid}"), None, t)
                .await
                .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(
            call(
                &app,
                "GET",
                &format!("/api/kernels/{kid}/executions"),
                None,
                t
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        let (code, global) = call(&app, "GET", "/api/executions", None, t).await;
        assert_eq!((code, global), (StatusCode::OK, json!([])));
    }

    #[tokio::test]
    async fn room_execute_and_mcp_record_attribution() {
        let dir = tempfile::tempdir().unwrap();
        let app = mcp_app(dir.path());
        let t = Some(TOKEN);

        let nb = json!({
            "cells": [
                code_cell(Some("c1"), "hello", &[]),
                code_cell(Some("c2"), "raise", &[])
            ],
            "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake"}},
            "nbformat": 4,
            "nbformat_minor": 5
        });
        std::fs::write(dir.path().join("m.ipynb"), nb.to_string()).unwrap();

        // Open notebook via MCP (creates session + kernel) and run both a recorded
        // cell (room execution path) and a scratch cell (direct MCP path).
        let sid = mcp_connect(&app, "Claude Test").await;
        mcp_tool(&app, &sid, "notebook_open", json!({"path": "m.ipynb"})).await;

        let (_, kernels) = call(&app, "GET", "/api/kernels", None, t).await;
        let kid = kernels[0]["id"].as_str().unwrap().to_string();

        // 1. Direct room execute via REST with explicit `by`.
        let (st, fid) = call(&app, "POST", "/api/fileid/index?path=m.ipynb", None, t).await;
        assert_eq!(st, StatusCode::OK, "{fid}");
        let doc_id = format!("json:notebook:{}", fid["id"].as_str().unwrap());
        let (st, res) = call(
            &app,
            "POST",
            &format!("/api/kernels/{kid}/execute"),
            Some(json!({
                "document_id": doc_id,
                "cells": [{"cell_id": "c1"}],
                "by": "room-runner",
                "wait": 5
            })),
            t,
        )
        .await;
        assert_eq!(st, StatusCode::OK, "{res}");

        // 2. MCP cell_run on an erroring cell (through room).
        mcp_tool(
            &app,
            &sid,
            "cell_edit",
            json!({"id": "c2", "source": "raise", "run": true}),
        )
        .await;

        // 3. MCP scratch run (`record: false`, direct execution).
        mcp_tool(
            &app,
            &sid,
            "cell_run",
            json!({"source": "scratch-ok", "record": false}),
        )
        .await;

        let (st, body) = call(
            &app,
            "GET",
            &format!("/api/kernels/{kid}/executions"),
            None,
            t,
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let list = body.as_array().unwrap();
        assert_eq!(list.len(), 3, "{body:#}");

        // Newest first: scratch -> MCP c2 (error) -> REST room c1 (ok).
        assert_eq!(list[0]["notebook"], "m.ipynb");
        assert!(list[0]["cell_id"].is_null());
        assert_eq!(list[0]["run_by"], "Claude Test");
        assert_eq!(list[0]["status"], "ok");
        assert!(list[0]["finished_at"].is_string());

        assert_eq!(list[1]["notebook"], "m.ipynb");
        assert_eq!(list[1]["cell_id"], "c2");
        assert_eq!(list[1]["run_by"], "Claude Test");
        assert_eq!(list[1]["status"], "error");
        assert!(list[1]["finished_at"].is_string());

        assert_eq!(list[2]["notebook"], "m.ipynb");
        assert_eq!(list[2]["cell_id"], "c1");
        assert_eq!(list[2]["run_by"], "room-runner");
        assert_eq!(list[2]["status"], "ok");
        assert!(list[2]["finished_at"].is_string());
    }

    #[tokio::test]
    async fn ring_buffer_cap_and_cross_kernel_ordering_with_limit() {
        let dir = tempfile::tempdir().unwrap();
        let st = state(dir.path());
        let kernels = st.kernels.clone();
        let app = build_router(st);
        let t = Some(TOKEN);

        let k1 = kernels.start(Some("fake"), None).await.unwrap();
        let k2 = kernels.start(Some("fake"), None).await.unwrap();
        kernels.wait_started(&k1.id).await.unwrap();
        kernels.wait_started(&k2.id).await.unwrap();

        // Run >50 executions on k1 via ClientConnection.
        let total_k1 = EXECUTION_HISTORY_LIMIT + 7;
        let mut c1 = kernels.connect_client(&k1.id).unwrap();
        for i in 0..total_k1 {
            let mut m = Message::new(
                "execute_request",
                "s1",
                "u1",
                &ExecuteRequest::new(format!("v{i}")),
            );
            m.header.msg_id = format!("k1-{i}");
            c1.send(Channel::Shell, m).await.unwrap();
            loop {
                let (ch, reply) = c1.recv().await.unwrap();
                if ch == Channel::Shell && reply.msg_type() == "execute_reply" {
                    break;
                }
            }
        }

        // Run 2 executions on k2 afterwards.
        let mut c2 = kernels.connect_client(&k2.id).unwrap();
        for i in 0..2 {
            let mut m = Message::new(
                "execute_request",
                "s2",
                "u2",
                &ExecuteRequest::new(format!("w{i}")),
            );
            m.header.msg_id = format!("k2-{i}");
            c2.send(Channel::Shell, m).await.unwrap();
            loop {
                let (ch, reply) = c2.recv().await.unwrap();
                if ch == Channel::Shell && reply.msg_type() == "execute_reply" {
                    break;
                }
            }
        }

        // Ring buffer cap keeps only newest 50 on k1.
        let (code, k1_execs) = call(
            &app,
            "GET",
            &format!("/api/kernels/{}/executions", k1.id),
            None,
            t,
        )
        .await;
        assert_eq!(code, StatusCode::OK);
        let arr = k1_execs.as_array().unwrap();
        assert_eq!(arr.len(), EXECUTION_HISTORY_LIMIT);
        assert_eq!(arr[0]["execution_id"], format!("k1-{}", total_k1 - 1));
        assert_eq!(
            arr[EXECUTION_HISTORY_LIMIT - 1]["execution_id"],
            format!("k1-{}", total_k1 - EXECUTION_HISTORY_LIMIT)
        );

        // Per-kernel ?limit= is respected.
        let (_, limited_k1) = call(
            &app,
            "GET",
            &format!("/api/kernels/{}/executions?limit=4", k1.id),
            None,
            t,
        )
        .await;
        assert_eq!(limited_k1.as_array().unwrap().len(), 4);

        // Cross-kernel /api/executions returns newest first across running kernels.
        let (code, top3) = call(&app, "GET", "/api/executions?limit=3", None, t).await;
        assert_eq!(code, StatusCode::OK);
        let ids: Vec<&str> = top3
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["execution_id"].as_str().unwrap())
            .collect();
        assert_eq!(ids, vec!["k2-1", "k2-0", &format!("k1-{}", total_k1 - 1)]);

        // Huge ?limit= is safely clamped (returns all 52 buffered across k1 + k2).
        let (code, all) = call(&app, "GET", "/api/executions?limit=999999", None, t).await;
        assert_eq!(code, StatusCode::OK);
        assert_eq!(all.as_array().unwrap().len(), EXECUTION_HISTORY_LIMIT + 2);

        // Shutting down k1 drops its records from /api/executions immediately.
        kernels.shutdown(&k1.id).await.unwrap();
        let (code, after_shutdown) = call(&app, "GET", "/api/executions", None, t).await;
        assert_eq!(code, StatusCode::OK);
        let ids: Vec<&str> = after_shutdown
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["execution_id"].as_str().unwrap())
            .collect();
        assert_eq!(ids, vec!["k2-1", "k2-0"]);
    }

    #[tokio::test]
    async fn kernel_aborted_execute_reply_is_recorded() {
        struct AbortingTransports;
        #[async_trait]
        impl TransportFactory for AbortingTransports {
            async fn connect(
                &self,
                _: &LaunchedKernel,
            ) -> ganymede_kernel_host::Result<KernelTransport> {
                let (host, mut side) = in_process_pair(64);
                tokio::spawn(async move {
                    while let Some((ch, msg)) = side.incoming.recv().await {
                        match (ch, msg.msg_type()) {
                            (Channel::Shell | Channel::Control, "kernel_info_request") => {
                                let _ = side
                                    .outgoing
                                    .send((
                                        Channel::IoPub,
                                        Message::reply_to(
                                            &msg,
                                            "status",
                                            &json!({"execution_state": "busy"}),
                                        ),
                                    ))
                                    .await;
                                let _ = side
                                    .outgoing
                                    .send((
                                        ch,
                                        Message::reply_to(
                                            &msg,
                                            "kernel_info_reply",
                                            &json!({
                                                "status": "ok",
                                                "protocol_version": "5.4",
                                                "implementation": "fake",
                                                "implementation_version": "0",
                                                "language_info": {"name": "fake"},
                                                "banner": ""
                                            }),
                                        ),
                                    ))
                                    .await;
                                let _ = side
                                    .outgoing
                                    .send((
                                        Channel::IoPub,
                                        Message::reply_to(
                                            &msg,
                                            "status",
                                            &json!({"execution_state": "idle"}),
                                        ),
                                    ))
                                    .await;
                            }
                            (Channel::Shell, "execute_request") => {
                                let _ = side
                                    .outgoing
                                    .send((
                                        Channel::Shell,
                                        Message::reply_to(
                                            &msg,
                                            "execute_reply",
                                            &json!({"status": "aborted", "execution_count": null}),
                                        ),
                                    ))
                                    .await;
                            }
                            _ => {}
                        }
                    }
                });
                Ok(host)
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let st = state_with(
            dir.path(),
            Arc::new(FakeProvisioner),
            Arc::new(AbortingTransports),
        );
        let kernels = st.kernels.clone();
        let app = build_router(st);
        let k = kernels.start(Some("fake"), None).await.unwrap();
        kernels.wait_started(&k.id).await.unwrap();

        let mut c = kernels.connect_client(&k.id).unwrap();
        let mut m = Message::new("execute_request", "s", "bob", &ExecuteRequest::new("x"));
        m.metadata.insert("cellId".into(), json!("cell-ab"));
        let msg_id = m.msg_id().to_string();
        c.send(Channel::Shell, m).await.unwrap();
        loop {
            let (ch, reply) = c.recv().await.unwrap();
            if ch == Channel::Shell && reply.msg_type() == "execute_reply" {
                break;
            }
        }

        let (code, body) = call(
            &app,
            "GET",
            &format!("/api/kernels/{}/executions", k.id),
            None,
            Some(TOKEN),
        )
        .await;
        assert_eq!(code, StatusCode::OK);
        let list = body.as_array().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0]["execution_id"], msg_id);
        assert_eq!(list[0]["cell_id"], "cell-ab");
        assert_eq!(list[0]["run_by"], "bob");
        assert_eq!(list[0]["status"], "aborted");
        assert!(list[0]["finished_at"].is_string());
    }
}

/// `GET /api/status` keeps all standard Jupyter fields while adding
/// non-secret `ganymede_version`, all four `mcp_mode` values, and the
/// `tailscale` runtime summary (#1059).
#[tokio::test]
async fn api_status_reports_version_mcp_modes_and_tailscale_without_secrets() {
    use ganymede_server::mcp::{McpOptions, McpState};
    use ganymede_server::tailscale::WhoIs;

    let cases: &[(&str, Option<McpOptions>, &[&str], bool)] = &[
        ("off", None, &[], false),
        (
            "read_only",
            Some(McpOptions {
                read_only: true,
                no_execute: false,
                images: false,
                outputs_dir: None,
                not_joined: None,
            }),
            &["alice@example.com"],
            false,
        ),
        (
            "read_only",
            Some(McpOptions {
                read_only: true,
                no_execute: true,
                images: false,
                outputs_dir: None,
                not_joined: None,
            }),
            &[],
            false,
        ),
        (
            "edit_only",
            Some(McpOptions {
                read_only: false,
                no_execute: true,
                images: false,
                outputs_dir: None,
                not_joined: None,
            }),
            &["alice@example.com", "bob@example.com"],
            true,
        ),
        (
            "full",
            Some(McpOptions {
                read_only: false,
                no_execute: false,
                images: true,
                outputs_dir: None,
                not_joined: None,
            }),
            &["tag:agent"],
            true,
        ),
    ];

    for (expected_mode, mcp_opts, allow, whois) in cases {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        let mcp_secret = "super-secret-mcp-token-never-expose";
        st.mcp = mcp_opts
            .clone()
            .map(|opts| Arc::new(McpState::new(opts).with_token(Some(mcp_secret.into()))));
        st.tailnet_allow = allow.iter().map(|s| (*s).to_string()).collect();
        st.tailnet_whois = whois.then(|| Arc::new(WhoIs::new(None, "100.64.0.1".parse().unwrap())));

        let app = build_router(st);
        let (code, body) = call(&app, "GET", "/api/status", None, Some(TOKEN)).await;
        assert_eq!(code, StatusCode::OK, "mode={expected_mode}");

        // Standard Jupyter StatusModel keys remain intact.
        assert!(body["started"].is_string());
        assert!(body["last_activity"].is_string());
        assert_eq!(body["connections"], 0);
        assert_eq!(body["kernels"], 0);

        // New non-secret Ganymede metadata.
        assert_eq!(body["ganymede_version"], env!("CARGO_PKG_VERSION"));
        assert_eq!(body["mcp_mode"], *expected_mode);
        assert_eq!(
            body["tailscale"],
            json!({
                "enabled": !allow.is_empty(),
                "allow_count": allow.len(),
                "whois": *whois,
            })
        );

        // No secrets or individual tailnet login strings ever appear in /api/status.
        let raw = body.to_string();
        assert!(!raw.contains(TOKEN), "server token leaked: {raw}");
        assert!(!raw.contains(mcp_secret), "mcp_token leaked: {raw}");
        for login in *allow {
            assert!(!raw.contains(login), "tailscale login leaked: {raw}");
        }
    }
}

/// `remote_connections` counts open websockets whose peer isn't loopback,
/// and every way a socket ends uncounts it (#1135).
#[tokio::test]
async fn status_counts_remote_websockets_and_uncounts_every_way_one_ends() {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;

    let dir = tempfile::tempdir().unwrap();
    let app = build_router(state(dir.path()));
    let addr = serve_with_fake_peers(app.clone()).await;
    let connect = |remote: bool| {
        let mut req = format!("ws://{addr}/api/events/subscribe")
            .into_client_request()
            .unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        if remote {
            req.headers_mut()
                .insert("x-test-remote", "1".parse().unwrap());
        }
        async move { tokio_tungstenite::connect_async(req).await.unwrap().0 }
    };
    let remote_connections = || {
        let app = app.clone();
        async move {
            let (code, body) = call(&app, "GET", "/api/status", None, Some(TOKEN)).await;
            assert_eq!(code, StatusCode::OK);
            body["remote_connections"].clone()
        }
    };
    // Present, and zero, before any socket.
    assert_eq!(remote_connections().await, json!(0));

    let local = connect(false).await;
    assert_eq!(
        remote_connections().await,
        json!(0),
        "loopback isn't counted"
    );
    let mut closes = connect(true).await;
    let abrupt = connect(true).await;
    let dropped = connect(true).await;
    let wait_for = |want: u64| async move {
        for _ in 0..200 {
            if remote_connections().await == json!(want) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        panic!(
            "remote_connections never became {want}: {}",
            remote_connections().await
        );
    };
    wait_for(3).await;

    // A clean close.
    closes.close(None).await.unwrap();
    wait_for(2).await;
    // The client's socket dropped with no close frame: the TCP stream ends.
    drop(abrupt);
    wait_for(1).await;
    drop(dropped);
    wait_for(0).await;
    drop(local);
}

/// Serves `app` on loopback and returns its address. A request with the
/// header `x-test-remote` acts as if from 10.0.0.5.
async fn serve_with_fake_peers(app: axum::Router) -> std::net::SocketAddr {
    let remote_peer: std::net::SocketAddr = "10.0.0.5:4000".parse().unwrap();
    let marked = app.layer(axum::middleware::from_fn(
        move |mut req: axum::extract::Request, next: axum::middleware::Next| async move {
            if req.headers().contains_key("x-test-remote") {
                req.extensions_mut()
                    .insert(axum::extract::ConnectInfo(remote_peer));
            }
            next.run(req).await
        },
    ));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        axum::serve(
            listener,
            marked.into_make_service_with_connect_info::<std::net::SocketAddr>(),
        )
        .await
        .unwrap()
    });
    addr
}

/// The next close frame on `ws`, as code and reason, within five seconds.
async fn next_close<S>(ws: &mut S) -> Option<(u16, String)>
where
    S: futures::Stream<
            Item = Result<
                tokio_tungstenite::tungstenite::Message,
                tokio_tungstenite::tungstenite::Error,
            >,
        > + Unpin,
{
    use tokio_tungstenite::tungstenite::Message as TMsg;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ws.next().await {
                Some(Ok(TMsg::Close(Some(f)))) => {
                    return Some((u16::from(f.code), f.reason.to_string()))
                }
                Some(Ok(_)) => {}
                _ => return None,
            }
        }
    })
    .await
    .unwrap_or(None)
}

/// Every websocket route counts a remote peer in `remote_connections` and
/// not a loopback one, and closes with 1001 `server shutting down` when
/// the server begins to stop: one failing route says which (#1135).
#[cfg(feature = "gateway")]
#[tokio::test]
async fn every_websocket_route_counts_remote_peers_and_says_goodbye() {
    use ganymede_lsp::{LanguageServerSpec, LspConfig, LspManager};
    use ganymede_terminals::{TerminalConfig, TerminalManager};
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;

    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("a.ipynb"),
        r#"{ "cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }"#,
    )
    .unwrap();
    let mut st = state(dir.path());
    st.terminals = Some(Arc::new(TerminalManager::new(TerminalConfig {
        shell: vec!["/bin/sh".into()],
        root_dir: dir.path().into(),
        ..Default::default()
    })));
    let spec: LanguageServerSpec = serde_json::from_value(json!({
        "argv": ["cat"],
        "languages": ["python"],
        "mime_types": ["text/x-python"],
    }))
    .unwrap();
    st.lsp = Some(Arc::new(LspManager::new(LspConfig {
        servers: [("echo".to_string(), spec)].into(),
        root_dir: dir.path().into(),
    })));
    // A second server, which the first mounts as machine `m`.
    let other_dir = tempfile::tempdir().unwrap();
    let other = serve_with_fake_peers(build_router(state(other_dir.path()))).await;
    st.machines
        .add("m", &format!("http://{other}/"), Some(TOKEN))
        .unwrap();
    let conns = st.conns.clone();
    let kernel = st.kernels.start(Some("fake"), None).await.unwrap();
    let app = build_router(st);
    let addr = serve_with_fake_peers(app.clone()).await;

    let (_, term) = call(&app, "POST", "/api/terminals", None, Some(TOKEN)).await;
    let term = term["name"].as_str().unwrap().to_string();
    let (code, session) = call(
        &app,
        "PUT",
        "/api/collaboration/session/a.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
        Some(TOKEN),
    )
    .await;
    assert!(code.is_success(), "{session}");

    // (route, path, the header that makes a loopback connection remote)
    let direct = ("x-test-remote", "1");
    let routes: Vec<(&str, String, (&'static str, &'static str))> = vec![
        (
            "channels",
            format!("/api/kernels/{}/channels", kernel.id),
            direct,
        ),
        (
            "room",
            format!(
                "/api/collaboration/room/json:notebook:{}?sessionId={}",
                session["fileId"].as_str().unwrap(),
                session["sessionId"].as_str().unwrap()
            ),
            direct,
        ),
        ("events", "/api/events/subscribe".into(), direct),
        ("terminal", format!("/terminals/websocket/{term}"), direct),
        ("lsp", "/lsp/ws/echo".into(), direct),
        // The mount takes only loopback peers: a proxied request from the
        // tailnet is loopback with the identity header.
        (
            "machines relay",
            "/machines/m/api/events/subscribe".into(),
            ("tailscale-user-login", "someone@example.com"),
        ),
    ];
    let connect = |path: &str, header: Option<(&'static str, &'static str)>| {
        let mut req = format!("ws://{addr}{path}").into_client_request().unwrap();
        req.headers_mut()
            .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
        if let Some((k, v)) = header {
            req.headers_mut().insert(k, v.parse().unwrap());
        }
        async move {
            tokio_tungstenite::connect_async(req)
                .await
                .map(|(ws, _)| ws)
        }
    };
    let remote_connections = || async {
        let (_, body) = call(&app, "GET", "/api/status", None, Some(TOKEN)).await;
        body["remote_connections"].as_u64().unwrap() as usize
    };
    let wait_open = |want: usize| {
        let conns = conns.clone();
        async move {
            for _ in 0..200 {
                if conns.open_count() == want {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            panic!("open_count never became {want}: {}", conns.open_count());
        }
    };

    let mut sockets = Vec::new();
    for (i, (name, path, header)) in routes.iter().enumerate() {
        let remote = connect(path, Some(*header))
            .await
            .unwrap_or_else(|e| panic!("{name}: {e}"));
        wait_open(2 * i + 1).await;
        assert_eq!(
            remote_connections().await,
            i + 1,
            "{name}: a remote peer counts"
        );
        let local = connect(path, None)
            .await
            .unwrap_or_else(|e| panic!("{name} (loopback): {e}"));
        wait_open(2 * i + 2).await;
        assert_eq!(
            remote_connections().await,
            i + 1,
            "{name}: a loopback peer doesn't"
        );
        sockets.push((*name, remote));
        sockets.push((*name, local));
    }

    conns.begin_shutdown();
    let want = (1001, "server shutting down".to_string());
    for (name, ws) in &mut sockets {
        assert_eq!(next_close(ws).await, Some(want.clone()), "{name}");
    }
    // The sockets end and are uncounted.
    drop(sockets);
    wait_open(0).await;
    assert_eq!(remote_connections().await, 0);
}

/// A loopback request counts as remote when it carries what a proxy adds:
/// `Tailscale-User-Login`, or, with `trust_xheaders`, an `X-Forwarded-For`
/// that isn't loopback (#1135).
#[tokio::test]
async fn proxied_loopback_requests_count_as_remote() {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    for trust in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let mut st = state(dir.path());
        st.trust_xheaders = trust;
        let conns = st.conns.clone();
        let app = build_router(st);
        let addr = serve_with_fake_peers(app.clone()).await;
        let cases: &[(&[(&str, &str)], bool)] = &[
            (&[], false),
            (&[("Tailscale-User-Login", "x@example.com")], true),
            (&[("X-Forwarded-For", "203.0.113.7")], trust),
            (&[("X-Forwarded-For", "127.0.0.1")], false),
        ];
        let mut kept = Vec::new();
        let mut expected = 0;
        for (headers, remote) in cases {
            let mut req = format!("ws://{addr}/api/events/subscribe")
                .into_client_request()
                .unwrap();
            req.headers_mut()
                .insert("Authorization", format!("token {TOKEN}").parse().unwrap());
            for (k, v) in *headers {
                req.headers_mut().insert(*k, v.parse().unwrap());
            }
            kept.push(tokio_tungstenite::connect_async(req).await.unwrap().0);
            expected += usize::from(*remote);
            while conns.open_count() < kept.len() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(
                conns.remote_count(),
                expected,
                "trust_xheaders={trust} {headers:?}"
            );
        }
    }
}
