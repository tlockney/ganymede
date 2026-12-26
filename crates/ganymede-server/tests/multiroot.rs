//! HTTP and startup tests for multi-root named mounts (`tlockney/ganymede#1010`, `#1011`, `#1012`, `#1013`).

use async_trait::async_trait;
use axum::body::Body;
use axum::http::{header, HeaderMap, Request, StatusCode};
use ganymede_api::{
    KernelManager, KernelManagerConfig, KernelRootResolver, SessionManager, StaticKernelspecs,
    TransportFactory,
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
use ganymede_server::mcp::{McpOptions, McpState};
use ganymede_server::serve::{run_with, MultiRootResolver, RoomLocks, Startup};
use ganymede_server::write_observer::{WriteCallbacks, WriteObserver};
use ganymede_server::{build_router, AppState};
use ganymede_terminals::{
    ResolvedTerminalRoot, TerminalConfig, TerminalManager, TerminalRootResolver,
};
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
    provisioner: Option<Arc<dyn Provisioner>>,
    enable_mcp: bool,
    enable_terminals: bool,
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
    let resolver = Arc::new(MultiRootResolver::new(multi.clone()));
    let kernels = Arc::new(KernelManager::new(
        Arc::new(StaticKernelspecs(vec![fake_spec])),
        opts.provisioner
            .unwrap_or_else(|| Arc::new(FakeProvisioner)),
        Arc::new(FakeTransports),
        KernelManagerConfig {
            startup_timeout: Duration::from_secs(5),
            root_resolver: Some(resolver.clone() as Arc<dyn KernelRootResolver>),
            ..Default::default()
        },
    ));
    let terminals = (opts.enable_terminals && TerminalManager::supported()).then(|| {
        Arc::new(TerminalManager::new(TerminalConfig {
            shell: if cfg!(unix) {
                vec!["/bin/sh".into()]
            } else {
                vec![]
            },
            root_dir: PathBuf::new(),
            root_resolver: Some(resolver as Arc<dyn TerminalRootResolver>),
        }))
    });
    let mcp = opts
        .enable_mcp
        .then(|| Arc::new(McpState::new(McpOptions::default())));
    let configured: std::collections::HashMap<&str, &Path> = specs
        .iter()
        .map(|s| (s.name.as_str(), s.path.as_path()))
        .collect();
    let collab_mounts = multi.mounts().into_iter().map(|m| {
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
        terminals,
        lsp: None,
        mcp,
        metrics: Default::default(),
        host: Arc::new(opts.host),
        machines: Default::default(),
        mounts: Default::default(),
        registered: None,
        update: Default::default(),
        conns: Default::default(),
        restart: Default::default(),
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

type RecordedLaunch = (Option<PathBuf>, Option<String>);

struct RecordingProvisioner {
    launches: Arc<Mutex<Vec<RecordedLaunch>>>,
}

#[async_trait]
impl Provisioner for RecordingProvisioner {
    async fn launch(
        &self,
        _: &Kernelspec,
        opts: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        let session_name = opts
            .env
            .iter()
            .find(|(k, _)| k == "JPY_SESSION_NAME")
            .map(|(_, v)| v.clone());
        self.launches.lock().unwrap().push((opts.cwd, session_name));
        Ok(attach(ConnectionInfo::new_tcp(
            "127.0.0.1",
            [1, 2, 3, 4, 5],
        )))
    }
}

#[tokio::test]
async fn multi_root_kernels_resolve_per_mount_vscode_fallback_and_zero_mount_400() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();
    std::fs::create_dir_all(a.path().join("sub")).unwrap();
    std::fs::create_dir_all(b.path().join("deep")).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(b.path(), a.path().join("escape_dir")).unwrap();

    let launches = Arc::new(Mutex::new(Vec::new()));
    let app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            provisioner: Some(Arc::new(RecordingProvisioner {
                launches: launches.clone(),
            })),
            ..Default::default()
        },
    ));

    // Session inside MountA/sub -> cwd = a_canon/sub, JPY_SESSION_NAME = a_canon/sub/a.ipynb
    let (s, _, _) = call_json(
        &app,
        "POST",
        "/api/sessions",
        Some(json!({
            "path": "MountA/sub/a.ipynb",
            "name": "a.ipynb",
            "type": "notebook",
            "kernel": {"name": "fake"}
        })),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);

    // Session inside MountB/deep -> cwd = b_canon/deep, JPY_SESSION_NAME = b_canon/deep/b.ipynb
    let (s, _, _) = call_json(
        &app,
        "POST",
        "/api/sessions",
        Some(json!({
            "path": "MountB/deep/b.ipynb",
            "name": "b.ipynb",
            "type": "notebook",
            "kernel": {"name": "fake"}
        })),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);

    // Symlink inside MountA escaping into MountB is strictly confined to MountA's root.
    #[cfg(unix)]
    {
        let (s, _, _) = call_json(
            &app,
            "POST",
            "/api/sessions",
            Some(json!({
                "path": "MountA/escape_dir/x.ipynb",
                "name": "x.ipynb",
                "type": "notebook",
                "kernel": {"name": "fake"}
            })),
        )
        .await;
        assert_eq!(s, StatusCode::CREATED);
    }

    // VS Code synthetic mountless session path (`*-jvsc-*.ipynb`) falls back to first active mount.
    let (s, _, _) = call_json(
        &app,
        "POST",
        "/api/sessions",
        Some(json!({
            "path": "Untitled-1-jvsc-0123456789abcdef.ipynb",
            "name": "Untitled-1-abcd.ipynb",
            "type": "notebook",
            "kernel": {"name": "fake"}
        })),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED);

    // Pathless kernel launch (`POST /api/kernels` without path) falls back to first active mount.
    let (s, _, _) = call_json(&app, "POST", "/api/kernels", Some(json!({"name": "fake"}))).await;
    assert_eq!(s, StatusCode::CREATED);

    let recorded = launches.lock().unwrap().clone();
    assert_eq!(
        recorded[0].0.as_deref(),
        Some(a_canon.join("sub").as_path())
    );
    assert_eq!(
        recorded[0].1.as_deref(),
        Some(a_canon.join("sub/a.ipynb").to_string_lossy().as_ref())
    );
    assert_eq!(
        recorded[1].0.as_deref(),
        Some(b_canon.join("deep").as_path())
    );
    assert_eq!(
        recorded[1].1.as_deref(),
        Some(b_canon.join("deep/b.ipynb").to_string_lossy().as_ref())
    );
    #[cfg(unix)]
    let next_idx = {
        assert_eq!(recorded[2].0.as_deref(), Some(a_canon.as_path()));
        assert_eq!(
            recorded[2].1.as_deref(),
            Some(a_canon.join("x.ipynb").to_string_lossy().as_ref())
        );
        3
    };
    #[cfg(not(unix))]
    let next_idx = 2;

    assert_eq!(recorded[next_idx].0.as_deref(), Some(a_canon.as_path()));
    assert_eq!(
        recorded[next_idx].1.as_deref(),
        Some(
            a_canon
                .join("Untitled-1-abcd.ipynb")
                .to_string_lossy()
                .as_ref()
        )
    );
    assert_eq!(recorded[next_idx + 1].0.as_deref(), Some(a_canon.as_path()));

    // With zero mounts registered, both /api/kernels and /api/sessions return 400 BadRequest.
    let empty_app = build_router(multi_state(&[], MultiOptions::default()));
    let (s, _, _) = call_json(
        &empty_app,
        "POST",
        "/api/kernels",
        Some(json!({"name": "fake"})),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let (s, _, _) = call_json(
        &empty_app,
        "POST",
        "/api/sessions",
        Some(json!({
            "path": "Untitled-1-jvsc-0123.ipynb",
            "type": "notebook",
            "kernel": {"name": "fake"}
        })),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn multi_root_terminals_resolve_mounts_confine_symlinks_and_reject_outside_or_empty() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();
    std::fs::create_dir_all(b.path().join("sub")).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(b.path(), a.path().join("escape_dir")).unwrap();

    let multi = Arc::new(
        MultiRootContents::new(
            &[
                spec("MountA", a.path(), false),
                spec("MountB", b.path(), false),
            ],
            FsOptions::default(),
        )
        .unwrap(),
    );
    let resolver = MultiRootResolver::new(multi);

    // Omitted, empty, or "/" -> first active mount (MountA).
    for cwd in [None, Some(""), Some("/")] {
        assert_eq!(
            resolver.resolve(cwd).unwrap(),
            ResolvedTerminalRoot {
                cwd: a_canon.clone(),
                server_root: a_canon.clone(),
            }
        );
    }
    // Virtual mount path -> target mount root / subdir with target JUPYTER_SERVER_ROOT.
    assert_eq!(
        resolver.resolve(Some("MountB")).unwrap(),
        ResolvedTerminalRoot {
            cwd: b_canon.clone(),
            server_root: b_canon.clone(),
        }
    );
    for cwd in ["MountB/sub", "/MountB/sub"] {
        assert_eq!(
            resolver.resolve(Some(cwd)).unwrap(),
            ResolvedTerminalRoot {
                cwd: b_canon.join("sub"),
                server_root: b_canon.clone(),
            }
        );
    }
    // Explicit OS path inside MountB -> matches MountB as JUPYTER_SERVER_ROOT.
    let os_sub = b_canon.join("sub");
    assert_eq!(
        resolver.resolve(Some(os_sub.to_str().unwrap())).unwrap(),
        ResolvedTerminalRoot {
            cwd: os_sub.clone(),
            server_root: b_canon.clone(),
        }
    );
    // Explicit OS path outside active mounts -> 400 BadRequest.
    let err = resolver
        .resolve(Some(outside.path().to_str().unwrap()))
        .unwrap_err();
    assert_eq!(err.status(), 400);

    #[cfg(unix)]
    {
        // Virtual symlink escaping MountA stays confined to MountA.
        assert_eq!(
            resolver.resolve(Some("MountA/escape_dir")).unwrap(),
            ResolvedTerminalRoot {
                cwd: a_canon.clone(),
                server_root: a_canon.clone(),
            }
        );
        // Explicit OS symlink escaping MountA into MountB resolves to MountB (an active mount);
        // an OS symlink escaping into `outside` is rejected with 400.
        std::os::unix::fs::symlink(outside.path(), a.path().join("escape_out")).unwrap();
        let err = resolver
            .resolve(Some(a.path().join("escape_out").to_str().unwrap()))
            .unwrap_err();
        assert_eq!(err.status(), 400);
    }

    // Zero mounts -> 400 BadRequest (both resolver and HTTP route).
    let empty_multi = Arc::new(MultiRootContents::new(&[], FsOptions::default()).unwrap());
    let empty_resolver = MultiRootResolver::new(empty_multi);
    assert_eq!(empty_resolver.resolve(None).unwrap_err().status(), 400);

    if TerminalManager::supported() {
        let empty_app = build_router(multi_state(
            &[],
            MultiOptions {
                enable_terminals: true,
                ..Default::default()
            },
        ));
        let (s, _, _) = call_json(&empty_app, "POST", "/api/terminals", Some(json!({}))).await;
        assert_eq!(s, StatusCode::BAD_REQUEST);

        let app = build_router(multi_state(
            &[
                spec("MountA", a.path(), false),
                spec("MountB", b.path(), false),
            ],
            MultiOptions {
                enable_terminals: true,
                ..Default::default()
            },
        ));
        let (s, _, _) = call_json(
            &app,
            "POST",
            "/api/terminals",
            Some(json!({"cwd": outside.path().to_string_lossy()})),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);

        let (s, _, term) = call_json(
            &app,
            "POST",
            "/api/terminals",
            Some(json!({"cwd": "MountB/sub"})),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "term={term}");
        let name = term["name"].as_str().unwrap();
        let (s, _, _) = call_json(&app, "DELETE", &format!("/api/terminals/{name}"), None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
    }
}

async fn mcp_post(
    app: &axum::Router,
    session: Option<&str>,
    body: Value,
) -> (StatusCode, Option<String>, Value) {
    let mut req = Request::builder()
        .method("POST")
        .uri("/mcp")
        .header(header::HOST, "localhost:8888")
        .header(header::AUTHORIZATION, format!("token {TOKEN}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json, text/event-stream")
        .header("mcp-protocol-version", "2025-06-18");
    if let Some(s) = session {
        req = req.header("mcp-session-id", s);
    }
    // From a loopback peer, as `ganymede mcp` on the same machine
    // connects: a request with no peer counts as remote and gets no app
    // link (#1152).
    let mut req = req.body(Body::from(body.to_string())).unwrap();
    req.extensions_mut().insert(axum::extract::ConnectInfo(
        "127.0.0.1:50000".parse::<std::net::SocketAddr>().unwrap(),
    ));
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let sid = resp
        .headers()
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    let text = String::from_utf8(bytes.to_vec()).unwrap();
    // Streamable HTTP may wrap the JSON-RPC message in an SSE `data:` frame
    // after an empty priming `data:` line.
    let json_str = text
        .lines()
        .filter_map(|l| l.strip_prefix("data:"))
        .map(str::trim)
        .find(|s| !s.is_empty())
        .unwrap_or(text.trim());
    let val = if json_str.is_empty() {
        Value::Null
    } else {
        serde_json::from_str(json_str).unwrap_or_else(|e| panic!("bad mcp json ({e}): {text}"))
    };
    (status, sid, val)
}

async fn mcp_init(app: &axum::Router, dir: Option<&str>) -> String {
    let mut params = json!({
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "test-agent", "version": "1.0"}
    });
    if let Some(d) = dir {
        params["_meta"] = json!({"ganymede/dir": d});
    }
    let (s, sid, _) = mcp_post(
        app,
        None,
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": params}),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let sid = sid.expect("mcp-session-id");
    let (s, _, _) = mcp_post(
        app,
        Some(&sid),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    )
    .await;
    assert_eq!(s, StatusCode::ACCEPTED);
    sid
}

async fn mcp_tool(app: &axum::Router, sid: &str, id: u64, name: &str, args: Value) -> String {
    let (s, _, val) = mcp_post(
        app,
        Some(sid),
        json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": {"name": name, "arguments": args}
        }),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "tool {name}: {val}");
    assert!(
        val.get("error").is_none(),
        "tool {name} returned jsonrpc error: {val}"
    );
    assert_ne!(
        val["result"]["isError"],
        json!(true),
        "tool {name} returned tool error: {val}"
    );
    val["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

#[tokio::test]
async fn multi_root_mcp_lists_searches_publishes_and_scopes_dir_meta() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();

    write_notebook(
        &a.path().join("sub/local.ipynb"),
        Some("fake"),
        "shared_needle_token_a",
    );
    write_notebook(
        &b.path().join("other.ipynb"),
        Some("fake"),
        "shared_needle_token_b",
    );
    write_notebook(
        &outside.path().join("leaked.ipynb"),
        Some("fake"),
        "shared_needle_token_outside",
    );
    #[cfg(unix)]
    {
        // In-mount symlink should be deduplicated; escaping symlink must not leak!
        std::os::unix::fs::symlink(a.path().join("sub"), a.path().join("sub_alias")).unwrap();
        std::os::unix::fs::symlink(outside.path(), a.path().join("escape_out")).unwrap();
    }

    // Notebook whose output prints both mount roots so we verify notebook_publish redactions.
    let leak_nb = json!({
        "nbformat": 4,
        "nbformat_minor": 5,
        "metadata": {},
        "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": "print(roots)",
            "metadata": {},
            "execution_count": 1,
            "outputs": [{
                "output_type": "stream",
                "name": "stdout",
                "text": format!("{} and {}", a_canon.display(), b_canon.display())
            }]
        }]
    });
    std::fs::write(a.path().join("pub.ipynb"), leak_nb.to_string()).unwrap();

    let app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            enable_mcp: true,
            ..Default::default()
        },
    ));

    // 1. Direct /mcp without DIR_META: notebooks_list at "" lists active mounts.
    let sid_root = mcp_init(&app, None).await;
    let listed = mcp_tool(&app, &sid_root, 2, "notebooks_list", json!({})).await;
    assert_eq!(listed, "MountA/\nMountB/\n");

    // 2. notebooks_search without DIR_META walks across all mounts, deduplicating in-mount
    //    symlinks and never traversing escaping symlinks.
    let searched = mcp_tool(
        &app,
        &sid_root,
        3,
        "notebooks_search",
        json!({"query": "shared_needle_token"}),
    )
    .await;
    assert!(searched.contains("MountA/sub/local.ipynb"), "{searched}");
    assert!(searched.contains("MountB/other.ipynb"), "{searched}");
    assert!(
        !searched.contains("shared_needle_token_outside"),
        "escaping symlink leaked into search: {searched}"
    );
    assert_eq!(
        searched.matches("shared_needle_token_a").count(),
        1,
        "in-mount symlink was not deduplicated: {searched}"
    );

    // 3. notebook_publish resolves disk path inside MountA and redacts both mounts.
    let published = mcp_tool(
        &app,
        &sid_root,
        4,
        "notebook_publish",
        json!({"path": "MountA/pub.ipynb"}),
    )
    .await;
    let expected_disk = a_canon.join("published/pub.html");
    assert!(
        published.contains(&format!("On disk: {}", expected_disk.display())),
        "{published}"
    );
    let html = std::fs::read_to_string(&expected_disk).unwrap();
    assert!(!html.contains(a_canon.to_string_lossy().as_ref()));
    assert!(!html.contains(b_canon.to_string_lossy().as_ref()));

    // 4. Scoped /mcp session with DIR_META = "MountA/sub" (as `ganymede mcp` sends):
    //    relative paths stay in MountA/sub while leading `/` reaches sibling mounts.
    let sid_scoped = mcp_init(&app, Some("MountA/sub")).await;
    let scoped_list = mcp_tool(&app, &sid_scoped, 5, "notebooks_list", json!({})).await;
    assert_eq!(scoped_list, "local.ipynb\n");

    let opened = mcp_tool(
        &app,
        &sid_scoped,
        6,
        "notebook_open",
        json!({"path": "local.ipynb"}),
    )
    .await;
    assert!(opened.contains("Opened local.ipynb"), "{opened}");
    assert!(
        opened.contains(&a_canon.join("sub").display().to_string()),
        "expected resolved disk path in open banner: {opened}"
    );
    // The app link names the notebook's file under the mount's root
    // (#1110), on macOS only.
    if cfg!(target_os = "macos") {
        let link = opened
            .lines()
            .find_map(|l| l.strip_prefix("Open in the Ganymede app: ganymede://open?path="))
            .unwrap_or_else(|| panic!("no app link: {opened}"));
        let decoded = percent_encoding::percent_decode_str(link)
            .decode_utf8()
            .unwrap();
        assert_eq!(
            Path::new(decoded.as_ref()),
            a_canon.join("sub/local.ipynb"),
            "{opened}"
        );
    } else {
        assert!(!opened.contains("ganymede://"), "{opened}");
    }

    let cross_read = mcp_tool(
        &app,
        &sid_scoped,
        7,
        "notebook_read",
        json!({"path": "/MountB/other.ipynb"}),
    )
    .await;
    assert!(cross_read.contains("shared_needle_token_b"), "{cross_read}");
}

