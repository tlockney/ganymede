//! A clean stop tells every open websocket (#1135): close code 1001 with
//! the reason `server shutting down`, before the sockets close. Over a real
//! server started and stopped the way an embedding app does.

use async_trait::async_trait;
use futures::StreamExt;
use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
use ganymede_kernel_host::{
    in_process, in_process_pair, KernelTransport, Kernelspec, KernelspecSource, LaunchOptions,
    LaunchedKernel, Provisioner, TransportFactory,
};
use ganymede_server::config::Config;
use ganymede_server::serve::{run_with, RoomLocks, Startup};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as TMsg};

struct App;

impl KernelspecSource for App {
    fn list(&self) -> ganymede_kernel_host::Result<Vec<Kernelspec>> {
        let mut spec: Kernelspec = serde_json::from_value(json!({
            "argv": [],
            "display_name": "In-app",
            "language": "fake",
        }))?;
        spec.name = "local".into();
        Ok(vec![spec])
    }
}

#[async_trait]
impl Provisioner for App {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        Ok(in_process())
    }
}

#[async_trait]
impl TransportFactory for App {
    async fn connect(&self, _: &LaunchedKernel) -> ganymede_kernel_host::Result<KernelTransport> {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        Ok(host)
    }
}

async fn call(addr: &str, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
    let body = body.map(|b| b.to_string()).unwrap_or_default();
    let mut s = TcpStream::connect(addr).await.unwrap();
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: token t\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    s.write_all(req.as_bytes()).await.unwrap();
    let mut out = String::new();
    s.read_to_string(&mut out).await.unwrap();
    let (head, rest) = out.split_once("\r\n\r\n").unwrap();
    let code = head[9..12].parse().unwrap();
    (code, serde_json::from_str(rest).unwrap_or(Value::Null))
}

type Server = tokio::task::JoinHandle<anyhow::Result<()>>;

async fn serve(root: &std::path::Path) -> (String, tokio::sync::mpsc::Sender<()>, Server) {
    let cfg = Config {
        port: 0,
        token: Some("t".into()),
        root_dir: root.into(),
        cookie_secret_file: Some(root.join("secret")),
        notary_dir: Some(root.join("notary")),
        ..Default::default()
    };
    let (url_tx, url_rx) = tokio::sync::oneshot::channel();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(1);
    let app = Arc::new(App);
    let server = tokio::spawn(run_with(
        cfg,
        Startup {
            on_listening: Some(Box::new(move |url: &str| {
                let _ = url_tx.send(url.to_string());
            })),
            stop: Some(stop_rx),
            kernelspecs: Some(app.clone()),
            provisioner: Some(app.clone()),
            transports: Some(app),
            room_locks: RoomLocks::Off,
            ..Default::default()
        },
    ));
    let url = url_rx.await.unwrap();
    let addr = url.trim_start_matches("http://").split('/').next().unwrap();
    (addr.to_string(), stop_tx, server)
}

fn ws_request(url: String) -> tokio_tungstenite::tungstenite::handshake::client::Request {
    let mut req = url.into_client_request().unwrap();
    req.headers_mut()
        .insert("Authorization", "token t".parse().unwrap());
    req
}

/// The next close frame on `ws`, as code and reason, within five seconds.
async fn close_of<S>(ws: &mut S) -> (u16, String)
where
    S: futures::Stream<Item = Result<TMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ws.next().await {
                Some(Ok(TMsg::Close(Some(frame)))) => {
                    return (u16::from(frame.code), frame.reason.to_string())
                }
                Some(Ok(_)) => {}
                other => panic!("socket ended without a close frame: {other:?}"),
            }
        }
    })
    .await
    .expect("no close frame")
}

#[tokio::test(flavor = "multi_thread")]
async fn a_clean_stop_closes_room_kernel_and_events_sockets_with_1001() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("a.ipynb"),
        r#"{ "cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }"#,
    )
    .unwrap();
    let (addr, stop, server) = serve(root.path()).await;

    let (code, kernel) = call(
        &addr,
        "POST",
        "/api/kernels",
        Some(json!({"name": "local"})),
    )
    .await;
    assert_eq!(code, 201, "{kernel}");
    let (code, session) = call(
        &addr,
        "PUT",
        "/api/collaboration/session/a.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
    )
    .await;
    assert!((200..300).contains(&code), "{session}");

    let (mut room, _) = tokio_tungstenite::connect_async(ws_request(format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )))
    .await
    .unwrap();
    let (mut channels, _) = tokio_tungstenite::connect_async(ws_request(format!(
        "ws://{addr}/api/kernels/{}/channels",
        kernel["id"].as_str().unwrap()
    )))
    .await
    .unwrap();
    let (mut events, _) =
        tokio_tungstenite::connect_async(ws_request(format!("ws://{addr}/api/events/subscribe")))
            .await
            .unwrap();

    // All three are counted, and none is remote: the peer is loopback.
    let (_, status) = call(&addr, "GET", "/api/status", None).await;
    assert_eq!(status["remote_connections"], 0, "{status}");
    assert_eq!(status["connections"], 1, "{status}");

    stop.send(()).await.unwrap();
    let want = (1001, "server shutting down".to_string());
    assert_eq!(close_of(&mut room).await, want, "room");
    assert_eq!(close_of(&mut channels).await, want, "kernel channels");
    assert_eq!(close_of(&mut events).await, want, "events");
    tokio::time::timeout(Duration::from_secs(10), server)
        .await
        .expect("the server stopped")
        .unwrap()
        .unwrap();
}

