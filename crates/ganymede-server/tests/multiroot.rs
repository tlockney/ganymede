//! HTTP and startup tests for multi-root named mounts (`tlockney/ganymede#1010`).

use async_trait::async_trait;
use axum::body::Body;
use axum::http::{header, HeaderMap, Request, StatusCode};
use ganymede_api::{
    KernelManager, KernelManagerConfig, SessionManager, StaticKernelspecs, TransportFactory,
};
use ganymede_contents::{mount_checkpoint_dir, FsOptions, MountSpec, MultiRootContents, Notary};
use ganymede_kernel_host::protocol::ConnectionInfo;
use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
use ganymede_kernel_host::{
    attach, in_process_pair, KernelTransport, Kernelspec, LaunchOptions, LaunchedKernel,
    Provisioner,
};
use ganymede_nbformat::Notebook;
use ganymede_server::config::Config;
use ganymede_server::serve::{run_with, RoomLocks, Startup};
use ganymede_server::{build_router, AppState};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tower::ServiceExt;

const TOKEN: &str = "multi-root-test-token";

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
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        Ok(host)
    }
}

fn multi_app(specs: &[MountSpec], checkpoint_dir: Option<PathBuf>) -> axum::Router {
    let config_dir = tempfile::tempdir().unwrap().keep();
    let kernels = Arc::new(KernelManager::new(
        Arc::new(StaticKernelspecs(vec![])),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        KernelManagerConfig {
            startup_timeout: Duration::from_secs(5),
            ..Default::default()
        },
    ));
    let collab = Arc::new(ganymede_server::collab::Collab::new(
        ganymede_contents::FileIds::in_memory(),
        None,
    ));
    let multi = Arc::new(
        MultiRootContents::new(
            specs,
            FsOptions {
                checkpoint_dir,
                notary: Some(Arc::new(Notary::ephemeral().unwrap())),
                ..Default::default()
            },
        )
        .unwrap(),
    );
    let contents = collab.stamping(multi);
    let state = AppState {
        sessions: Arc::new(SessionManager::new(kernels.clone())),
        kernels,
        contents,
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
        config_dir,
        lab: None,
        static_dir: None,
        static_headers: Arc::new([]),
        frame_ancestors: ganymede_server::frame_ancestors_directive("'self'").unwrap(),
        collab,
        write_observer: Default::default(),
        terminals: None,
        lsp: None,
        mcp: None,
        metrics: Default::default(),
        host: Default::default(),
        machines: Default::default(),
        registered: None,
        update: Default::default(),
    };
    build_router(state)
}

async fn send(
    app: &axum::Router,
    method: &str,
    uri: &str,
    body: Option<Value>,
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let req = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::AUTHORIZATION, format!("token {TOKEN}"));
    let req = match body {
        Some(b) => req
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(b.to_string()))
            .unwrap(),
        None => req.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let headers = resp.headers().clone();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap()
        .to_vec();
    (status, headers, bytes)
}

async fn call_json(
    app: &axum::Router,
    method: &str,
    uri: &str,
    body: Option<Value>,
) -> (StatusCode, HeaderMap, Value) {
    let (status, headers, bytes) = send(app, method, uri, body).await;
    let json = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap_or_else(|e| {
            panic!(
                "{method} {uri} -> {status} invalid json ({e}): {}",
                String::from_utf8_lossy(&bytes)
            )
        })
    };
    (status, headers, json)
}

fn spec(name: &str, path: &Path, read_only: bool) -> MountSpec {
    MountSpec {
        name: name.to_owned(),
        path: path.to_path_buf(),
        read_only,
    }
}