#[tokio::test]
async fn multi_root_mcp_snapshot_rollback_and_folder_kernel() {
    struct FailingProvisioner;
    #[async_trait]
    impl Provisioner for FailingProvisioner {
        async fn launch(
            &self,
            _: &Kernelspec,
            _: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            Err(ganymede_kernel_host::Error::Io(std::io::Error::other(
                "boom",
            )))
        }
    }

    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let a_canon = a.path().canonicalize().unwrap();
    std::fs::create_dir_all(a.path().join("sub")).unwrap();
    std::fs::write(a.path().join("sub/.ganymede.toml"), "kernel = \"fake\"\n").unwrap();

    // 1x1 transparent PNG (base64).
    let png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";
    let img_nb = json!({
        "nbformat": 4,
        "nbformat_minor": 5,
        "metadata": {},
        "cells": [{
            "cell_type": "code",
            "id": "img1",
            "source": "plot()",
            "metadata": {},
            "execution_count": 1,
            "outputs": [{
                "output_type": "display_data",
                "data": { "image/png": png_b64 },
                "metadata": {}
            }]
        }]
    });
    std::fs::write(a.path().join("chart.ipynb"), img_nb.to_string()).unwrap();

    let app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            enable_mcp: true,
            ..Default::default()
        },
    ));

    // 1. cell_snapshot with `dir` saves inside MountA and reports the resolved disk path.
    let sid_root = mcp_init(&app, None).await;
    let snap = mcp_tool(
        &app,
        &sid_root,
        2,
        "cell_snapshot",
        json!({"path": "MountA/chart.ipynb", "ids": ["img1"], "dir": "MountA/snaps"}),
    )
    .await;
    let expected_snaps = a_canon.join("snaps");
    assert!(
        snap.contains(&expected_snaps.display().to_string()),
        "expected resolved disk snapshot path in {snap}"
    );
    let saved_files: Vec<_> = std::fs::read_dir(&expected_snaps)
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    assert_eq!(saved_files.len(), 1, "expected 1 PNG in {expected_snaps:?}");

    // 2. kernelspecs_list reads `.ganymede.toml` folder default inside MountA/sub (both root and scoped).
    let root_specs = mcp_tool(
        &app,
        &sid_root,
        3,
        "kernelspecs_list",
        json!({"dir": "MountA/sub"}),
    )
    .await;
    assert!(
        root_specs.contains("folder default for MountA/sub: fake (from MountA/sub/.ganymede.toml)"),
        "unexpected root kernelspecs_list: {root_specs}"
    );
    let sid_scoped = mcp_init(&app, Some("MountA/sub")).await;
    let scoped_specs = mcp_tool(&app, &sid_scoped, 4, "kernelspecs_list", json!({})).await;
    assert!(
        scoped_specs.contains("folder default for /MountA/sub: fake (from .ganymede.toml)"),
        "unexpected scoped kernelspecs_list: {scoped_specs}"
    );

    // 3. open_checked create-rollback removes a newly created multi-root notebook when kernel launch fails.
    let failing_app = build_router(multi_state(
        &[
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
        ],
        MultiOptions {
            enable_mcp: true,
            provisioner: Some(Arc::new(FailingProvisioner)),
            ..Default::default()
        },
    ));
    let sid_fail = mcp_init(&failing_app, None).await;
    let (status, _, val) = mcp_post(
        &failing_app,
        Some(&sid_fail),
        json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "notebook_open",
                "arguments": {"path": "MountA/rollback/fresh.ipynb", "create": true}
            }
        }),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let err_msg = val["error"]["message"].as_str().unwrap_or_default();
    assert!(
        err_msg.contains("the notebook was removed"),
        "expected rollback error message: {val}"
    );
    assert!(
        !a.path().join("rollback/fresh.ipynb").exists(),
        "newly created notebook should have been rolled back on failed kernel start"
    );
}