/// A client that never reads (the close frame sits unread in its socket)
/// can't hold the stop up: it ends within the wait for sockets to close,
/// on routes that run `go_away` (kernel channels, a room).
#[tokio::test(flavor = "multi_thread")]
async fn a_silent_client_does_not_hold_the_stop_up() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("a.ipynb"),
        r#"{ "cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }"#,
    )
    .unwrap();
    let (addr, stop, server) = serve(root.path()).await;
    let (_, kernel) = call(
        &addr,
        "POST",
        "/api/kernels",
        Some(json!({"name": "local"})),
    )
    .await;
    let (_, session) = call(
        &addr,
        "PUT",
        "/api/collaboration/session/a.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
    )
    .await;
    // Connected, then never polled again: nothing reads, nothing answers.
    let (_channels, _) = tokio_tungstenite::connect_async(ws_request(format!(
        "ws://{addr}/api/kernels/{}/channels",
        kernel["id"].as_str().unwrap()
    )))
    .await
    .unwrap();
    let (_room, _) = tokio_tungstenite::connect_async(ws_request(format!(
        "ws://{addr}/api/collaboration/room/json:notebook:{}?sessionId={}",
        session["fileId"].as_str().unwrap(),
        session["sessionId"].as_str().unwrap()
    )))
    .await
    .unwrap();
    let (_, status) = call(&addr, "GET", "/api/status", None).await;
    assert_eq!(status["connections"], 1, "{status}");

    let started = std::time::Instant::now();
    stop.send(()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server)
        .await
        .expect("the server stopped though a client never answered")
        .unwrap()
        .unwrap();
    // A handler waits up to 750 ms for the client's close, and the stop
    // waits for the handlers, at most two seconds in all.
    assert!(
        started.elapsed() >= Duration::from_millis(700),
        "stopped after {:?}, before the handlers were done with their sockets",
        started.elapsed()
    );
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "stopped after {:?}",
        started.elapsed()
    );
}

/// The process may exit the moment `run_with` returns, as `ganymede serve`
/// and the app's FFI do: every socket has already been sent its close by
/// then, though the handlers run on tasks the dropped runtime would end.
#[tokio::test(flavor = "multi_thread")]
async fn every_socket_hears_goodbye_though_the_runtime_is_dropped_at_once() {
    const SOCKETS: usize = 300;
    let root = tempfile::tempdir().unwrap();
    let cfg = Config {
        port: 0,
        token: Some("t".into()),
        root_dir: root.path().into(),
        cookie_secret_file: Some(root.path().join("secret")),
        notary_dir: Some(root.path().join("notary")),
        ..Default::default()
    };
    let (url_tx, url_rx) = std::sync::mpsc::channel();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(1);
    // The server on a runtime of its own, dropped right after `run_with`
    // returns, as `main` does.
    let server = std::thread::spawn(move || {
        // One worker, so the handlers queue behind the server's own task.
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let app = Arc::new(App);
        let result = rt.block_on(run_with(
            cfg,
            Startup {
                on_listening: Some(Box::new(move |url: &str| {
                    let _ = url_tx.send(url.to_string());
                })),
                stop: Some(stop_rx),
                kernelspecs: Some(app.clone()),
                provisioner: Some(app.clone()),
                transports: Some(app),
                room_locks: RoomLocks::Off,
                ..Default::default()
            },
        ));
        drop(rt);
        result
    });
    let url = tokio::task::spawn_blocking(move || url_rx.recv().unwrap())
        .await
        .unwrap();
    let addr = url.trim_start_matches("http://").split('/').next().unwrap();

    // Clients that read as they would in a browser, each noting the close
    // it was sent.
    let mut readers = Vec::new();
    for _ in 0..SOCKETS {
        let (mut ws, _) = tokio_tungstenite::connect_async(ws_request(format!(
            "ws://{addr}/api/events/subscribe"
        )))
        .await
        .unwrap();
        readers.push(tokio::spawn(async move {
            tokio::time::timeout(Duration::from_secs(10), async {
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
        }));
    }
    let (_, status) = call(addr, "GET", "/api/status", None).await;
    assert_eq!(status["remote_connections"], 0, "{status}");

    stop_tx.send(()).await.unwrap();
    tokio::task::spawn_blocking(move || server.join().unwrap())
        .await
        .unwrap()
        .unwrap();
    let want = Some((1001, "server shutting down".to_string()));
    let mut heard = 0;
    for r in readers {
        if r.await.unwrap() == want {
            heard += 1;
        }
    }
    assert_eq!(heard, SOCKETS, "sockets that heard 1001 with the reason");
}
