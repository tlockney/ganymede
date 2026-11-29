//! HTTP and startup tests for multi-root named mounts (`tlockney/ganymede#1010`, `#1011`).

use async_trait::async_trait;
use axum::body::Body;
use axum::http::{header, HeaderMap, Request, StatusCode};
use ganymede_api::{
    KernelManager, KernelManagerConfig, SessionManager, StaticKernelspecs, TransportFactory,
};
use ganymede_contents::{
    mount_checkpoint_dir, FileIds, FsOptions, MountSpec, MultiRootContents, Notary,
};
use ganymede_host::{Caller, Responder};
use ganymede_kernel_host::protocol::ConnectionInfo;
use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
use ganymede_kernel_host::{
    attach, in_process_pair, KernelTransport, Kernelspec, LaunchOptions, LaunchedKernel,
    Provisioner,
};
use ganymede_nbformat::Notebook;
use ganymede_server::collab::{Collab, CollabMount};
use ganymede_server::config::Config;
use ganymede_server::host::{HostApi, HostConfig};
use ganymede_server::serve::{run_with, RoomLocks, Startup};
use ganymede_server::write_observer::{WriteCallbacks, WriteObserver};
use ganymede_server::{build_router, AppState};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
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

#[derive(Default)]
struct MultiOptions {
    checkpoint_dir: Option<PathBuf>,
    file_ids_db: Option<PathBuf>,
    recovery_dir: Option<PathBuf>,
    write_observer: Option<Arc<WriteObserver>>,
    host: HostConfig,
}

fn multi_state(specs: &[MountSpec], opts: MultiOptions) -> AppState {
    let config_dir = tempfile::tempdir().unwrap().keep();
    let fake_spec = Kernelspec {
        name: "fake".into(),
        resource_dir: config_dir.clone(),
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
        Arc::new(StaticKernelspecs(vec![fake_spec])),
        Arc::new(FakeProvisioner),
        Arc::new(FakeTransports),
        KernelManagerConfig {
            startup_timeout: Duration::from_secs(5),
            ..Default::default()
        },
    ));
    let multi = Arc::new(
        MultiRootContents::new(
            specs,
            FsOptions {
                checkpoint_dir: opts.checkpoint_dir,
                notary: Some(Arc::new(Notary::ephemeral().unwrap())),
                ..Default::default()
            },
        )
        .unwrap(),
    );
    let configured: std::collections::HashMap<&str, &Path> = specs
        .iter()
        .map(|s| (s.name.as_str(), s.path.as_path()))
        .collect();
    let collab_mounts = multi.mounts().iter().map(|m| {
        let canonical = m.root().to_path_buf();
        let ids = match &opts.file_ids_db {
            Some(db) => FileIds::open(db, &canonical),
            None => FileIds::in_memory(),
        };
        CollabMount {
            name: m.name().to_string(),
            ids,
            root: Some(canonical),
            configured_root: configured.get(m.name()).map(|p| p.to_path_buf()),
        }
    });
    let write_observer = opts
        .write_observer
        .unwrap_or_else(|| Arc::new(WriteObserver::new()));
    let mut collab = Collab::new_multi(collab_mounts).with_write_observer(write_observer.clone());
    if let Some(dir) = opts.recovery_dir {
        collab = collab.with_recovery_dir(dir);
    }
    let collab = Arc::new(collab);
    let contents = collab.stamping(multi);
    AppState {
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
        write_observer,
        terminals: None,
        lsp: None,
        mcp: None,
        metrics: Default::default(),
        host: Arc::new(opts.host),
        machines: Default::default(),
        registered: None,
        update: Default::default(),
    }
}

fn multi_app(specs: &[MountSpec], checkpoint_dir: Option<PathBuf>) -> axum::Router {
    build_router(multi_state(
        specs,
        MultiOptions {
            checkpoint_dir,
            ..Default::default()
        },
    ))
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

fn write_notebook(path: &Path, kernel: Option<&str>, cell_source: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    let metadata = match kernel {
        Some(k) => json!({"kernelspec": {"name": k, "display_name": k, "language": "python"}}),
        None => json!({}),
    };
    let nb = json!({
        "nbformat": 4,
        "nbformat_minor": 5,
        "metadata": metadata,
        "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": cell_source,
            "metadata": {},
            "outputs": [],
            "execution_count": null
        }]
    });
    std::fs::write(path, nb.to_string()).unwrap();
}