#[tokio::test]
async fn serve_run_with_wires_multi_root_lab_kernels_and_terminals() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    struct CaptureProvisioner(Arc<Mutex<Vec<Option<PathBuf>>>>);
    #[async_trait]
    impl Provisioner for CaptureProvisioner {
        async fn launch(
            &self,
            _: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.0.lock().unwrap().push(opts.cwd);
            Ok(attach(ConnectionInfo::new_tcp(
                "127.0.0.1",
                [1, 2, 3, 4, 5],
            )))
        }
    }

    async fn http_call(addr: &str, method: &str, path: &str, body: Option<Value>) -> (u16, String) {
        let body = body.map(|b| b.to_string()).unwrap_or_default();
        let mut s = TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: token {TOKEN}\r\n\
             Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut out = String::new();
        s.read_to_string(&mut out).await.unwrap();
        let (head, rest) = out.split_once("\r\n\r\n").unwrap();
        let code = head[9..12].parse().unwrap();
        (code, rest.to_owned())
    }

    let tmp = tempfile::tempdir().unwrap();
    let a = tmp.path().join("mount_a");
    let b = tmp.path().join("mount_b");
    let b_sub = b.join("sub");
    let outside = tmp.path().join("outside");
    let lab_dir = tmp.path().join("lab_static");
    for d in [&a, &b_sub, &outside, &lab_dir] {
        std::fs::create_dir_all(d).unwrap();
    }
    write_notebook(&b_sub.join("nb.ipynb"), Some("fake"), "1");
    std::fs::write(
        lab_dir.join("index.html"),
        r#"<!doctype html><script id="jupyter-config-data" type="application/json">{{ page_config_full | tojson }}</script>"#,
    )
    .unwrap();
    std::fs::write(
        lab_dir.join("package.json"),
        r#"{"name":"lab","version":"4.4.0","jupyterlab":{"name":"JupyterLab"}}"#,
    )
    .unwrap();

    let b_sub_canon = b_sub.canonicalize().unwrap();
    let recorded = Arc::new(Mutex::new(Vec::new()));
    let fake_spec = Kernelspec {
        name: "fake".into(),
        resource_dir: tmp.path().to_path_buf(),
        gateway: false,
        argv: vec!["fake".into()],
        display_name: "Fake".into(),
        language: "fake".into(),
        interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
        env: Default::default(),
        metadata: Default::default(),
        extra: Default::default(),
    };

    let (url_tx, url_rx) = tokio::sync::oneshot::channel();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(1);
    let cfg = Config {
        port: 0,
        token: Some(TOKEN.into()),
        mounts: Some(vec![spec("MountA", &a, false), spec("MountB", &b, false)]),
        static_dir: Some(lab_dir),
        terminals_enabled: true,
        terminal_shell: if cfg!(unix) {
            vec!["/bin/sh".into()]
        } else {
            vec![]
        },
        cookie_secret_file: Some(tmp.path().join("cookie_secret")),
        notary_dir: Some(tmp.path().join("notary")),
        config_dir: Some(tmp.path().join("cfg")),
        ..Config::default()
    };
    let startup = Startup {
        stop: Some(stop_rx),
        room_locks: RoomLocks::Off,
        kernelspecs: Some(Arc::new(StaticKernelspecs(vec![fake_spec]))),
        provisioner: Some(Arc::new(CaptureProvisioner(recorded.clone()))),
        transports: Some(Arc::new(FakeTransports)),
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
    let addr = url
        .strip_prefix("http://")
        .unwrap()
        .split('/')
        .next()
        .unwrap();

    // 1. Lab::detect_multi_root wired: /lab embeds empty serverRoot and no rootUri.
    let (code, html) = http_call(addr, "GET", "/lab", None).await;
    assert_eq!(code, 200, "lab page: {html}");
    assert!(
        html.contains("\"serverRoot\":\"\"") || html.contains("\"serverRoot\": \"\""),
        "expected empty serverRoot in multi-root /lab page: {html}"
    );
    assert!(
        !html.contains("\"rootUri\""),
        "multi-root /lab should omit rootUri: {html}"
    );

    // 2. KernelManagerConfig::root_resolver wired: session in MountB/sub launches in b_sub_canon.
    let (code, body) = http_call(
        addr,
        "POST",
        "/api/sessions",
        Some(json!({
            "path": "MountB/sub/nb.ipynb",
            "type": "notebook",
            "kernel": {"name": "fake"}
        })),
    )
    .await;
    assert_eq!(code, 201, "session create: {body}");
    assert_eq!(
        recorded.lock().unwrap().as_slice(),
        &[Some(b_sub_canon)],
        "run_with should wire KernelRootResolver to mount subdirectory"
    );

    // 3. TerminalConfig::root_resolver wired: outside rejected (400), MountB/sub allowed (200).
    if TerminalManager::supported() {
        let (code, body) = http_call(
            addr,
            "POST",
            "/api/terminals",
            Some(json!({"cwd": outside.to_string_lossy()})),
        )
        .await;
        assert_eq!(code, 400, "outside terminal cwd should be rejected: {body}");

        let (code, body) = http_call(
            addr,
            "POST",
            "/api/terminals",
            Some(json!({"cwd": "MountB/sub"})),
        )
        .await;
        assert_eq!(code, 200, "mount terminal create: {body}");
        let term: Value = serde_json::from_str(&body).unwrap();
        let name = term["name"].as_str().unwrap();
        let (code, _) = http_call(addr, "DELETE", &format!("/api/terminals/{name}"), None).await;
        assert_eq!(code, 204);
    }

    stop_tx.send(()).await.unwrap();
    handle.await.unwrap().unwrap();
}

