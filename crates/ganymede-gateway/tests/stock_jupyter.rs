//! A machine mounted under `/machines/{id}/` that is a stock `jupyter_server`
//! (ganymede#1094): by token, by password (the login form, `_xsrf` and the
//! session cookie), and by token under a `base_url`, as a JupyterHub
//! single-user server has. Contents, files, a kernel run over its websocket,
//! and the routes the server does not have.
//!
//! Finds `jupyter` as the CLI end-to-end tests do (`GANYMEDE_E2E_JUPYTER`,
//! else `PATH`) and skips with a note when there is none, unless
//! `GANYMEDE_E2E_REQUIRE_JUPYTER=1`. The kernel part skips when the server
//! has no `python3` kernelspec (no ipykernel), unless
//! `GANYMEDE_E2E_KERNELS` lists `python3`.

use async_trait::async_trait;
use futures::{SinkExt, StreamExt};
use ganymede_gateway::mount::Machines;
use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
use ganymede_kernel_host::{
    in_process, in_process_pair, KernelTransport, Kernelspec, KernelspecSource, LaunchOptions,
    LaunchedKernel, Provisioner, TransportFactory,
};
use ganymede_server::config::Config;
use ganymede_server::serve::{run_with, Startup};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message as WsMsg;

const LOCAL_TOKEN: &str = "local-token";
const PASSWORD: &str = "pw with spaces & = +";
/// How long any one wait takes before the test gives up.
const WAIT: Duration = Duration::from_secs(60);

/// The reference `jupyter` command, if there is one.
fn jupyter() -> Option<PathBuf> {
    let found = std::env::var_os("GANYMEDE_E2E_JUPYTER")
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("PATH").and_then(|p| {
                std::env::split_paths(&p)
                    .map(|d| d.join("jupyter"))
                    .find(|j| j.is_file())
            })
        });
    if found.is_none() {
        assert!(
            std::env::var("GANYMEDE_E2E_REQUIRE_JUPYTER").as_deref() != Ok("1"),
            "GANYMEDE_E2E_REQUIRE_JUPYTER=1 but no jupyter found"
        );
        eprintln!("skipping: no reference jupyter (set GANYMEDE_E2E_JUPYTER)");
    }
    found
}

/// The Python `jupyter` runs on: the interpreter on its `#!` line, else one
/// beside it, else `python3`.
fn python_of(jupyter: &Path) -> PathBuf {
    let shebang = std::fs::read_to_string(jupyter)
        .ok()
        .and_then(|s| s.lines().next().map(String::from))
        .and_then(|l| l.strip_prefix("#!").map(|p| p.trim().to_string()))
        .map(PathBuf::from)
        .filter(|p| p.is_file());
    if let Some(p) = shebang {
        return p;
    }
    let dir = jupyter.parent().unwrap_or(Path::new("."));
    ["python3", "python"]
        .iter()
        .map(|n| dir.join(n))
        .find(|p| p.is_file())
        .unwrap_or_else(|| PathBuf::from("python3"))
}