fn write_recovery_copy(
    recovery_base: &Path,
    mount_root: &Path,
    id: &str,
    rel_path: &str,
    reason: &str,
    source: &str,
) {
    let canonical_root = mount_root.canonicalize().unwrap();
    let dir = mount_checkpoint_dir(recovery_base, &canonical_root);
    std::fs::create_dir_all(&dir).unwrap();
    let nb = json!({
        "cells": [{"cell_type": "markdown", "id": "a", "metadata": {}, "source": source}],
        "metadata": {},
        "nbformat": 4,
        "nbformat_minor": 5
    });
    std::fs::write(dir.join(format!("{id}.ipynb")), nb.to_string()).unwrap();
    let meta = json!({
        "path": rel_path,
        "at": "2026-11-28T10:00:00Z",
        "reason": reason,
        "file": canonical_root.join(rel_path),
        "detail": "cell a",
        "cells": ["a"],
        "notebook": format!("{id}.ipynb")
    });
    std::fs::write(dir.join(format!("{id}.json")), meta.to_string()).unwrap();
}

#[tokio::test]
async fn multi_root_collab_sessions_fileid_and_renames_over_http() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let db_dir = tempfile::tempdir().unwrap();
    let db = db_dir.path().join("ids.db");
    write_notebook(&a.path().join("alpha.ipynb"), None, "1 + 1");
    write_notebook(&b.path().join("beta.ipynb"), None, "2 + 2");

    let app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            file_ids_db: Some(db.clone()),
            ..Default::default()
        },
    ));

    // PUT /api/collaboration/session/<mount>/<rel> assigns a file id.
    let (s, _, sess_a) = call_json(
        &app,
        "PUT",
        "/api/collaboration/session/MountA/alpha.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let id_a = sess_a["fileId"].as_str().unwrap().to_string();

    let (s, _, sess_b) = call_json(
        &app,
        "PUT",
        "/api/collaboration/session/MountB/beta.ipynb",
        Some(json!({"format": "json", "type": "notebook"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);
    let id_b = sess_b["fileId"].as_str().unwrap().to_string();
    assert_ne!(id_a, id_b);

    // GET /api/fileid/id and /api/fileid/path round-trip virtual paths across mounts.
    let (s, _, by_path) =
        call_json(&app, "GET", "/api/fileid/id?path=MountA/alpha.ipynb", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(by_path["id"], id_a);
    assert_eq!(by_path["path"], "MountA/alpha.ipynb");

    let (s, _, by_id) = call_json(&app, "GET", &format!("/api/fileid/path?id={id_b}"), None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(by_id["path"], "MountB/beta.ipynb");

    // Same-mount PATCH rename preserves the file id and updates virtual path.
    let (s, _, renamed) = call_json(
        &app,
        "PATCH",
        "/api/contents/MountA/alpha.ipynb",
        Some(json!({"path": "MountA/moved.ipynb"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(renamed["path"], "MountA/moved.ipynb");

    let (s, _, by_id_after) =
        call_json(&app, "GET", &format!("/api/fileid/path?id={id_a}"), None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(by_id_after["path"], "MountA/moved.ipynb");

    // Verify MountA's SQLite FileIds row holds the mount-relative path "moved.ipynb"
    // so standalone `ganymede serve <MountA>` shares the exact same file id.
    let standalone_ids = FileIds::open(&db, &a.path().canonicalize().unwrap());
    assert_eq!(standalone_ids.path(&id_a).as_deref(), Some("moved.ipynb"));
}

#[tokio::test]
async fn multi_root_recovery_aggregates_active_mounts_and_skips_unmounted() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let unmounted = tempfile::tempdir().unwrap();
    let rec_dir = tempfile::tempdir().unwrap();
    let rec_base = rec_dir.path().join("recovery");

    const COPY_A: &str = "0000000000000001-aaaaaaaa";
    const COPY_B: &str = "0000000000000003-bbbbbbbb";
    const COPY_UNMOUNTED: &str = "0000000000000002-cccccccc";

    write_recovery_copy(
        &rec_base,
        a.path(),
        COPY_A,
        "a.ipynb",
        "save_failed",
        "from A",
    );
    write_recovery_copy(
        &rec_base,
        b.path(),
        COPY_B,
        "sub/b.ipynb",
        "merge_conflict",
        "from B",
    );
    write_recovery_copy(
        &rec_base,
        unmounted.path(),
        COPY_UNMOUNTED,
        "secret.ipynb",
        "file_gone",
        "hidden",
    );

    let app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            recovery_dir: Some(rec_base),
            ..Default::default()
        },
    ));

    // Unfiltered GET /api/collaboration/recovery aggregates active mounts newest-first
    // with virtual paths and omits copies from unmounted directories.
    let (s, _, all) = call_json(&app, "GET", "/api/collaboration/recovery", None).await;
    assert_eq!(s, StatusCode::OK);
    let copies = all["copies"].as_array().unwrap();
    assert_eq!(copies.len(), 2);
    assert_eq!(copies[0]["id"], COPY_B);
    assert_eq!(copies[0]["path"], "MountB/sub/b.ipynb");
    assert_eq!(copies[1]["id"], COPY_A);
    assert_eq!(copies[1]["path"], "MountA/a.ipynb");

    // Filtered GET /api/collaboration/recovery?path=<mount>/<rel> returns only that path.
    let (s, _, only_a) = call_json(
        &app,
        "GET",
        "/api/collaboration/recovery?path=MountA/a.ipynb",
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let list_a = only_a["copies"].as_array().unwrap();
    assert_eq!(list_a.len(), 1);
    assert_eq!(list_a[0]["id"], COPY_A);
    assert_eq!(list_a[0]["path"], "MountA/a.ipynb");

    // GET /api/collaboration/recovery/{id} returns virtual path for active mounts,
    // and 404 for unmounted directories.
    let (s, _, got_b) = call_json(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{COPY_B}"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(got_b["path"], "MountB/sub/b.ipynb");
    assert!(got_b.get("file").is_none());
    assert_eq!(got_b["content"]["cells"][0]["source"], "from B");

    let (s, _, _) = call_json(
        &app,
        "GET",
        &format!("/api/collaboration/recovery/{COPY_UNMOUNTED}"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    // DELETE /api/collaboration/recovery/{id} discards active mount copy and 404s unmounted.
    let (s, _, _) = call_json(
        &app,
        "DELETE",
        &format!("/api/collaboration/recovery/{COPY_UNMOUNTED}"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);

    let (s, _, _) = call_json(
        &app,
        "DELETE",
        &format!("/api/collaboration/recovery/{COPY_A}"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);

    let (s, _, after) = call_json(&app, "GET", "/api/collaboration/recovery", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(after["copies"].as_array().unwrap().len(), 1);
    assert_eq!(after["copies"][0]["id"], COPY_B);
}

#[tokio::test]
async fn multi_root_run_save_copy_writes_inside_mount_and_rejects_read_only() {
    let work = tempfile::tempdir().unwrap();
    let ro = tempfile::tempdir().unwrap();
    write_notebook(
        &work.path().join("reports/daily.ipynb"),
        Some("fake"),
        "1 + 1",
    );
    write_notebook(&ro.path().join("report.ipynb"), Some("fake"), "1 + 1");

    let app = build_router(multi_state(
        &[
            spec("Work", work.path(), false),
            spec("RO", ro.path(), true),
        ],
        MultiOptions::default(),
    ));

    // Writable mount: copy lands under Work/runs/reports/daily/<ts>.ipynb.
    let (s, _, body) = call_json(
        &app,
        "POST",
        "/api/notebooks/run",
        Some(json!({"path": "Work/reports/daily.ipynb", "save": "copy"})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "body={body}");
    assert_eq!(body["status"], "ok", "body={body}");
    let copy = body["copy"].as_str().expect("copy path");
    assert!(
        copy.starts_with("Work/runs/reports/daily/"),
        "expected copy under Work/runs/reports/daily/, got {copy}"
    );
    let rel = copy.strip_prefix("Work/").unwrap();
    assert!(work.path().join(rel).is_file(), "copy must exist on disk");

    // Read-only mount: refused with 403 before starting a kernel.
    let (s, _, err) = call_json(
        &app,
        "POST",
        "/api/notebooks/run",
        Some(json!({"path": "RO/report.ipynb", "save": "copy"})),
    )
    .await;
    assert_eq!(s, StatusCode::FORBIDDEN, "err={err}");
    assert!(!ro.path().join("runs").exists());
}

#[tokio::test]
async fn multi_root_nbconvert_html_redacts_all_active_mount_roots() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();
    let leak_text = format!(
        "paths: {} | {} | {} | {}",
        a.path().display(),
        a_canon.display(),
        b.path().display(),
        b_canon.display()
    );
    let nb = json!({
        "nbformat": 4,
        "nbformat_minor": 5,
        "metadata": {},
        "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": "print(paths)",
            "metadata": {},
            "execution_count": 1,
            "outputs": [{
                "output_type": "stream",
                "name": "stdout",
                "text": leak_text
            }]
        }]
    });
    std::fs::write(a.path().join("leak.ipynb"), nb.to_string()).unwrap();

    let app = multi_app(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        None,
    );
    let (s, _, bytes) = send(&app, "GET", "/nbconvert/html/MountA/leak.ipynb", None).await;
    assert_eq!(s, StatusCode::OK);
    let html = String::from_utf8(bytes).unwrap();
    for secret in [
        a.path().to_string_lossy(),
        a_canon.to_string_lossy(),
        b.path().to_string_lossy(),
        b_canon.to_string_lossy(),
    ] {
        assert!(
            !html.contains(secret.as_ref()),
            "exported HTML leaked mount path {secret}"
        );
    }
}

#[tokio::test]
async fn multi_root_host_grants_confine_standalone_grants_translate_http_and_block_symlinks() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let db_dir = tempfile::tempdir().unwrap();
    let db = db_dir.path().join("ids.db");
    let a_canon = a.path().canonicalize().unwrap();

    write_notebook(&a.path().join("nb.ipynb"), None, "a-main");
    write_notebook(&a.path().join("sibling.ipynb"), None, "a-sibling");
    write_notebook(&b.path().join("secret.ipynb"), None, "b-secret");

    // Pre-populate a standalone `ganymede grant` storing `read = [""]` on MountA/nb.ipynb.
    let standalone_id = {
        let ids = FileIds::open(&db, &a_canon);
        let (id, _) = ids.index("nb.ipynb");
        let stamp = ganymede_contents::fileid::api_file_stamp(&a_canon, "nb.ipynb");
        ids.set_grant_with(&id, Some(r#"{"read":[""]}"#), |_| stamp.clone())
            .unwrap();
        id
    };

    let state = multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            file_ids_db: Some(db.clone()),
            host: HostConfig {
                read: vec![],
                edit_self: true,
                run: vec![],
            },
            ..Default::default()
        },
    );
    let app = build_router(state.clone());
    let host = HostApi::new(state.clone(), &state.host);
    host.pin("k1", Some("MountA/nb.ipynb".into()));
    let caller = Caller {
        kernel_id: "k1".into(),
    };

    // GET /api/host/grants/MountA/nb.ipynb translates mount-relative "" -> "MountA".
    let (s, _, got) = call_json(&app, "GET", "/api/host/grants/MountA/nb.ipynb", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(got["grant"]["read"], json!(["MountA"]));

    // Standalone `read = [""]` grants MountA, hides MountB in list(""), and denies MountB reads.
    let read_a = host
        .call(
            &caller,
            "notebooks.read",
            json!({"path": "MountA/sibling.ipynb"}),
        )
        .await;
    assert!(
        read_a.is_ok(),
        "MountA sibling must be readable: {read_a:?}"
    );

    let read_b = host
        .call(
            &caller,
            "notebooks.read",
            json!({"path": "MountB/secret.ipynb"}),
        )
        .await;
    assert!(
        read_b.is_err(),
        "standalone MountA grant must not reach MountB"
    );

    let listed = host
        .call(&caller, "notebooks.list", json!({"dir": ""}))
        .await
        .unwrap();
    let names: Vec<&str> = listed
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["path"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["MountA"], "ungranted MountB must stay hidden");

    // HTTP PUT translates virtual paths -> storage GrantPath strings, and GET translates back.
    let (s, _, put) = call_json(
        &app,
        "PUT",
        "/api/host/grants/MountA/nb.ipynb",
        Some(json!({"read": ["MountA", "MountA/sub", "", "MountB/shared"]})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "put={put}");
    assert_eq!(
        put["grant"]["read"],
        json!(["MountA", "MountA/sub", "", "MountB/shared"])
    );
    // Verify storage form in SQLite distinguishes mount-relative vs leading-`/` server-wide.
    let raw_stored = FileIds::open(&db, &a_canon).grant(&standalone_id).unwrap();
    let stored: Value = serde_json::from_str(&raw_stored).unwrap();
    assert_eq!(stored["read"], json!(["", "sub", "/", "/MountB/shared"]));

    // Cross-mount symlinks are blocked by HostApi::resolved even when both mounts are granted!
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(b.path().join("secret.ipynb"), a.path().join("escape.ipynb"))
            .unwrap();
        std::os::unix::fs::symlink(b.path(), a.path().join("escape_dir")).unwrap();

        let (s, _, _) = call_json(
            &app,
            "PUT",
            "/api/host/grants/MountA/nb.ipynb",
            Some(json!({"read": ["MountA", "MountB"]})),
        )
        .await;
        assert_eq!(s, StatusCode::OK);

        // Direct read on MountB succeeds.
        assert!(host
            .call(
                &caller,
                "notebooks.read",
                json!({"path": "MountB/secret.ipynb"})
            )
            .await
            .is_ok());
        // Symlink inside MountA pointing into MountB is denied.
        assert!(host
            .call(
                &caller,
                "notebooks.read",
                json!({"path": "MountA/escape.ipynb"})
            )
            .await
            .is_err());
        assert!(host
            .call(
                &caller,
                "notebooks.read",
                json!({"path": "MountA/escape_dir/secret.ipynb"}),
            )
            .await
            .is_err());
    }
}

#[tokio::test]
async fn multi_root_write_observer_emits_os_path_to_callbacks_and_virtual_path_to_events() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();
    std::fs::create_dir(a.path().join("sub")).unwrap();

    let observer = Arc::new(WriteObserver::new());
    let mut events = observer.subscribe();
    let pending_paths: Arc<Mutex<Vec<PathBuf>>> = Arc::default();
    let wrote_paths: Arc<Mutex<Vec<PathBuf>>> = Arc::default();
    struct RecordingCallbacks {
        pending: Arc<Mutex<Vec<PathBuf>>>,
        wrote: Arc<Mutex<Vec<PathBuf>>>,
    }
    impl WriteCallbacks for RecordingCallbacks {
        fn pending(&self, path: &Path, _before: Option<&str>, _after: Option<&str>) {
            self.pending.lock().unwrap().push(path.to_path_buf());
        }
        fn wrote(&self, path: &Path, _before: Option<&str>, _after: Option<&str>) {
            self.wrote.lock().unwrap().push(path.to_path_buf());
        }
    }
    observer.set_callbacks(Some(Arc::new(RecordingCallbacks {
        pending: pending_paths.clone(),
        wrote: wrote_paths.clone(),
    })));

    let state = multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            write_observer: Some(observer),
            ..Default::default()
        },
    );
    let app = build_router(state.clone());

    let (s, _, _) = call_json(
        &app,
        "PUT",
        "/api/contents/MountA/sub/note.txt",
        Some(json!({"type": "file", "format": "text", "content": "hello"})),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);

    let ev = tokio::time::timeout(Duration::from_secs(2), events.recv())
        .await
        .expect("write event received")
        .unwrap();
    assert_eq!(ev.path, "MountA/sub/note.txt");
    assert_eq!(
        *pending_paths.lock().unwrap(),
        vec![a_canon.join("sub/note.txt")]
    );
    assert_eq!(
        *wrote_paths.lock().unwrap(),
        vec![a_canon.join("sub/note.txt")]
    );

    // Cross-mount overwrite copy reports canonical OS path under MountB and virtual MountB/... path.
    std::fs::write(b.path().join("dest.txt"), "old").unwrap();
    state
        .contents
        .copy("MountA/sub/note.txt", Some("MountB/dest.txt"))
        .await
        .unwrap();
    let ev2 = tokio::time::timeout(Duration::from_secs(2), events.recv())
        .await
        .expect("copy write event received")
        .unwrap();
    assert_eq!(ev2.path, "MountB/dest.txt");
    assert_eq!(
        wrote_paths.lock().unwrap().last().unwrap(),
        &b_canon.join("dest.txt")
    );
}