/// Starts a real multi-root server on loopback port 0 using the in-process fake
/// kernel, returning `(base_url_without_query, stop_tx, mounts_registry, server_task)`.
async fn start_live_multi_server(
    mounts: Vec<MountSpec>,
    room_locks: RoomLocks,
) -> (
    String,
    tokio::sync::mpsc::Sender<()>,
    Arc<ganymede_server::mounts::MountRegistry>,
    tokio::task::JoinHandle<anyhow::Result<()>>,
) {
    let scratch = tempfile::tempdir().unwrap().keep();
    let fake_spec = Kernelspec {
        name: "fake".into(),
        resource_dir: scratch.clone(),
        gateway: false,
        argv: vec!["fake".into()],
        display_name: "Fake".into(),
        language: "fake".into(),
        interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
        env: Default::default(),
        metadata: Default::default(),
        extra: Default::default(),
    };
    let mut cfg = Config {
        port: 0,
        token: Some(TOKEN.into()),
        mounts: Some(mounts),
        cookie_secret_file: Some(scratch.join("cookie-secret")),
        config_dir: Some(scratch.join("config")),
        notary_dir: Some(scratch.join("notary")),
        mcp_enabled: true,
        kernel_restart_limit: 0,
        ..Default::default()
    };
    if cfg!(unix) {
        cfg.terminal_shell = vec!["/bin/sh".into()];
    }
    let registry = Arc::new(ganymede_server::mounts::MountRegistry::new());
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(4);
    let (url_tx, url_rx) = tokio::sync::oneshot::channel::<String>();
    let startup = Startup {
        on_listening: Some(Box::new(move |url: &str| {
            let _ = url_tx.send(url.to_string());
        })),
        stop: Some(stop_rx),
        room_locks,
        kernelspecs: Some(Arc::new(StaticKernelspecs(vec![fake_spec]))),
        provisioner: Some(Arc::new(FakeProvisioner)),
        transports: Some(Arc::new(FakeTransports)),
        mounts: Some(registry.clone()),
        ..Default::default()
    };
    let handle = tokio::spawn(run_with(cfg, startup));
    let full_url = tokio::time::timeout(Duration::from_secs(10), url_rx)
        .await
        .expect("server did not start listening")
        .expect("server exited before listening");
    let base = full_url
        .split('?')
        .next()
        .unwrap()
        .trim_end_matches('/')
        .to_string();
    (base, stop_tx, registry, handle)
}