/// The hash `jupyter_server` wants for `password`.
fn hashed(python: &Path, password: &str) -> String {
    let out = Command::new(python)
        .args([
            "-c",
            "import sys; from jupyter_server.auth import passwd; print(passwd(sys.argv[1]))",
            password,
        ])
        .output()
        .expect("run python to hash the password");
    assert!(
        out.status.success(),
        "passwd failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

/// How a server lets a client in.
#[derive(Clone, Copy)]
enum Auth {
    Token,
    Password,
}

/// A running `jupyter server`, killed when dropped.
struct Jupyter {
    child: Child,
    /// `http://127.0.0.1:port/base/`.
    url: String,
    token: String,
    log: PathBuf,
    root: tempfile::TempDir,
    _state: tempfile::TempDir,
}

impl Drop for Jupyter {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if std::thread::panicking() {
            if let Ok(log) = std::fs::read_to_string(&self.log) {
                eprintln!("--- jupyter server log ---\n{log}");
            }
        }
    }
}

/// The port from the `jpserver-*.json` the server writes to its runtime dir.
fn info_port(runtime: &Path) -> Option<u16> {
    std::fs::read_dir(runtime).ok()?.flatten().find_map(|e| {
        let name = e.file_name();
        let name = name.to_str()?;
        if !(name.starts_with("jpserver-") && name.ends_with(".json")) {
            return None;
        }
        let v: Value = serde_json::from_str(&std::fs::read_to_string(e.path()).ok()?).ok()?;
        u16::try_from(v["port"].as_u64()?).ok()
    })
}

/// Whether the jupyter_server on `port` serves its login page at `path`
/// (which sets `_xsrf`): only a jupyter_server does, so a program that took
/// the port in the meantime doesn't count.
fn serves_login(port: u16, path: &str) -> bool {
    use std::io::{Read, Write};
    let Ok(mut s) = std::net::TcpStream::connect(("127.0.0.1", port)) else {
        return false;
    };
    let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
    let _ = s.set_write_timeout(Some(Duration::from_secs(2)));
    let req = format!("GET {path}login HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\n\r\n");
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut out = String::new();
    let _ = s.read_to_string(&mut out);
    out.starts_with("HTTP/1.1 200") && out.to_ascii_lowercase().contains("set-cookie: _xsrf=")
}

/// Starts `jupyter server` and waits until it serves its login page. It
/// picks its own port (`--ServerApp.port=0`), and in 2.x binds and releases
/// it before listening, so a program may take it in between: the server
/// then exits with "already in use" and the start is tried again, up to
/// three times.
fn start_jupyter(jupyter: &Path, auth: Auth, base_url: &str) -> Jupyter {
    let mut lost = Vec::new();
    for _ in 0..3 {
        match try_start(jupyter, auth, base_url) {
            Ok(server) => return server,
            Err(log) => lost.push(log),
        }
    }
    panic!(
        "jupyter_server lost its port three times:\n{}",
        lost.join("\n---\n")
    );
}

fn try_start(jupyter: &Path, auth: Auth, base_url: &str) -> Result<Jupyter, String> {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    // nbformat writes the signing key there but does not create the dir.
    std::fs::create_dir(state.path().join("notary")).unwrap();
    let token = match auth {
        Auth::Token => "stock-token".to_string(),
        Auth::Password => String::new(),
    };
    let log = state.path().join("jupyter.log");
    let mut cmd = Command::new(jupyter);
    cmd.args([
        "server",
        "--no-browser",
        "--allow-root",
        "--ServerApp.port=0",
        "--ServerApp.port_retries=0",
        "--FileContentsManager.delete_to_trash=False",
    ])
    .arg(format!("--IdentityProvider.token={token}"))
    .arg(format!("--ServerApp.base_url={base_url}"))
    // Canonical: on macOS the temp dir is under `/var`, a link to
    // `/private/var`, and jupyter_server's `files/` refuses a path whose
    // real location is outside the root as it was given.
    .arg(format!(
        "--ServerApp.root_dir={}",
        root.path().canonicalize().unwrap().display()
    ))
    .arg(format!(
        "--NotebookNotary.data_dir={}",
        state.path().join("notary").display()
    ));
    if matches!(auth, Auth::Password) {
        cmd.arg(format!(
            "--PasswordIdentityProvider.hashed_password={}",
            hashed(&python_of(jupyter), PASSWORD)
        ));
    }
    let mut child = cmd
        .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
        .env("JUPYTER_DATA_DIR", state.path().join("data"))
        .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
        .stdout(Stdio::null())
        .stderr(std::fs::File::create(&log).unwrap())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + WAIT;
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            let text = std::fs::read_to_string(&log).unwrap_or_default();
            if text.contains("already in use") {
                return Err(text);
            }
            panic!("jupyter_server exited with {status} before answering:\n{text}");
        }
        if let Some(port) = info_port(&state.path().join("runtime")) {
            if serves_login(port, base_url) {
                return Ok(Jupyter {
                    child,
                    url: format!("http://127.0.0.1:{port}{base_url}"),
                    token,
                    log,
                    root,
                    _state: state,
                });
            }
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!(
                "jupyter_server did not answer in {WAIT:?}:\n{}",
                std::fs::read_to_string(&log).unwrap_or_default()
            );
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// The local server's kernels: in-process fakes, which the test never uses
/// (it only goes to the mounted machine) but the server wants.
struct Fakes;

impl KernelspecSource for Fakes {
    fn list(&self) -> ganymede_kernel_host::Result<Vec<Kernelspec>> {
        Ok(Vec::new())
    }
}

#[async_trait]
impl Provisioner for Fakes {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        Ok(in_process())
    }
}

#[async_trait]
impl TransportFactory for Fakes {
    async fn connect(&self, _: &LaunchedKernel) -> ganymede_kernel_host::Result<KernelTransport> {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        Ok(host)
    }
}

/// A local Ganymede server with a machine registry, and its stopper.
struct Local {
    addr: String,
    machines: Arc<Machines>,
    _stop: tokio::sync::mpsc::Sender<()>,
    _root: tempfile::TempDir,
}

async fn local() -> Local {
    let root = tempfile::tempdir().unwrap();
    let work = root.path().join("work");
    std::fs::create_dir(&work).unwrap();
    let cfg = Config {
        port: 0,
        token: Some(LOCAL_TOKEN.into()),
        root_dir: work,
        cookie_secret_file: Some(root.path().join("cookie")),
        notary_dir: Some(root.path().join("notary")),
        ..Default::default()
    };
    let (url_tx, url_rx) = tokio::sync::oneshot::channel();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(1);
    let machines = Arc::new(Machines::new());
    let for_server = machines.clone();
    let fakes = Arc::new(Fakes);
    tokio::spawn(async move {
        if let Err(e) = run_with(
            cfg,
            Startup {
                on_listening: Some(Box::new(move |url: &str| {
                    let _ = url_tx.send(url.to_string());
                })),
                stop: Some(stop_rx),
                room_locks: ganymede_server::serve::RoomLocks::Off,
                kernelspecs: Some(fakes.clone()),
                provisioner: Some(fakes.clone()),
                transports: Some(fakes),
                machines: Some(for_server),
                ..Default::default()
            },
        )
        .await
        {
            panic!("the local server failed: {e:#}");
        }
    });
    let url = url_rx.await.unwrap();
    Local {
        addr: url
            .trim_start_matches("http://")
            .split('/')
            .next()
            .unwrap()
            .to_string(),
        machines,
        _stop: stop_tx,
        _root: root,
    }
}

// rustls deprecated its ring provider; the gateway uses ring (see src/lib.rs).
#[expect(deprecated)]
fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .tls_backend_preconfigured(
            rustls::ClientConfig::builder_with_provider(Arc::new(
                rustls::crypto::ring::default_provider(),
            ))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(rustls::RootCertStore::empty())
            .with_no_client_auth(),
        )
        .redirect(reqwest::redirect::Policy::none())
        .timeout(WAIT)
        .build()
        .unwrap()
}