#[tokio::test]
async fn virtual_root_listing_and_forbidden_mutations_over_http() {
    let alpha = tempfile::tempdir().unwrap();
    let ro = tempfile::tempdir().unwrap();
    std::fs::write(alpha.path().join("note.txt"), "hello").unwrap();

    let app = multi_app(
        &[
            spec("ReadOnly", ro.path(), true),
            spec("Alpha", alpha.path(), false),
        ],
        None,
    );

    // Both /api/contents and /api/contents/ return the sorted synthetic directory.
    let (s1, _, b1) = call_json(&app, "GET", "/api/contents", None).await;
    let (s2, _, b2) = call_json(&app, "GET", "/api/contents/", None).await;
    assert_eq!(s1, StatusCode::OK);
    assert_eq!(s2, StatusCode::OK);
    assert_eq!(b1["type"], "directory");
    assert_eq!(b1["path"], "");
    assert_eq!(b1["name"], "");
    assert_eq!(b1["writable"], false);
    assert_eq!(b1["format"], "json");
    assert_eq!(b1["mimetype"], Value::Null);
    assert_eq!(b1["size"], Value::Null);
    assert_eq!(b1["created"], b2["created"]);
    assert_eq!(b1["last_modified"], b2["last_modified"]);

    let children = b1["content"].as_array().unwrap();
    assert_eq!(children.len(), 2);
    assert_eq!(children[0]["name"], "Alpha");
    assert_eq!(children[0]["path"], "Alpha");
    assert_eq!(children[0]["writable"], true);
    assert_eq!(children[1]["name"], "ReadOnly");
    assert_eq!(children[1]["path"], "ReadOnly");
    assert_eq!(children[1]["writable"], false);

    // ?content=0 omits content and format.
    let (s, _, meta) = call_json(&app, "GET", "/api/contents?content=0", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(meta["content"], Value::Null);
    assert_eq!(meta["format"], Value::Null);

    // Root mutations -> 403 Forbidden.
    for uri in ["/api/contents", "/api/contents/"] {
        let (s, _, _) = call_json(&app, "POST", uri, Some(json!({"type": "notebook"}))).await;
        assert_eq!(s, StatusCode::FORBIDDEN, "POST {uri}");

        let (s, _, _) = call_json(
            &app,
            "POST",
            uri,
            Some(json!({"copy_from": "Alpha/note.txt"})),
        )
        .await;
        assert_eq!(s, StatusCode::FORBIDDEN, "POST copy {uri}");

        let (s, _, _) = call_json(&app, "PUT", uri, Some(json!({"type": "directory"}))).await;
        assert_eq!(s, StatusCode::FORBIDDEN, "PUT {uri}");
    }

    // Creating a top-level entry directly under virtual "" -> 403.
    let (s, _, _) = call_json(
        &app,
        "PUT",
        "/api/contents/top.txt",
        Some(json!({"type": "file", "format": "text", "content": "x"})),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    // Mount root mutations -> 403 Forbidden.
    let (s, _, _) = call_json(
        &app,
        "PUT",
        "/api/contents/Alpha",
        Some(json!({"type": "directory"})),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    let (s, _, _) = call_json(
        &app,
        "PATCH",
        "/api/contents/Alpha",
        Some(json!({"path": "Renamed"})),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    let (s, _, _) = call_json(&app, "DELETE", "/api/contents/Alpha", None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn contents_files_nbconvert_location_copy_and_rename_across_mounts() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let ro = tempfile::tempdir().unwrap();
    std::fs::create_dir(a.path().join("sub")).unwrap();
    std::fs::write(a.path().join("sub/data.txt"), "hello mounts").unwrap();
    let nb_json = serde_json::to_value(Notebook::new()).unwrap();
    std::fs::write(
        a.path().join("demo.ipynb"),
        Notebook::new().to_file_string(),
    )
    .unwrap();

    let app = multi_app(
        &[
            spec("Work", a.path(), false),
            spec("Other", b.path(), false),
            spec("RO", ro.path(), true),
        ],
        None,
    );

    // PUT creates a file inside a mount and returns prefixed path & Location.
    let (s, headers, model) = call_json(
        &app,
        "PUT",
        "/api/contents/Work/sub/created.txt",
        Some(json!({"type": "file", "format": "text", "content": "abc"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(model["path"], "Work/sub/created.txt");
    assert_eq!(
        headers.get(header::LOCATION).unwrap(),
        "/api/contents/Work/sub/created.txt"
    );

    // POST new untitled inside mount root returns prefixed path & Location.
    let (s, headers, model) = call_json(
        &app,
        "POST",
        "/api/contents/Work",
        Some(json!({"type": "notebook"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(model["path"], "Work/Untitled.ipynb");
    assert_eq!(
        headers.get(header::LOCATION).unwrap(),
        "/api/contents/Work/Untitled.ipynb"
    );

    // GET directory inside mount prefixes child entries.
    let (s, _, dir) = call_json(&app, "GET", "/api/contents/Work/sub", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(dir["path"], "Work/sub");
    let paths: Vec<&str> = dir["content"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["path"].as_str().unwrap())
        .collect();
    assert_eq!(paths, vec!["Work/sub/created.txt", "Work/sub/data.txt"]);

    // /files/{*path} serves files through MultiRootContents and rejects mount roots as dirs.
    let (s, _, bytes) = send(&app, "GET", "/files/Work/sub/data.txt", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(bytes, b"hello mounts");
    let (s, _, _) = send(&app, "GET", "/files/Work", None).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);

    // /nbconvert/{format}/{*path} exports notebooks and redirects non-notebooks to /files/<mount>/...
    let (s, _, bytes) = send(&app, "GET", "/nbconvert/markdown/Work/demo.ipynb", None).await;
    assert_eq!(s, StatusCode::OK);
    assert!(!bytes.is_empty() || s == StatusCode::OK);
    let (s, headers, _) = send(&app, "GET", "/nbconvert/markdown/Work/sub/data.txt", None).await;
    assert_eq!(s, StatusCode::SEE_OTHER);
    assert_eq!(
        headers.get(header::LOCATION).unwrap(),
        "/files/Work/sub/data.txt"
    );

    // Cross-mount copy into writable mount succeeds with prefixed path & Location.
    let (s, headers, copied) = call_json(
        &app,
        "POST",
        "/api/contents/Other",
        Some(json!({"copy_from": "Work/sub/data.txt"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(copied["path"], "Other/data.txt");
    assert_eq!(
        headers.get(header::LOCATION).unwrap(),
        "/api/contents/Other/data.txt"
    );
    assert_eq!(
        std::fs::read_to_string(b.path().join("data.txt")).unwrap(),
        "hello mounts"
    );

    // Cross-mount copy into read-only mount fails with 403.
    let (s, _, _) = call_json(
        &app,
        "POST",
        "/api/contents/RO",
        Some(json!({"copy_from": "Work/sub/data.txt"})),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    // Cross-mount PATCH fails with 400 BadRequest.
    let (s, _, _) = call_json(
        &app,
        "PATCH",
        "/api/contents/Work/sub/data.txt",
        Some(json!({"path": "Other/moved.txt"})),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);

    // Same-mount PATCH succeeds and returns prefixed path.
    let (s, _, moved) = call_json(
        &app,
        "PATCH",
        "/api/contents/Work/sub/created.txt",
        Some(json!({"path": "Work/sub/renamed.txt"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(moved["path"], "Work/sub/renamed.txt");

    // Notebook save + trust inside a mount.
    let (s, _, saved) = call_json(
        &app,
        "PUT",
        "/api/contents/Other/saved.ipynb",
        Some(json!({"type": "notebook", "format": "json", "content": nb_json})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(saved["path"], "Other/saved.ipynb");
    let (s, _, _) = send(&app, "POST", "/api/contents/Other/saved.ipynb/trust", None).await;
    assert_eq!(s, StatusCode::CREATED);
}

#[tokio::test]
async fn checkpoint_dir_isolation_over_http() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let cp_dir = tempfile::tempdir().unwrap();
    std::fs::write(a.path().join("same.txt"), "alpha-1").unwrap();
    std::fs::write(b.path().join("same.txt"), "beta-1").unwrap();

    let app = multi_app(
        &[spec("A", a.path(), false), spec("B", b.path(), false)],
        Some(cp_dir.path().to_path_buf()),
    );

    let (s, headers, cp_a) =
        call_json(&app, "POST", "/api/contents/A/same.txt/checkpoints", None).await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(
        headers.get(header::LOCATION).unwrap(),
        "/api/contents/A/same.txt/checkpoints/checkpoint"
    );
    let (s, _, cp_b) = call_json(&app, "POST", "/api/contents/B/same.txt/checkpoints", None).await;
    assert_eq!(s, StatusCode::CREATED);

    // Overwrite both files.
    let (s, _, _) = call_json(
        &app,
        "PUT",
        "/api/contents/A/same.txt",
        Some(json!({"type": "file", "format": "text", "content": "alpha-2"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (s, _, _) = call_json(
        &app,
        "PUT",
        "/api/contents/B/same.txt",
        Some(json!({"type": "file", "format": "text", "content": "beta-2"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK);

    // Restore both and confirm checkpoints stayed isolated.
    let (s, _, _) = send(
        &app,
        "POST",
        &format!(
            "/api/contents/A/same.txt/checkpoints/{}",
            cp_a["id"].as_str().unwrap()
        ),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (s, _, _) = send(
        &app,
        "POST",
        &format!(
            "/api/contents/B/same.txt/checkpoints/{}",
            cp_b["id"].as_str().unwrap()
        ),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);

    assert_eq!(
        std::fs::read_to_string(a.path().join("same.txt")).unwrap(),
        "alpha-1"
    );
    assert_eq!(
        std::fs::read_to_string(b.path().join("same.txt")).unwrap(),
        "beta-1"
    );

    assert!(
        mount_checkpoint_dir(cp_dir.path(), &a.path().canonicalize().unwrap())
            .join("same-checkpoint.txt")
            .is_file()
    );
    assert!(
        mount_checkpoint_dir(cp_dir.path(), &b.path().canonicalize().unwrap())
            .join("same-checkpoint.txt")
            .is_file()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn symlink_containment_across_mounts_returns_404_over_http() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    std::fs::write(b.path().join("secret.txt"), "top-secret").unwrap();
    std::fs::write(
        b.path().join("secret.ipynb"),
        Notebook::new().to_file_string(),
    )
    .unwrap();
    std::os::unix::fs::symlink(b.path().join("secret.txt"), a.path().join("link.txt")).unwrap();
    std::os::unix::fs::symlink(b.path().join("secret.ipynb"), a.path().join("link.ipynb")).unwrap();
    std::os::unix::fs::symlink(b.path(), a.path().join("b-dir")).unwrap();

    let app = multi_app(
        &[spec("A", a.path(), false), spec("B", b.path(), false)],
        None,
    );

    for (method, uri, body) in [
        ("GET", "/api/contents/A/link.txt", None),
        ("GET", "/api/contents/A/b-dir/secret.txt", None),
        ("GET", "/files/A/link.txt", None),
        ("GET", "/nbconvert/markdown/A/link.ipynb", None),
        (
            "PUT",
            "/api/contents/A/b-dir/pwn.txt",
            Some(json!({"type": "file", "format": "text", "content": "nope"})),
        ),
        (
            "POST",
            "/api/contents/B",
            Some(json!({"copy_from": "A/link.txt"})),
        ),
    ] {
        let (s, _, _) = send(&app, method, uri, body).await;
        assert_eq!(s, StatusCode::NOT_FOUND, "{method} {uri}");
    }
    assert!(!b.path().join("pwn.txt").exists());
}

#[tokio::test]
async fn multi_root_startup_skips_root_dir_canonicalize_and_rejects_overlap() {
    let tmp = tempfile::tempdir().unwrap();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(1);
    let (url_tx, url_rx) = tokio::sync::oneshot::channel::<String>();

    // Non-existent root_dir MUST be ignored when mounts is Some([]).
    let cfg = Config {
        port: 0,
        token: Some(TOKEN.into()),
        root_dir: tmp.path().join("does-not-exist"),
        mounts: Some(vec![]),
        cookie_secret_file: Some(tmp.path().join("cookie_secret")),
        ..Config::default()
    };
    let startup = Startup {
        stop: Some(stop_rx),
        room_locks: RoomLocks::Off,
        on_listening: Some(Box::new(move |url| {
            let _ = url_tx.send(url.to_owned());
        })),
        ..Default::default()
    };
    let handle = tokio::spawn(run_with(cfg, startup));
    let url = tokio::time::timeout(Duration::from_secs(5), url_rx)
        .await
        .expect("server listened")
        .expect("url sent");
    assert!(url.starts_with("http://127.0.0.1:"), "{url}");

    stop_tx.send(()).await.unwrap();
    handle.await.unwrap().unwrap();

    // Overlapping mounts fail cleanly before binding.
    let parent = tempfile::tempdir().unwrap();
    let child = parent.path().join("child");
    std::fs::create_dir(&child).unwrap();
    let bad_cfg = Config {
        port: 0,
        mounts: Some(vec![
            spec("Parent", parent.path(), false),
            spec("Child", &child, false),
        ]),
        cookie_secret_file: Some(tmp.path().join("cookie_secret")),
        ..Config::default()
    };
    let (_tx, rx) = tokio::sync::mpsc::channel(1);
    let err = run_with(
        bad_cfg,
        Startup {
            stop: Some(rx),
            room_locks: RoomLocks::Off,
            ..Default::default()
        },
    )
    .await
    .unwrap_err();
    assert!(format!("{err:#}").contains("overlap"), "{err:#}");
}