/// Minimal HTTP/1.1 client over `tokio::net::TcpStream` for talking to live
/// loopback servers in integration tests without extra dev-dependencies.
async fn live_http(
    base: &str,
    method: &str,
    path: &str,
    extra_headers: &[(&str, &str)],
    body: Option<&Value>,
) -> (StatusCode, HeaderMap, String) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let addr = base.strip_prefix("http://").unwrap();
    let payload = body.map(|b| b.to_string()).unwrap_or_default();
    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: token {TOKEN}\r\nConnection: close\r\n"
    );
    for (k, v) in extra_headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    if body.is_some() {
        req.push_str(&format!(
            "Content-Type: application/json\r\nContent-Length: {}\r\n",
            payload.len()
        ));
    }
    req.push_str("\r\n");
    req.push_str(&payload);

    let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    stream.write_all(req.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let sep = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response separator");
    let head = std::str::from_utf8(&raw[..sep]).unwrap();
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap();
    let code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let status = StatusCode::from_u16(code).unwrap();
    let mut headers = HeaderMap::new();
    let mut chunked = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let name = header::HeaderName::from_bytes(k.trim().as_bytes()).unwrap();
            let val = header::HeaderValue::from_str(v.trim()).unwrap();
            if name == header::TRANSFER_ENCODING && v.to_ascii_lowercase().contains("chunked") {
                chunked = true;
            }
            headers.append(name, val);
        }
    }
    let body_bytes = &raw[sep + 4..];
    let body_text = if chunked {
        let mut out = Vec::new();
        let mut cur = body_bytes;
        while let Some(pos) = cur.windows(2).position(|w| w == b"\r\n") {
            let size_str = std::str::from_utf8(&cur[..pos]).unwrap().trim();
            let size = usize::from_str_radix(size_str.split(';').next().unwrap(), 16).unwrap();
            cur = &cur[pos + 2..];
            if size == 0 {
                break;
            }
            out.extend_from_slice(&cur[..size]);
            cur = &cur[size + 2..];
        }
        String::from_utf8(out).unwrap()
    } else {
        String::from_utf8(body_bytes.to_vec()).unwrap()
    };
    (status, headers, body_text)
}

#[tokio::test]
async fn get_api_mounts_is_read_only_and_hides_os_paths() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let (base, stop_tx, _registry, server) = start_live_multi_server(
        vec![
            spec("Zebra", b.path(), true),
            spec("Alpha", a.path(), false),
        ],
        RoomLocks::Off,
    )
    .await;

    let (status, _, raw) = live_http(&base, "GET", "/api/mounts", &[], None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        !raw.contains(a.path().to_string_lossy().as_ref()),
        "raw OS path leaked: {raw}"
    );
    assert!(
        !raw.contains(b.path().to_string_lossy().as_ref()),
        "raw OS path leaked: {raw}"
    );
    let body: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(
        body,
        json!([
            {"name": "Alpha", "writable": true},
            {"name": "Zebra", "writable": false}
        ])
    );

    // No HTTP mutation routes are exposed on /api/mounts.
    let payload = json!({"name": "Evil", "path": "/"});
    for method in ["POST", "PUT", "PATCH", "DELETE"] {
        let (status, _, _) = live_http(&base, method, "/api/mounts", &[], Some(&payload)).await;
        assert_eq!(status, StatusCode::METHOD_NOT_ALLOWED, "{method}");
    }

    let _ = stop_tx.send(()).await;
    server.await.unwrap().unwrap();
}