impl Local {
    /// A request to `path` of machine `stock`, with the local token.
    fn call(&self, method: reqwest::Method, path: &str) -> reqwest::RequestBuilder {
        client()
            .request(
                method,
                format!("http://{}/machines/stock/{path}", self.addr),
            )
            .header("Authorization", format!("token {LOCAL_TOKEN}"))
    }

    async fn json(&self, method: reqwest::Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut req = self.call(method, path);
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        let text = resp.text().await.unwrap();
        (
            status,
            serde_json::from_str(&text).unwrap_or(Value::String(text)),
        )
    }
}

/// One `execute_request` for `code` on a kernel's channels.
fn execute_request(session: &str, msg_id: &str, code: &str) -> String {
    json!({
        "header": {
            "msg_id": msg_id, "msg_type": "execute_request", "username": "",
            "session": session, "date": "2026-12-07T00:00:00Z", "version": "5.3",
        },
        "parent_header": {},
        "metadata": {},
        "content": {
            "code": code, "silent": false, "store_history": true,
            "user_expressions": {}, "allow_stdin": false, "stop_on_error": true,
        },
        "channel": "shell",
        "buffers": [],
    })
    .to_string()
}

/// Everything a mounted stock server does, through the mount.
async fn scenario(jupyter_bin: &Path, auth: Auth, base_url: &str) {
    let server = start_jupyter(jupyter_bin, auth, base_url);
    let local = local().await;
    match auth {
        Auth::Token => local
            .machines
            .add("stock", &server.url, Some(&server.token))
            .unwrap(),
        Auth::Password => local
            .machines
            .add_with_password("stock", &server.url, PASSWORD)
            .unwrap(),
    }
    use reqwest::Method;

    // The machine answers for itself.
    let (status, body) = local.json(Method::GET, "api/status", None).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["started"].is_string(), "{body}");

    // A notebook written and read back: a change, which a stock server
    // checks the XSRF token of unless the client came in by token.
    let notebook = json!({
        "type": "notebook",
        "format": "json",
        "content": {
            "cells": [{
                "cell_type": "code", "metadata": {}, "execution_count": null,
                "outputs": [], "source": "1 + 1",
            }],
            "metadata": {}, "nbformat": 4, "nbformat_minor": 5,
        },
    });
    let (status, body) = local
        .json(Method::PUT, "api/contents/stock.ipynb", Some(notebook))
        .await;
    assert_eq!(status, 201, "{body}");
    let on_disk = std::fs::read_to_string(server.root.path().join("stock.ipynb")).unwrap();
    assert!(on_disk.contains("1 + 1"), "{on_disk}");
    let (status, body) = local
        .json(Method::GET, "api/contents/stock.ipynb?content=1", None)
        .await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["content"]["cells"][0]["source"], "1 + 1", "{body}");

    // `files/` checks the XSRF token on a GET as well.
    let resp = local
        .call(Method::GET, "files/stock.ipynb")
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    assert!(resp.text().await.unwrap().contains("1 + 1"));

    // Nothing the machine set reaches the page: its `_xsrf` and its login
    // cookie (named for its port), as opposed to the local server's own.
    let resp = local.call(Method::GET, "api/status").send().await.unwrap();
    let port = server
        .url
        .split(':')
        .nth(2)
        .unwrap()
        .split('/')
        .next()
        .unwrap();
    for v in resp.headers().get_all("set-cookie") {
        let c = v.to_str().unwrap();
        assert!(
            !c.starts_with("_xsrf=") && !c.contains(&format!("-{port}=")),
            "{c}"
        );
    }

    // Routes the machine does not have are its own 404s (and the mount
    // would have answered with JSON).
    for path in [
        "api/collaboration/rooms",
        "api/metrics/v1/kernel_usage/get_kernel_usage/none",
    ] {
        let (status, body) = local.json(Method::GET, path, None).await;
        assert_eq!(status, 404, "{path}: {body}");
        // jupyter_server's own 404 page, not the mount's (its JSON
        // `{"message": "Not Found", "reason": null}`).
        let page = body.as_str().unwrap_or_default();
        assert!(
            page.contains("<title>Jupyter Server</title>") && page.contains("404 : Not Found"),
            "{path}: {body}"
        );
    }

    // A kernel, run over its websocket.
    let (status, specs) = local.json(Method::GET, "api/kernelspecs", None).await;
    assert_eq!(status, 200, "{specs}");
    if specs["kernelspecs"]["python3"].is_null() {
        assert!(
            !std::env::var("GANYMEDE_E2E_KERNELS")
                .unwrap_or_default()
                .split(',')
                .any(|k| k.trim() == "python3"),
            "GANYMEDE_E2E_KERNELS wants python3 but the server has no such kernelspec: {specs}"
        );
        eprintln!("skipping: the kernel part, the server has no python3 kernelspec");
    } else {
        run_a_kernel(&local).await;
    }

    // A terminal, opened and closed through the mount (its websocket is
    // `terminals/websocket/{name}`, which the mount's tests cover).
    let (status, term) = local.json(Method::POST, "api/terminals", None).await;
    assert_eq!(status, 200, "{term}");
    let name = term["name"].as_str().expect("a terminal name").to_string();
    let (status, list) = local.json(Method::GET, "api/terminals", None).await;
    assert_eq!(status, 200, "{list}");
    assert!(
        list.as_array()
            .is_some_and(|l| l.iter().any(|t| t["name"] == name.as_str())),
        "{list}"
    );
    let (status, body) = local
        .json(Method::DELETE, &format!("api/terminals/{name}"), None)
        .await;
    assert_eq!(status, 204, "{body}");

    // The notebook is deleted through the mount as well.
    let (status, body) = local
        .json(Method::DELETE, "api/contents/stock.ipynb", None)
        .await;
    assert_eq!(status, 204, "{body}");
    assert!(!server.root.path().join("stock.ipynb").exists());
}