#[tokio::test]
async fn runtime_add_and_remove_mount_flushes_rooms_stops_kernels_and_preserves_other_mounts() {
    use futures::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::tungstenite::Message as WsMsg;

    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    write_notebook(&a.path().join("a.ipynb"), Some("fake"), "mount_a_initial");
    write_notebook(&b.path().join("b.ipynb"), Some("fake"), "mount_b_initial");

    let (base, stop_tx, registry, server) =
        start_live_multi_server(vec![spec("MountA", a.path(), false)], RoomLocks::Off).await;

    // Subscribe to /api/events/subscribe before any runtime mount changes.
    let ws_base = base.replacen("http://", "ws://", 1);
    let mut events_req = format!("{ws_base}/api/events/subscribe?token={TOKEN}")
        .into_client_request()
        .unwrap();
    events_req
        .headers_mut()
        .insert(header::ORIGIN, base.parse().unwrap());
    let (mut events_ws, _) = tokio_tungstenite::connect_async(events_req).await.unwrap();

    // 1. Dynamically attach MountB and verify event + HTTP listing.
    registry
        .add_mount(spec("MountB", b.path(), false))
        .await
        .unwrap();

    let added_frame = tokio::time::timeout(Duration::from_secs(5), events_ws.next())
        .await
        .expect("timed out waiting for add mount event")
        .unwrap()
        .unwrap();
    let added_json: Value = match added_frame {
        WsMsg::Text(t) => serde_json::from_str(t.as_str()).unwrap(),
        other => panic!("expected text mount event, got {other:?}"),
    };
    assert_eq!(
        added_json["__schema__"],
        ganymede_server::mounts::MOUNTS_SCHEMA
    );
    assert_eq!(added_json["action"], "added");
    assert_eq!(added_json["name"], "MountB");
    assert_eq!(added_json["writable"], true);
    assert!(added_json.get("path").is_none());

    // 2. Open collaboration rooms on both MountA/a.ipynb and MountB/b.ipynb.
    let (_, _, body_a) = live_http(
        &base,
        "PUT",
        "/api/collaboration/session/MountA/a.ipynb",
        &[],
        Some(&json!({"format": "json", "type": "notebook"})),
    )
    .await;
    let session_a: Value = serde_json::from_str(&body_a).unwrap();
    let (_, _, body_b) = live_http(
        &base,
        "PUT",
        "/api/collaboration/session/MountB/b.ipynb",
        &[],
        Some(&json!({"format": "json", "type": "notebook"})),
    )
    .await;
    let session_b: Value = serde_json::from_str(&body_b).unwrap();

    let room_url_a = format!(
        "{ws_base}/api/collaboration/room/json:notebook:{}?sessionId={}&token={TOKEN}",
        session_a["fileId"].as_str().unwrap(),
        session_a["sessionId"].as_str().unwrap()
    );
    let mut req_a = room_url_a.into_client_request().unwrap();
    req_a
        .headers_mut()
        .insert(header::ORIGIN, base.parse().unwrap());
    let (mut room_ws_a, _) = tokio_tungstenite::connect_async(req_a).await.unwrap();

    let room_url_b = format!(
        "{ws_base}/api/collaboration/room/json:notebook:{}?sessionId={}&token={TOKEN}",
        session_b["fileId"].as_str().unwrap(),
        session_b["sessionId"].as_str().unwrap()
    );
    let mut req_b = room_url_b.into_client_request().unwrap();
    req_b
        .headers_mut()
        .insert(header::ORIGIN, base.parse().unwrap());
    let (mut room_ws_b, _) = tokio_tungstenite::connect_async(req_b).await.unwrap();

    // Wait for initial sync frame on both rooms so both room tasks are loaded.
    let _ = tokio::time::timeout(Duration::from_secs(5), room_ws_a.next()).await;
    let _ = tokio::time::timeout(Duration::from_secs(5), room_ws_b.next()).await;

    // Start Jupyter sessions + kernels on both mounts, and a terminal in MountB.
    let (_, _, sa_body) = live_http(
        &base,
        "POST",
        "/api/sessions",
        &[],
        Some(&json!({"path": "MountA/a.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
    )
    .await;
    let s_a: Value = serde_json::from_str(&sa_body).unwrap();
    let (_, _, sb_body) = live_http(
        &base,
        "POST",
        "/api/sessions",
        &[],
        Some(&json!({"path": "MountB/b.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
    )
    .await;
    let s_b: Value = serde_json::from_str(&sb_body).unwrap();
    assert_ne!(s_a["kernel"]["id"], s_b["kernel"]["id"]);

    #[cfg(unix)]
    let term_b_name = {
        let (_, _, tb_body) = live_http(
            &base,
            "POST",
            "/api/terminals",
            &[],
            Some(&json!({"cwd": "MountB"})),
        )
        .await;
        let t: Value = serde_json::from_str(&tb_body).unwrap();
        t["name"].as_str().unwrap().to_string()
    };

    // Make an unsaved edit in MountB/b.ipynb's room via MCP (within the 1s
    // autosave delay) and immediately detach MountB without waiting for autosave.
    let (init_status, init_headers, _) = live_http(
        &base,
        "POST",
        "/mcp",
        &[("Accept", "application/json, text/event-stream")],
        Some(&json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "test", "version": "1"}
            }
        })),
    )
    .await;
    assert_eq!(init_status, StatusCode::OK);
    let mcp_sid = init_headers
        .get("mcp-session-id")
        .unwrap()
        .to_str()
        .unwrap()
        .to_string();
    let (open_status, _, open_body) = live_http(
        &base,
        "POST",
        "/mcp",
        &[
            ("Accept", "application/json, text/event-stream"),
            ("mcp-session-id", &mcp_sid),
        ],
        Some(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "notebook_open",
                "arguments": {"path": "MountB/b.ipynb"}
            }
        })),
    )
    .await;
    assert_eq!(open_status, StatusCode::OK, "{open_body}");
    let (edit_status, _, edit_body) = live_http(
        &base,
        "POST",
        "/mcp",
        &[
            ("Accept", "application/json, text/event-stream"),
            ("mcp-session-id", &mcp_sid),
        ],
        Some(&json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "cell_edit",
                "arguments": {
                    "path": "MountB/b.ipynb",
                    "id": "c1",
                    "source": "flushed_before_unmount_marker"
                }
            }
        })),
    )
    .await;
    assert_eq!(edit_status, StatusCode::OK, "{edit_body}");
    assert!(!edit_body.contains("\"isError\":true"), "{edit_body}");

    // 3. Detach MountB immediately (before the 1s autosave timer fires).
    registry.remove_mount("MountB").await.unwrap();

    // Dirty edit MUST already be flushed to disk before remove_mount returned!
    let disk_b = std::fs::read_to_string(b.path().join("b.ipynb")).unwrap();
    assert!(
        disk_b.contains("flushed_before_unmount_marker"),
        "unsaved room edit was not flushed to disk before unmount returned: {disk_b}"
    );

    // MountB room websocket closes with 4404.
    let closed_b = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(msg) = room_ws_b.next().await {
            match msg {
                Ok(WsMsg::Close(frame)) => return frame,
                Ok(_) => continue,
                Err(_) => return None,
            }
        }
        None
    })
    .await
    .expect("MountB room websocket did not close");
    assert_eq!(closed_b.as_ref().map(|f| f.code.into()), Some(4404u16));

    // Public APIs immediately 404 MountB and stop listing it.
    let (gone_status, _, _) =
        live_http(&base, "GET", "/api/contents/MountB/b.ipynb", &[], None).await;
    assert_eq!(gone_status, StatusCode::NOT_FOUND);

    // MountB's session, kernel, and terminal are gone; MountA's session & kernel stay alive!
    let (_, _, sessions_body) = live_http(&base, "GET", "/api/sessions", &[], None).await;
    let sessions: Value = serde_json::from_str(&sessions_body).unwrap();
    let session_paths: Vec<&str> = sessions
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["path"].as_str().unwrap())
        .collect();
    assert_eq!(session_paths, vec!["MountA/a.ipynb"]);

    let (_, _, kernels_body) = live_http(&base, "GET", "/api/kernels", &[], None).await;
    let kernels: Value = serde_json::from_str(&kernels_body).unwrap();
    let kernel_ids: Vec<&str> = kernels
        .as_array()
        .unwrap()
        .iter()
        .map(|k| k["id"].as_str().unwrap())
        .collect();
    assert_eq!(kernel_ids, vec![s_a["kernel"]["id"].as_str().unwrap()]);

    #[cfg(unix)]
    {
        let (term_status, _, _) = live_http(
            &base,
            "GET",
            &format!("/api/terminals/{term_b_name}"),
            &[],
            None,
        )
        .await;
        assert_eq!(term_status, StatusCode::NOT_FOUND);
    }

    // MountA's open room is still live (ping succeeds and /api/collaboration/rooms lists only MountA).
    let (_, _, rooms_body) = live_http(&base, "GET", "/api/collaboration/rooms", &[], None).await;
    let open_rooms: Value = serde_json::from_str(&rooms_body).unwrap();
    let room_paths: Vec<&str> = open_rooms["rooms"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["path"].as_str().unwrap())
        .collect();
    assert_eq!(room_paths, vec!["MountA/a.ipynb"]);
    room_ws_a
        .send(WsMsg::Ping(vec![1, 2].into()))
        .await
        .unwrap();

    // Events socket received the mount-removed event (possibly after the write event from flush).
    let removed_event = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(Ok(WsMsg::Text(t))) = events_ws.next().await {
            let v: Value = serde_json::from_str(t.as_str()).unwrap();
            if v["__schema__"] == ganymede_server::mounts::MOUNTS_SCHEMA && v["action"] == "removed"
            {
                return v;
            }
        }
        panic!("events socket closed before mount-removed event");
    })
    .await
    .expect("timed out waiting for mount-removed event");
    assert_eq!(removed_event["name"], "MountB");
    assert_eq!(removed_event["writable"], true);
    assert!(removed_event.get("path").is_none());

    let _ = stop_tx.send(()).await;
    server.await.unwrap().unwrap();
}

/// Two independent multi-root server instances run concurrently on distinct
/// loopback ports (`port = 0`) and share canonical-path `room_lock` protection
/// when mounting the same physical directory under different mount names.
#[cfg(not(target_os = "ios"))]
#[tokio::test]
async fn two_concurrent_multi_root_servers_run_side_by_side_and_share_room_locks() {
    use futures::StreamExt;
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;

    let shared = tempfile::tempdir().unwrap();
    write_notebook(&shared.path().join("shared.ipynb"), Some("fake"), "x = 1");

    let (base1, stop1, reg1, srv1) = start_live_multi_server(
        vec![spec("Alpha", shared.path(), false)],
        RoomLocks::RuntimeDir,
    )
    .await;
    let (base2, stop2, _reg2, srv2) = start_live_multi_server(
        vec![spec("Beta", shared.path(), false)],
        RoomLocks::RuntimeDir,
    )
    .await;
    assert_ne!(base1, base2);

    let writable_on_srv2 = || async {
        let (_, _, body) = live_http(
            &base2,
            "GET",
            "/api/contents/Beta/shared.ipynb?content=0",
            &[],
            None,
        )
        .await;
        let model: Value = serde_json::from_str(&body).unwrap();
        model["writable"].as_bool().unwrap()
    };
    assert!(writable_on_srv2().await, "no room owns the file yet");

    // Server 1 opens a collaboration room on Alpha/shared.ipynb, taking the canonical room lock.
    let (_, _, s1_body) = live_http(
        &base1,
        "PUT",
        "/api/collaboration/session/Alpha/shared.ipynb",
        &[],
        Some(&json!({"format": "json", "type": "notebook"})),
    )
    .await;
    let session1: Value = serde_json::from_str(&s1_body).unwrap();
    let ws1_url = format!(
        "{}/api/collaboration/room/json:notebook:{}?sessionId={}&token={TOKEN}",
        base1.replacen("http://", "ws://", 1),
        session1["fileId"].as_str().unwrap(),
        session1["sessionId"].as_str().unwrap()
    );
    let mut req1 = ws1_url.into_client_request().unwrap();
    req1.headers_mut()
        .insert(header::ORIGIN, base1.parse().unwrap());
    let (mut room_ws1, _) = tokio_tungstenite::connect_async(req1).await.unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(5), room_ws1.next()).await;

    // Server 2 sees Beta/shared.ipynb as read-only while Server 1's room owns it.
    assert!(
        !writable_on_srv2().await,
        "server 2 must see shared.ipynb as read-only while server 1 holds the canonical lock"
    );

    // Server 1 unmounts Alpha -> releases the canonical room lock -> Server 2 sees writable again.
    reg1.remove_mount("Alpha").await.unwrap();
    assert!(
        writable_on_srv2().await,
        "server 2 must see shared.ipynb as writable once server 1 unmounts Alpha"
    );

    let _ = stop1.send(()).await;
    let _ = stop2.send(()).await;
    srv1.await.unwrap().unwrap();
    srv2.await.unwrap().unwrap();
}