async fn run_a_kernel(local: &Local) {
    use reqwest::Method;
    let (status, kernel) = local
        .json(
            Method::POST,
            "api/kernels",
            Some(json!({"name": "python3"})),
        )
        .await;
    assert_eq!(status, 201, "{kernel}");
    let id = kernel["id"].as_str().unwrap().to_string();

    let mut req = format!(
        "ws://{}/machines/stock/api/kernels/{id}/channels?session_id=test",
        local.addr
    )
    .into_client_request()
    .unwrap();
    req.headers_mut().insert(
        "Authorization",
        format!("token {LOCAL_TOKEN}").parse().unwrap(),
    );
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    ws.send(WsMsg::Text(execute_request("test", "run-1", "1+1").into()))
        .await
        .unwrap();
    let result = tokio::time::timeout(WAIT, async {
        while let Some(frame) = ws.next().await {
            let WsMsg::Text(text) = frame.unwrap() else {
                continue;
            };
            let msg: Value = serde_json::from_str(text.as_str()).unwrap();
            if msg["parent_header"]["msg_id"] == "run-1" && msg["msg_type"] == "execute_result" {
                return msg;
            }
        }
        panic!("the socket ended before an execute_result");
    })
    .await
    .expect("no execute_result in time");
    assert_eq!(result["content"]["data"]["text/plain"], "2", "{result}");
    drop(ws);

    let (status, body) = local
        .json(Method::DELETE, &format!("api/kernels/{id}"), None)
        .await;
    assert_eq!(status, 204, "{body}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stock_server_mounted_by_token() {
    let Some(j) = jupyter() else { return };
    scenario(&j, Auth::Token, "/").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stock_server_mounted_by_password() {
    let Some(j) = jupyter() else { return };
    scenario(&j, Auth::Password, "/").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stock_server_under_a_base_url_mounted_by_token() {
    let Some(j) = jupyter() else { return };
    scenario(&j, Auth::Token, "/user/alice/").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stock_server_under_a_base_url_mounted_by_password() {
    let Some(j) = jupyter() else { return };
    scenario(&j, Auth::Password, "/user/alice/").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stock_server_that_refuses_the_password() {
    let Some(j) = jupyter() else { return };
    let server = start_jupyter(&j, Auth::Password, "/");
    let local = local().await;
    local
        .machines
        .add_with_password("stock", &server.url, "not the password")
        .unwrap();
    let resp = local
        .call(reqwest::Method::GET, "api/status")
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 502);
    let text = resp.text().await.unwrap();
    assert!(
        text.contains("machine stock refused the password"),
        "{text}"
    );
    assert!(!text.contains("not the password"), "{text}");
}