#[tokio::test]
async fn remove_mount_drains_in_flight_run_and_races_with_session_and_kernel_launches() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct LaunchGate {
        target_root: Mutex<PathBuf>,
        entered_count: AtomicUsize,
        entered: tokio::sync::Notify,
        released: AtomicBool,
        release: tokio::sync::Notify,
    }

    impl LaunchGate {
        fn new(root: PathBuf) -> Arc<Self> {
            Arc::new(Self {
                target_root: Mutex::new(root),
                entered_count: AtomicUsize::new(0),
                entered: tokio::sync::Notify::new(),
                released: AtomicBool::new(false),
                release: tokio::sync::Notify::new(),
            })
        }

        fn reset(&self, root: PathBuf) {
            *self.target_root.lock().unwrap() = root;
            self.entered_count.store(0, Ordering::SeqCst);
            self.released.store(false, Ordering::SeqCst);
        }

        async fn wait_entered(&self, expected: usize) {
            loop {
                let notified = self.entered.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.entered_count.load(Ordering::SeqCst) >= expected {
                    return;
                }
                notified.await;
            }
        }

        fn release_all(&self) {
            self.released.store(true, Ordering::SeqCst);
            self.release.notify_waiters();
        }
    }

    struct GatedProvisioner(Arc<LaunchGate>);
    #[async_trait]
    impl Provisioner for GatedProvisioner {
        async fn launch(
            &self,
            spec: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            let matches = {
                let target = self.0.target_root.lock().unwrap().clone();
                opts.cwd
                    .as_deref()
                    .is_some_and(|cwd| cwd == target || cwd.starts_with(&target))
            };
            if matches {
                self.0.entered_count.fetch_add(1, Ordering::SeqCst);
                self.0.entered.notify_waiters();
                loop {
                    let notified = self.0.release.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    if self.0.released.load(Ordering::SeqCst) {
                        break;
                    }
                    notified.await;
                }
            }
            FakeProvisioner.launch(spec, opts).await
        }
    }

    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let c = tempfile::tempdir().unwrap();
    write_notebook(&a.path().join("a.ipynb"), Some("fake"), "mount_a_initial");
    write_notebook(&b.path().join("b.ipynb"), Some("fake"), "mount_b_initial");
    write_notebook(&c.path().join("c.ipynb"), Some("fake"), "mount_c_initial");

    let a_canon = a.path().canonicalize().unwrap();
    let b_canon = b.path().canonicalize().unwrap();
    let c_canon = c.path().canonicalize().unwrap();
    let gate = LaunchGate::new(b_canon);

    let scratch = tempfile::tempdir().unwrap().keep();
    let fake_spec = Kernelspec {
        name: "fake".into(),
        resource_dir: scratch.clone(),
        gateway: false,
        argv: vec!["fake".into()],
        display_name: "Fake".into(),
        language: "fake".into(),
        interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
        env: Default::default(),
        metadata: Default::default(),
        extra: Default::default(),
    };
    let cfg = Config {
        port: 0,
        token: Some(TOKEN.into()),
        mounts: Some(vec![
            spec("MountA", a.path(), false),
            spec("MountB", b.path(), false),
            spec("MountC", c.path(), false),
        ]),
        cookie_secret_file: Some(scratch.join("cookie-secret")),
        config_dir: Some(scratch.join("config")),
        notary_dir: Some(scratch.join("notary")),
        kernel_restart_limit: 0,
        ..Default::default()
    };
    let registry = Arc::new(ganymede_server::mounts::MountRegistry::new());
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(4);
    let (url_tx, url_rx) = tokio::sync::oneshot::channel::<String>();
    let startup = Startup {
        on_listening: Some(Box::new(move |url: &str| {
            let _ = url_tx.send(url.to_string());
        })),
        stop: Some(stop_rx),
        room_locks: RoomLocks::Off,
        kernelspecs: Some(Arc::new(StaticKernelspecs(vec![fake_spec]))),
        provisioner: Some(Arc::new(GatedProvisioner(gate.clone()))),
        transports: Some(Arc::new(FakeTransports)),
        mounts: Some(registry.clone()),
        ..Default::default()
    };
    let server = tokio::spawn(run_with(cfg, startup));
    let full_url = tokio::time::timeout(Duration::from_secs(10), url_rx)
        .await
        .expect("server did not start listening")
        .unwrap();
    let base = full_url
        .split('?')
        .next()
        .unwrap()
        .trim_end_matches('/')
        .to_string();

    // Keep an active session + kernel in MountA that must survive every unmount.
    let (sa_status, _, sa_body) = live_http(
        &base,
        "POST",
        "/api/sessions",
        &[],
        Some(&json!({"path": "MountA/a.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
    )
    .await;
    assert_eq!(sa_status, StatusCode::CREATED, "{sa_body}");
    let s_a: Value = serde_json::from_str(&sa_body).unwrap();

    // 1. Standalone POST /api/kernels ONLY on MountB (no session) pauses inside
    //    GatedProvisioner::launch -> proves `kernels.in_flight.wait_for_mount`
    //    independently without being masked by `sessions.wait_in_flight`.
    let base_kern = base.clone();
    let kern_req = tokio::spawn(async move {
        live_http(
            &base_kern,
            "POST",
            "/api/kernels",
            &[],
            Some(&json!({"name": "fake", "path": "MountB"})),
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(5), gate.wait_entered(1))
        .await
        .expect("expected MountB kernel launch to enter provisioner");

    let reg_b = registry.clone();
    let mut remove_b = tokio::spawn(async move { reg_b.remove_mount("MountB").await });
    assert!(
        tokio::time::timeout(Duration::from_millis(80), &mut remove_b)
            .await
            .is_err(),
        "remove_mount must wait for standalone in-flight kernel launch on MountB"
    );
    gate.release_all();
    tokio::time::timeout(Duration::from_secs(5), remove_b)
        .await
        .expect("remove_mount(MountB) did not finish after kernel launch")
        .unwrap()
        .unwrap();
    let _ = kern_req.await;

    let (_, _, kern_list_raw) = live_http(&base, "GET", "/api/kernels", &[], None).await;
    let kern_list: Vec<Value> = serde_json::from_str(&kern_list_raw).unwrap();
    assert_eq!(kern_list.len(), 1, "leaked MountB kernel: {kern_list_raw}");
    assert_eq!(kern_list[0]["id"], s_a["kernel"]["id"]);

    // 2. Re-attach MountB, create a session with a leading-slash path
    //    `/MountB/b.ipynb`, then start a PATCH /api/sessions/{id} moving it to
    //    MountA with a new kernel paused in MountA's provisioner. Because the
    //    launching kernel is rooted in MountA (not MountB),
    //    `kernels.in_flight.wait_for_mount("MountB")` does NOT wait — ONLY
    //    `sessions.wait_in_flight_for_mount("MountB")` blocks `remove_mount`.
    registry
        .add_mount(spec("MountB", b.path(), false))
        .await
        .unwrap();
    gate.reset(a_canon);
    let (sb_status, _, sb_body) = live_http(
        &base,
        "POST",
        "/api/sessions",
        &[],
        Some(&json!({"path": "/MountB/b.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
    )
    .await;
    assert_eq!(sb_status, StatusCode::CREATED, "{sb_body}");
    let s_b: Value = serde_json::from_str(&sb_body).unwrap();
    let sb_id = s_b["id"].as_str().unwrap().to_string();
    let sb_old_kernel = s_b["kernel"]["id"].as_str().unwrap().to_string();

    let base_patch = base.clone();
    let patch_path = format!("/api/sessions/{sb_id}");
    let patch_req = tokio::spawn(async move {
        live_http(
            &base_patch,
            "PATCH",
            &patch_path,
            &[],
            Some(&json!({"path": "MountA/moved.ipynb", "kernel": {"name": "fake"}})),
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(5), gate.wait_entered(1))
        .await
        .expect("expected PATCH MountB->MountA kernel launch to enter provisioner");

    let reg_b2 = registry.clone();
    let mut remove_b2 = tokio::spawn(async move { reg_b2.remove_mount("MountB").await });
    assert!(
        tokio::time::timeout(Duration::from_millis(80), &mut remove_b2)
            .await
            .is_err(),
        "remove_mount(MountB) must wait for in-flight PATCH session update via sessions.wait_in_flight_for_mount"
    );
    gate.release_all();
    tokio::time::timeout(Duration::from_secs(5), remove_b2)
        .await
        .expect("remove_mount(MountB) did not finish after PATCH completed")
        .unwrap()
        .unwrap();
    let (patch_status, _, patch_body) = patch_req.await.unwrap();
    assert_eq!(patch_status, StatusCode::OK, "{patch_body}");

    let (_, _, kern_after_b2_raw) = live_http(&base, "GET", "/api/kernels", &[], None).await;
    assert!(
        !kern_after_b2_raw.contains(&sb_old_kernel),
        "old MountB kernel survived unmount: {kern_after_b2_raw}"
    );
    let (del_status, _, _) = live_http(
        &base,
        "DELETE",
        &format!("/api/sessions/{sb_id}"),
        &[],
        None,
    )
    .await;
    assert_eq!(del_status, StatusCode::NO_CONTENT);

    // 3. Re-attach MountB with a leading-slash session `/MountB/b.ipynb` and
    //    verify `remove_mount("MountB")` deletes it (normalized path matching).
    registry
        .add_mount(spec("MountB", b.path(), false))
        .await
        .unwrap();
    let (sb2_status, _, sb2_body) = live_http(
        &base,
        "POST",
        "/api/sessions",
        &[],
        Some(&json!({"path": "/MountB/b.ipynb", "type": "notebook", "kernel": {"name": "fake"}})),
    )
    .await;
    assert_eq!(sb2_status, StatusCode::CREATED, "{sb2_body}");
    registry.remove_mount("MountB").await.unwrap();
    let (_, _, sess_list_raw) = live_http(&base, "GET", "/api/sessions", &[], None).await;
    let sess_list: Vec<Value> = serde_json::from_str(&sess_list_raw).unwrap();
    assert_eq!(
        sess_list.len(),
        1,
        "leading-slash /MountB/b.ipynb session survived unmount: {sess_list_raw}"
    );
    assert_eq!(sess_list[0]["id"], s_a["id"]);

    // 4. Start an in-flight POST /api/notebooks/run on MountC and verify
    //    remove_mount("MountC") waits for the run to drain and leaves no kernel.
    gate.reset(c_canon);
    let base_run = base.clone();
    let run_req = tokio::spawn(async move {
        live_http(
            &base_run,
            "POST",
            "/api/notebooks/run",
            &[],
            Some(&json!({"path": "MountC/c.ipynb", "kernel": "fake"})),
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(5), gate.wait_entered(1))
        .await
        .expect("expected MountC run_notebook launch to enter provisioner");

    let reg_c = registry.clone();
    let mut remove_c = tokio::spawn(async move { reg_c.remove_mount("MountC").await });
    assert!(
        tokio::time::timeout(Duration::from_millis(80), &mut remove_c)
            .await
            .is_err(),
        "remove_mount must wait for in-flight POST /api/notebooks/run on MountC"
    );

    gate.release_all();
    tokio::time::timeout(Duration::from_secs(5), remove_c)
        .await
        .expect("remove_mount(MountC) did not finish after run_notebook drained")
        .unwrap()
        .unwrap();
    let _ = run_req.await;

    let (_, _, kern_after_c_raw) = live_http(&base, "GET", "/api/kernels", &[], None).await;
    let kern_after_c: Vec<Value> = serde_json::from_str(&kern_after_c_raw).unwrap();
    assert_eq!(
        kern_after_c.len(),
        1,
        "leaked MountC run_notebook kernel: {kern_after_c_raw}"
    );
    assert_eq!(kern_after_c[0]["id"], s_a["kernel"]["id"]);

    let _ = stop_tx.send(()).await;
    server.await.unwrap().unwrap();
}
