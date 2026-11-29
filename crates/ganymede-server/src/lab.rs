//! Serving JupyterLab's own frontend: the page with its page config, the
//! static bundle, themes, prebuilt (federated) extensions, and the
//! `/lab/api/*` endpoints `jupyterlab_server` provides. The endpoint set
//! and response shapes follow `jupyterlab_server` 2.x as JupyterLab 4
//! calls it; Jupyverse documents the same list.
//!
//! JupyterLab's application directory (`share/jupyter/lab`) holds
//! `static/`, `schemas/`, and `themes/`. Pointing `--static-dir` at its
//! `static/` directory turns this on; [`Lab::detect`] recognises the
//! layout.

use crate::routes::HttpError;
use crate::AppState;
use axum::extract::{Path, Query, State};
use axum::http::{header, Extensions, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Redirect, Response};
use axum::routing::get;
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::path::{Path as FsPath, PathBuf};
use tower_http::services::ServeDir;

/// Message types JupyterLab's kernel client may drop from its pending
/// message tracking. Copied from `jupyterlab_server`'s page config.
const UNTRACKED_MESSAGE_TYPES: &[&str] = &[
    "comm_info_request",
    "comm_info_reply",
    "kernel_info_request",
    "kernel_info_reply",
    "shutdown_request",
    "shutdown_reply",
    "interrupt_request",
    "interrupt_reply",
    "debug_request",
    "debug_reply",
    "stream",
    "display_data",
    "update_display_data",
    "execute_input",
    "execute_result",
    "error",
    "status",
    "clear_output",
    "debug_event",
    "input_request",
    "input_reply",
];

/// A prebuilt extension found in a `labextensions` directory.
#[derive(Debug, Clone)]
pub struct FederatedExtension {
    pub name: String,
    pub dir: PathBuf,
    /// The `jupyterlab._build` object from its `package.json`.
    pub build: Map<String, Value>,
    pub version: String,
    /// `jupyterlab.disabledExtensions` from its `package.json`: plugins
    /// it replaces, which JupyterLab turns off while it is enabled.
    pub disables: Vec<String>,
}

/// JupyterLab's application directory and the state it needs.
#[derive(Debug, Clone)]
pub struct Lab {
    pub static_dir: PathBuf,
    pub schemas_dir: PathBuf,
    pub themes_dir: PathBuf,
    pub app_name: String,
    pub app_version: String,
    /// The packaged `index.html`, a Jinja template.
    template: String,
    pub extensions: Vec<FederatedExtension>,
    /// `lab/user-settings` under the Jupyter config dir.
    pub user_settings_dir: PathBuf,
    /// `lab/workspaces` under the Jupyter config dir.
    pub workspaces_dir: PathBuf,
    /// `labconfig/page_config.json` under the Jupyter config dir, read on
    /// each page load for `disabledExtensions`.
    pub page_config_file: PathBuf,
    /// Absolute contents root, reported as `serverRoot` (`None` in
    /// multi-root mode, where `/` is a virtual directory with no single path).
    pub server_root: Option<PathBuf>,
}

impl Lab {
    /// `Some` when `static_dir` is JupyterLab's static bundle: an
    /// `index.html` carrying `jupyter-config-data` and a `package.json`
    /// with a `jupyterlab` section.
    pub fn detect(
        static_dir: &FsPath,
        labextension_dirs: &[PathBuf],
        config_dir: &FsPath,
        server_root: &FsPath,
    ) -> Option<Lab> {
        Self::detect_with_root(static_dir, labextension_dirs, config_dir, Some(server_root))
    }

    /// Like [`Lab::detect`], for multi-root mode where `/` has no single
    /// filesystem path (`serverRoot` is `""`, and LSP `rootUri` /
    /// `virtualDocumentsUri` are omitted).
    pub fn detect_multi_root(
        static_dir: &FsPath,
        labextension_dirs: &[PathBuf],
        config_dir: &FsPath,
    ) -> Option<Lab> {
        Self::detect_with_root(static_dir, labextension_dirs, config_dir, None)
    }

    fn detect_with_root(
        static_dir: &FsPath,
        labextension_dirs: &[PathBuf],
        config_dir: &FsPath,
        server_root: Option<&FsPath>,
    ) -> Option<Lab> {
        let template = std::fs::read_to_string(static_dir.join("index.html")).ok()?;
        if !template.contains("jupyter-config-data") {
            return None;
        }
        let pkg = read_json(&static_dir.join("package.json"))?;
        let lab = pkg.get("jupyterlab")?;
        let app_dir = static_dir.parent()?;
        Some(Lab {
            static_dir: static_dir.to_path_buf(),
            schemas_dir: app_dir.join("schemas"),
            themes_dir: app_dir.join("themes"),
            app_name: lab
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("JupyterLab")
                .to_string(),
            app_version: lab
                .get("version")
                .or_else(|| pkg.get("version"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            template,
            extensions: find_extensions(labextension_dirs),
            user_settings_dir: config_dir.join("lab").join("user-settings"),
            workspaces_dir: config_dir.join("lab").join("workspaces"),
            page_config_file: page_config_file(config_dir),
            server_root: server_root.map(FsPath::to_path_buf),
        })
    }

    fn page_config(
        &self,
        base_url: &str,
        token: Option<&str>,
        tree_path: &str,
        workspace: &str,
        terminals: bool,
    ) -> Value {
        let full = |p: &str| format!("{base_url}{p}");
        let federated: Vec<Value> = self
            .extensions
            .iter()
            .map(|e| {
                let get = |k: &str| e.build.get(k).cloned().unwrap_or(Value::Null);
                let mut m = Map::new();
                m.insert("name".into(), e.name.clone().into());
                m.insert("load".into(), get("load"));
                m.insert("entrypoints".into(), get("entrypoints"));
                for k in ["extension", "mimeExtension", "style"] {
                    if let Some(v) = e.build.get(k) {
                        m.insert(k.into(), v.clone());
                    }
                }
                Value::Object(m)
            })
            .collect();
        let root = self
            .server_root
            .as_deref()
            .map(|r| r.to_string_lossy().into_owned())
            .unwrap_or_default();
        let mut config = json!({
            "allow_hidden_files": false,
            "appName": self.app_name,
            "appNamespace": "lab",
            "appUrl": "/lab",
            "appVersion": self.app_version,
            "baseUrl": base_url,
            "buildAvailable": false,
            "buildCheck": false,
            "cacheFiles": false,
            "copyAbsolutePath": false,
            "delete_to_trash": false,
            "devMode": false,
            "disabledExtensions": page_disabled_extensions(&self.page_config_file, &self.extensions),
            "exposeAppInBrowser": false,
            "extensionManager": {"name": "read-only", "can_install": false, "install_path": null},
            "federated_extensions": federated,
            "fullAppUrl": full("lab"),
            "fullLabextensionsUrl": full("lab/extensions"),
            "fullLicensesUrl": full("lab/api/licenses"),
            "fullListingsUrl": full("lab/api/listings"),
            "fullMathjaxUrl": "https://cdnjs.cloudflare.com/ajax/libs/mathjax/2.7.7/MathJax.js",
            "fullSettingsUrl": full("lab/api/settings"),
            "fullStaticUrl": full("static/lab"),
            "fullThemesUrl": full("lab/api/themes"),
            "fullTranslationsApiUrl": full("lab/api/translations"),
            "fullTreeUrl": full("lab/tree"),
            "fullWorkspacesApiUrl": full("lab/api/workspaces"),
            "ignorePlugins": [],
            "labextensionsUrl": "/lab/extensions",
            "licensesUrl": "/lab/api/licenses",
            "listingsUrl": "/lab/api/listings",
            "mathjaxConfig": "TeX-AMS_HTML-full,Safe",
            "mode": "multiple-document",
            "news": {"disabled": true},
            "notebookStartsKernel": true,
            "preferredPath": "/",
            "quitButton": false,
            "serverRoot": root,
            "settingsUrl": "/lab/api/settings",
            "store_id": 0,
            "terminalsAvailable": terminals,
            "themesUrl": "/lab/api/themes",
            "token": token.unwrap_or(""),
            "translationsApiUrl": "/lab/api/translations",
            "treePath": tree_path,
            "treeUrl": "/lab/tree",
            "untracked_message_types": UNTRACKED_MESSAGE_TYPES,
            "workspace": workspace,
            "workspacesApiUrl": "/lab/api/workspaces",
            "wsUrl": "",
        });
        if let (Some(root_dir), Some(obj)) = (&self.server_root, config.as_object_mut()) {
            obj.insert("rootUri".into(), ganymede_lsp::file_uri(root_dir).into());
            obj.insert(
                "virtualDocumentsUri".into(),
                ganymede_lsp::virtual_documents_uri(root_dir).into(),
            );
        }
        config
    }

    fn render_page(
        &self,
        base_url: &str,
        token: Option<&str>,
        tree_path: &str,
        workspace: &str,
        terminals: bool,
    ) -> String {
        let config = self.page_config(base_url, token, tree_path, workspace, terminals);
        render_template(&self.template, &config, base_url)
    }

    // ----- settings ----------------------------------------------------

    /// Every settings schema: the application's, then each prebuilt
    /// extension's. `(id, schema file, version)`.
    fn schema_files(&self) -> Vec<(String, PathBuf, String)> {
        let mut out = schemas_under(&self.schemas_dir, &self.app_version);
        for e in &self.extensions {
            out.extend(schemas_under(&e.dir.join("schemas"), &e.version));
        }
        out
    }

    fn user_settings_path(&self, id: &str) -> Option<PathBuf> {
        let (pkg, plugin) = id.split_once(':')?;
        if !safe_segments(pkg) || !safe_segments(plugin) || plugin.contains('/') {
            return None;
        }
        Some(
            self.user_settings_dir
                .join(pkg)
                .join(format!("{plugin}.jupyterlab-settings")),
        )
    }

    fn plugin_settings(&self, id: &str, schema_file: &FsPath, version: &str) -> Value {
        let schema = read_json(schema_file).unwrap_or_else(|| json!({}));
        let user = self.user_settings_path(id);
        let raw = user
            .as_ref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .unwrap_or_else(|| "{}".into());
        let settings: Value = json5::from_str(&raw).unwrap_or_else(|_| json!({}));
        let meta = user.as_ref().and_then(|p| std::fs::metadata(p).ok());
        let time = |t: Option<std::time::SystemTime>| -> Value {
            t.and_then(|t| jiff::Timestamp::try_from(t).ok())
                .map(|t| rfc3339(t).into())
                .unwrap_or(Value::Null)
        };
        json!({
            "id": id,
            "raw": raw,
            "schema": schema,
            "settings": settings,
            "version": version,
            "last_modified": time(meta.as_ref().and_then(|m| m.modified().ok())),
            "created": time(meta.as_ref().and_then(|m| m.created().ok())),
        })
    }

    // ----- workspaces --------------------------------------------------

    /// Where workspace `id` is saved: the file JupyterLab's server uses
    /// (#492), so ids that differ only in punctuation get files of their
    /// own and a long id still fits a file name.
    fn workspace_path(&self, id: &str) -> PathBuf {
        self.workspaces_dir
            .join(format!("{}.jupyterlab-workspace", workspace_slug(id)))
    }

    /// Where Ganymede saved workspace `id` before #492, if that file is
    /// this workspace's: ids such as `a/b` and `a:b` shared the name.
    fn legacy_workspace(&self, id: &str) -> Option<(PathBuf, Value)> {
        let path = self.legacy_workspace_path(id);
        if path == self.workspace_path(id) {
            return None;
        }
        let ws = read_json(&path)?;
        (ws.pointer("/metadata/id").and_then(Value::as_str) == Some(id)).then_some((path, ws))
    }

    fn legacy_workspace_path(&self, id: &str) -> PathBuf {
        let slug: String = id
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        self.workspaces_dir
            .join(format!("{slug}.jupyterlab-workspace"))
    }
}

/// Routes for the page, assets, and `/lab/api/*`. Assets are public, as
/// in `jupyter_server`; the page sends a browser without a login to
/// `/login`, and the API answers 403.
pub fn router(state: AppState, lab: &Lab) -> Router {
    let pages = Router::new()
        .route("/lab", get(page_root))
        .route("/lab/tree", get(page_root))
        .route("/lab/tree/{*path}", get(page_tree))
        .route("/lab/workspaces/{*name}", get(page_workspace))
        .route_layer(axum::middleware::from_fn_with_state(
            state.clone(),
            crate::auth::page,
        ));
    let api = Router::new()
        .route("/lab/api/settings", get(list_settings))
        .route(
            "/lab/api/settings/{*id}",
            get(get_settings).put(put_settings),
        )
        .route("/lab/api/workspaces", get(list_workspaces))
        .route(
            "/lab/api/workspaces/{*id}",
            get(get_workspace)
                .put(put_workspace)
                .delete(delete_workspace),
        )
        .route("/lab/api/translations", get(list_translations))
        .route("/lab/api/translations/{locale}", get(get_translation))
        .route("/lab/api/listings/{*path}", get(listings))
        .route("/lab/api/plugins", get(plugins))
        .route("/lab/api/licenses", get(licenses))
        .route(
            "/lab/api/extensions",
            get(list_extensions).post(change_extension),
        )
        .route_layer(axum::middleware::from_fn_with_state(
            state.clone(),
            crate::auth::api,
        ));
    let mut public =
        Router::new()
            .route(
                "/",
                get(|State(s): State<AppState>| async move {
                    Redirect::to(&format!("{}lab", s.base_url))
                }),
            )
            .nest_service("/static/lab", ServeDir::new(&lab.static_dir))
            .route("/lab/api/themes/{*path}", get(theme_file));
    for e in &lab.extensions {
        public = public.nest_service(
            &format!("/lab/extensions/{}", e.name),
            ServeDir::new(&e.dir),
        );
    }
    pages.merge(api).merge(public).with_state(state)
}

fn lab_of(s: &AppState) -> HttpResult<&Lab> {
    s.lab
        .as_deref()
        .ok_or_else(|| HttpError(404, "JupyterLab is not configured".into()))
}

type HttpResult<T> = std::result::Result<T, HttpError>;

// ----- page -----------------------------------------------------------------

async fn page_root(
    State(s): State<AppState>,
    ext: Extensions,
    headers: HeaderMap,
) -> HttpResult<Response> {
    page(&s, &ext, &headers, "", "default")
}

async fn page_tree(
    State(s): State<AppState>,
    Path(path): Path<String>,
    ext: Extensions,
    headers: HeaderMap,
) -> HttpResult<Response> {
    page(&s, &ext, &headers, &path, "default")
}

async fn page_workspace(
    State(s): State<AppState>,
    Path(name): Path<String>,
    ext: Extensions,
    headers: HeaderMap,
) -> HttpResult<Response> {
    // `/lab/workspaces/{name}/tree/{path}` opens a path in a workspace.
    let (name, tree) = name.split_once("/tree/").unwrap_or((&name, ""));
    page(&s, &ext, &headers, tree, name)
}

/// The page, with an `_xsrf` cookie when the browser has none, as
/// `jupyter_server` sets it on every page it renders.
fn page(
    s: &AppState,
    ext: &Extensions,
    headers: &HeaderMap,
    tree_path: &str,
    workspace: &str,
) -> HttpResult<Response> {
    let lab = lab_of(s)?;
    // The page hands its token to the browser, so only to one that already
    // has it (or its login cookie), as `auth::page` found: a tailnet login (`[tailscale] allow`)
    // gets an empty one and keeps authenticating by identity, so it stays
    // under the cookie's checks, off `/mcp`, and revocable.
    let token = s.token.as_deref().filter(|_| {
        matches!(
            ext.get::<crate::auth::Via>(),
            Some(crate::auth::Via::Token | crate::auth::Via::Cookie)
        )
    });
    let html = Html(lab.render_page(
        &s.base_url,
        token,
        tree_path,
        workspace,
        s.terminals.is_some(),
    ));
    Ok(match crate::auth::xsrf_cookie(s, headers) {
        Some(cookie) => ([(header::SET_COOKIE, cookie)], html).into_response(),
        None => html.into_response(),
    })
}

// ----- themes ---------------------------------------------------------------

/// `/lab/api/themes/{package}/{file}`: the application's themes, then
/// each prebuilt extension's `themes/` directory.
async fn theme_file(State(s): State<AppState>, Path(path): Path<String>) -> Response {
    let Ok(lab) = lab_of(&s) else {
        return HttpError(404, "not found".into()).into_response();
    };
    if !safe_segments(&path) {
        return HttpError(404, "not found".into()).into_response();
    }
    let mut candidates = vec![lab.themes_dir.join(&path)];
    candidates.extend(
        lab.extensions
            .iter()
            .map(|e| e.dir.join("themes").join(&path)),
    );
    for c in candidates {
        if let Ok(bytes) = tokio::fs::read(&c).await {
            let mime = mime_for(&c);
            return ([(header::CONTENT_TYPE, mime)], bytes).into_response();
        }
    }
    HttpError(404, format!("no theme file {path}")).into_response()
}

fn mime_for(p: &FsPath) -> &'static str {
    match p.extension().and_then(|e| e.to_str()).unwrap_or("") {
        "css" => "text/css; charset=utf-8",
        "js" => "text/javascript; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "json" => "application/json",
        _ => "application/octet-stream",
    }
}

// ----- settings -------------------------------------------------------------

#[derive(Deserialize, Default)]
struct SettingsQuery {
    ids_only: Option<String>,
}

async fn list_settings(
    State(s): State<AppState>,
    Query(q): Query<SettingsQuery>,
) -> HttpResult<Json<Value>> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        let files = lab.schema_files();
        let ids_only = matches!(q.ids_only.as_deref(), Some("true" | "1"));
        let settings: Vec<Value> = files
            .iter()
            .map(|(id, file, version)| {
                if ids_only {
                    json!({"id": id})
                } else {
                    lab.plugin_settings(id, file, version)
                }
            })
            .collect();
        Ok(Json(json!({ "settings": settings })))
    })
    .await
}

async fn get_settings(
    State(s): State<AppState>,
    Path(id): Path<String>,
) -> HttpResult<Json<Value>> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        let (_, file, version) = lab
            .schema_files()
            .into_iter()
            .find(|(i, ..)| *i == id)
            .ok_or_else(|| HttpError(404, format!("Schema not found: {id}")))?;
        Ok(Json(lab.plugin_settings(&id, &file, &version)))
    })
    .await
}

#[derive(Deserialize, Default)]
struct RawSettings {
    raw: Option<String>,
}

async fn put_settings(
    State(s): State<AppState>,
    Path(id): Path<String>,
    crate::routes::LenientJson(body): crate::routes::LenientJson<RawSettings>,
) -> HttpResult<StatusCode> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        if !lab.schema_files().iter().any(|(i, ..)| *i == id) {
            return Err(HttpError(404, format!("Schema not found: {id}")));
        }
        let raw = body
            .raw
            .ok_or_else(|| HttpError(400, "PUT needs {\"raw\": ...}".into()))?;
        json5::from_str::<Value>(&raw)
            .map_err(|e| HttpError(400, format!("settings are not valid JSON5: {e}")))?;
        let path = lab
            .user_settings_path(&id)
            .ok_or_else(|| HttpError(400, format!("bad settings id {id}")))?;
        write_atomic(&path, raw.as_bytes())?;
        Ok(StatusCode::NO_CONTENT)
    })
    .await
}

// ----- workspaces -----------------------------------------------------------

async fn list_workspaces(State(s): State<AppState>) -> HttpResult<Json<Value>> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        let mut ids = Vec::new();
        let mut values = Vec::new();
        if let Ok(entries) = std::fs::read_dir(&lab.workspaces_dir) {
            let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
            paths.sort();
            for p in paths {
                if p.extension().and_then(|e| e.to_str()) != Some("jupyterlab-workspace") {
                    continue;
                }
                let Some(ws) = read_json(&p) else { continue };
                let Some(id) = ws.pointer("/metadata/id").and_then(Value::as_str) else {
                    continue;
                };
                ids.push(Value::from(id));
                values.push(ws);
            }
        }
        Ok(Json(json!({"workspaces": {"ids": ids, "values": values}})))
    })
    .await
}

async fn get_workspace(
    State(s): State<AppState>,
    Path(id): Path<String>,
) -> HttpResult<Json<Value>> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        Ok(Json(
            read_json(&lab.workspace_path(&id))
                .or_else(|| lab.legacy_workspace(&id).map(|(_, ws)| ws))
                .unwrap_or_else(|| json!({"data": {}, "metadata": {"id": id}})),
        ))
    })
    .await
}

async fn put_workspace(
    State(s): State<AppState>,
    Path(id): Path<String>,
    crate::routes::LenientJson(body): crate::routes::LenientJson<Value>,
) -> HttpResult<StatusCode> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        let Value::Object(mut ws) = body else {
            return Err(HttpError(400, "workspace must be a JSON object".into()));
        };
        if !ws.get("data").map(Value::is_object).unwrap_or(false) {
            return Err(HttpError(400, "workspace needs a data object".into()));
        }
        let meta = ws
            .entry("metadata")
            .or_insert_with(|| json!({}))
            .as_object_mut()
            .ok_or_else(|| HttpError(400, "workspace metadata must be an object".into()))?;
        meta.insert("id".into(), id.clone().into());
        meta.insert("last_modified".into(), ganymede_api::now_iso().into());
        let bytes = serde_json::to_vec(&Value::Object(ws)).unwrap();
        write_atomic(&lab.workspace_path(&id), &bytes)?;
        // Saved under the new name: the old file would list it twice.
        if let Some((old, _)) = lab.legacy_workspace(&id) {
            let _ = std::fs::remove_file(old);
        }
        Ok(StatusCode::NO_CONTENT)
    })
    .await
}

async fn delete_workspace(
    State(s): State<AppState>,
    Path(id): Path<String>,
) -> HttpResult<StatusCode> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        let legacy = lab.legacy_workspace(&id).map(|(p, _)| p);
        let mut found = false;
        for path in std::iter::once(lab.workspace_path(&id)).chain(legacy) {
            match std::fs::remove_file(path) {
                Ok(()) => found = true,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(HttpError(500, e.to_string())),
            }
        }
        if found {
            Ok(StatusCode::NO_CONTENT)
        } else {
            Err(HttpError(404, format!("workspace {id} not found")))
        }
    })
    .await
}

/// `jupyterlab_server`'s `slugify(id)`, which names a workspace's file:
/// lowercase ASCII letters, digits, `_` and `-`, runs of spaces and
/// hyphens as one `-`, cut to fit, then `-` and the first four hex digits
/// of the SHA-256 of the id (without a leading `/`), which keeps ids that
/// differ only in dropped characters apart. Unlike it, a non-ASCII
/// character is dropped rather than NFKC-folded, and `%` escapes are not
/// decoded a second time; such ids still get a file of their own.
fn workspace_slug(id: &str) -> String {
    use sha2::{Digest, Sha256};
    // 128 less `.jupyterlab-workspace`, less the 5-byte signature.
    const MAX: usize = 128 - 21 - 5;
    let data = id.strip_prefix('/').unwrap_or(id);
    let digest = hex::encode(Sha256::digest(data.as_bytes()));
    let kept: String = data
        .to_lowercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-') || c.is_ascii_whitespace())
        .collect();
    let mut slug = String::new();
    let mut gap = false;
    for c in kept.trim().chars() {
        if c == '-' || c.is_ascii_whitespace() {
            if !gap {
                slug.push('-');
            }
            gap = true;
        } else {
            slug.push(c);
            gap = false;
        }
    }
    slug.truncate(MAX);
    format!("{slug}-{}", &digest[..4])
}

// ----- translations, listings, plugins, licenses -----------------------------

/// Language packs are installed as Python packages in `jupyterlab_server`;
/// none are supported, so English is the only language.
async fn list_translations() -> Json<Value> {
    Json(json!({
        "data": {"en": {"displayName": "English", "nativeName": "English"}},
        "message": "",
    }))
}

async fn get_translation(Path(locale): Path<String>) -> Json<Value> {
    let message = if locale == "en" || locale == "default" {
        String::new()
    } else {
        format!("Language pack '{locale}' not installed!")
    };
    Json(json!({"data": {}, "message": message}))
}

async fn listings() -> Json<Value> {
    Json(json!({
        "blocked_extensions_uris": [],
        "allowed_extensions_uris": [],
        "blocked_extensions": [],
        "allowed_extensions": [],
    }))
}

async fn plugins() -> Json<Value> {
    Json(json!({"lockRules": [], "allLocked": false}))
}

#[derive(Deserialize, Default)]
struct LicensesQuery {
    format: Option<String>,
    full_text: Option<String>,
}

/// The bundle's `third-party-licenses.json` in the JSON report shape.
/// Markdown and CSV reports are not implemented.
async fn licenses(
    State(s): State<AppState>,
    Query(q): Query<LicensesQuery>,
) -> HttpResult<Json<Value>> {
    crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        if q.format.as_deref().unwrap_or("json") != "json" {
            return Err(HttpError(400, "only format=json is supported".into()));
        }
        let full = matches!(q.full_text.as_deref(), Some("true" | "1"));
        let mut packages = read_json(&lab.static_dir.join("third-party-licenses.json"))
            .and_then(|v| v.get("packages").cloned())
            .unwrap_or_else(|| json!([]));
        if !full {
            if let Some(list) = packages.as_array_mut() {
                for p in list {
                    if let Some(o) = p.as_object_mut() {
                        o.remove("extractedText");
                    }
                }
            }
        }
        let app_pkg = read_json(&lab.static_dir.join("package.json"))
            .and_then(|p| p.get("name").and_then(Value::as_str).map(String::from))
            .unwrap_or_else(|| lab.app_name.clone());
        Ok(Json(json!({"bundles": {app_pkg: {"packages": packages}}})))
    })
    .await
}

// ----- extension manager ----------------------------------------------------

#[derive(Deserialize, Default)]
struct ExtensionsQuery {
    /// Present (even empty) for a search, absent for the installed list.
    query: Option<String>,
    per_page: Option<String>,
}

/// The read-only extension manager's listing, as `jupyterlab`'s
/// `ExtensionHandler` with `ReadOnlyExtensionManager` answers it: the
/// installed prebuilt extensions when there is no `query`, and nothing
/// for a search, since there is no package index to search. One page, so
/// the `Link` header's first and last pages are both 1.
async fn list_extensions(
    State(s): State<AppState>,
    Query(q): Query<ExtensionsQuery>,
    uri: axum::extract::OriginalUri,
) -> HttpResult<Response> {
    let search = q.query.is_some();
    let list = crate::routes::blocking(move || {
        let lab = lab_of(&s)?;
        Ok(if search {
            Vec::new()
        } else {
            installed_extensions(lab)
        })
    })
    .await?;
    let per_page = q
        .per_page
        .as_deref()
        .and_then(|p| p.parse::<i64>().ok())
        .unwrap_or(30)
        .min(100);
    let link = |page: u32| format!("<{}?page={page}&per_page={per_page}>", uri.path());
    let links = format!("{}; rel=\"last\", {}; rel=\"first\"", link(1), link(1));
    Ok(([(header::LINK, links)], Json(Value::Array(list))).into_response())
}

/// Each prebuilt extension as `jupyterlab`'s `ExtensionPackage`: the
/// fields `ganymede lab extension list` prints, plus the package
/// metadata the Extension Manager panel shows.
fn installed_extensions(lab: &Lab) -> Vec<Value> {
    let disabled = disabled_extensions(&lab.page_config_file);
    lab.extensions
        .iter()
        .map(|e| {
            let pkg = read_json(&e.dir.join("package.json")).unwrap_or_else(|| json!({}));
            let str_at = |ptr: &str| pkg.pointer(ptr).and_then(Value::as_str).map(String::from);
            // `repository` and `author` may be a string or an object.
            let repository = str_at("/repository/url").or_else(|| str_at("/repository"));
            let homepage = str_at("/homepage")
                .or_else(|| repository.clone())
                .unwrap_or_default();
            let discovery = pkg.pointer("/jupyterlab/discovery");
            let companion = if discovery.and_then(|d| d.get("server")).is_some() {
                Some("server")
            } else if discovery.and_then(|d| d.get("kernel")).is_some() {
                Some("kernel")
            } else {
                None
            };
            let version = semver_version(&e.version);
            json!({
                "name": e.name,
                "description": str_at("/description").unwrap_or_default(),
                "homepage_url": homepage,
                "pkg_type": "prebuilt",
                "allowed": true,
                "approved": false,
                "companion": companion,
                "core": false,
                "enabled": !disabled.contains(&e.name),
                "install": read_json(&e.dir.join("install.json")).unwrap_or_else(|| json!({})),
                "installed": true,
                "installed_version": version,
                "latest_version": version,
                "status": "ok",
                "author": str_at("/author/name").or_else(|| str_at("/author")),
                "license": str_at("/license"),
                "bug_tracker_url": str_at("/bugs/url"),
                "documentation_url": null,
                "package_manager_url": null,
                "repository_url": repository,
            })
        })
        .collect()
}

/// `jupyterlab`'s `get_semver_version`: drops `.devN` and `.postN`, and
/// turns a trailing `aN`, `bN`, or `rcN` into `-alpha.N`, `-beta.N`, or
/// `-rc.N`.
fn semver_version(v: &str) -> String {
    let mut out = String::new();
    for (i, part) in v.split('.').enumerate() {
        let dropped = ["dev", "post"].iter().any(|p| {
            part.strip_prefix(p)
                .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
        });
        if dropped {
            continue;
        }
        if i > 0 {
            out.push('.');
        }
        out.push_str(part);
    }
    let digits = out.len() - out.bytes().rev().take_while(u8::is_ascii_digit).count();
    let (head, n) = out.split_at(digits);
    if n.is_empty() {
        return out;
    }
    for (py, semver) in [("rc", "-rc."), ("a", "-alpha."), ("b", "-beta.")] {
        if let Some(base) = head.strip_suffix(py) {
            return format!("{base}{semver}{n}");
        }
    }
    out
}

/// Install, uninstall, enable, and disable are refused: the extension
/// manager is read-only, and `ganymede lab extension` changes extensions.
/// The body is `jupyterlab`'s `ActionResult`, whose `message` the panel
/// shows.
async fn change_extension() -> Response {
    (
        StatusCode::METHOD_NOT_ALLOWED,
        [(header::ALLOW, "GET")],
        Json(json!({
            "status": "error",
            "message": "The extension manager is read-only; use `ganymede lab extension` to install, remove, enable, or disable extensions.",
            "needs_restart": [],
        })),
    )
        .into_response()
}

// ----- helpers --------------------------------------------------------------

/// `t` as RFC 3339 with `+00:00` for UTC and the fraction only as long as it
/// has to be: none when it is zero, else three, six or nine digits, the
/// fewest that are exact.
fn rfc3339(t: jiff::Timestamp) -> String {
    let nanos = t.as_nanosecond().rem_euclid(1_000_000_000);
    let secs = t.strftime("%Y-%m-%dT%H:%M:%S");
    match nanos {
        0 => format!("{secs}+00:00"),
        n if n % 1_000_000 == 0 => format!("{secs}.{:03}+00:00", n / 1_000_000),
        n if n % 1_000 == 0 => format!("{secs}.{:06}+00:00", n / 1_000),
        n => format!("{secs}.{n:09}+00:00"),
    }
}

fn read_json(p: &FsPath) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(p).ok()?).ok()
}

/// No empty, `.` or `..` segments, and no backslashes.
fn safe_segments(p: &str) -> bool {
    !p.contains('\\') && p.split('/').all(|s| !s.is_empty() && s != "." && s != "..")
}

pub(crate) fn write_atomic(path: &FsPath, bytes: &[u8]) -> HttpResult<()> {
    // The OS path goes to the log only.
    let io = |e: std::io::Error| {
        tracing::warn!("writing {}: {e}", path.display());
        HttpError(500, format!("cannot save: {e}"))
    };
    let dir = path
        .parent()
        .ok_or_else(|| HttpError(500, "no parent directory".into()))?;
    std::fs::create_dir_all(dir).map_err(io)?;
    let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(io)?;
    std::io::Write::write_all(&mut tmp, bytes).map_err(io)?;
    tmp.persist(path).map_err(|e| io(e.error))?;
    Ok(())
}

/// `{root}/{package}/{plugin}.json`, with scoped packages one level
/// deeper. The version comes from the package's `package.json.orig`.
fn schemas_under(root: &FsPath, default_version: &str) -> Vec<(String, PathBuf, String)> {
    let mut pkgs = Vec::new();
    for e in read_dir_sorted(root) {
        let name = file_name(&e);
        if name.starts_with('@') {
            for inner in read_dir_sorted(&e) {
                pkgs.push((format!("{name}/{}", file_name(&inner)), inner));
            }
        } else {
            pkgs.push((name, e));
        }
    }
    let mut out = Vec::new();
    for (pkg, dir) in pkgs {
        let version = read_json(&dir.join("package.json.orig"))
            .and_then(|p| p.get("version").and_then(Value::as_str).map(String::from))
            .unwrap_or_else(|| default_version.to_string());
        for f in read_dir_sorted(&dir) {
            let name = file_name(&f);
            if let Some(plugin) = name.strip_suffix(".json") {
                out.push((format!("{pkg}:{plugin}"), f.clone(), version.clone()));
            }
        }
    }
    out
}

fn read_dir_sorted(dir: &FsPath) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir)
        .map(|r| r.flatten().map(|e| e.path()).collect())
        .unwrap_or_default();
    v.sort();
    v
}

fn file_name(p: &FsPath) -> String {
    p.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// Prebuilt extensions: `{dir}/{name}/package.json` or
/// `{dir}/@scope/{name}/package.json` with a `jupyterlab._build` section.
/// The first directory that has a name wins, as in `jupyterlab_server`.
pub fn find_extensions(dirs: &[PathBuf]) -> Vec<FederatedExtension> {
    let mut out: Vec<FederatedExtension> = Vec::new();
    for root in dirs {
        let mut candidates = Vec::new();
        for e in read_dir_sorted(root) {
            if file_name(&e).starts_with('@') {
                candidates.extend(read_dir_sorted(&e));
            } else {
                candidates.push(e);
            }
        }
        for dir in candidates {
            let Some(pkg) = read_json(&dir.join("package.json")) else {
                continue;
            };
            let Some(name) = pkg.get("name").and_then(Value::as_str) else {
                continue;
            };
            let Some(build) = pkg.pointer("/jupyterlab/_build").and_then(Value::as_object) else {
                continue;
            };
            if out.iter().any(|e| e.name == name) {
                continue;
            }
            out.push(FederatedExtension {
                name: name.to_string(),
                dir,
                build: build.clone(),
                version: pkg
                    .get("version")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                disables: pkg
                    .pointer("/jupyterlab/disabledExtensions")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(Value::as_str)
                            .map(str::to_string)
                            .collect()
                    })
                    .unwrap_or_default(),
            });
        }
    }
    out
}

/// Where `jupyter labextension disable` and `ganymede lab extension
/// disable` record disabled extensions, under a Jupyter config dir.
pub fn page_config_file(config_dir: &FsPath) -> PathBuf {
    config_dir.join("labconfig").join("page_config.json")
}

/// The extensions and plugins `page_config.json` disables, sorted:
/// `disabledExtensions` as JupyterLab 4 writes it, `{"name": true}`, or as
/// a list, as older versions did.
pub fn disabled_extensions(page_config: &FsPath) -> Vec<String> {
    let mut out: Vec<String> = match read_json(page_config)
        .as_ref()
        .and_then(|v| v.get("disabledExtensions"))
    {
        Some(Value::Object(m)) => m
            .iter()
            .filter(|(_, v)| v.as_bool() == Some(true))
            .map(|(k, _)| k.clone())
            .collect(),
        Some(Value::Array(a)) => a
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        _ => Vec::new(),
    };
    out.sort();
    out.dedup();
    out
}

/// The page's `disabledExtensions`, as jupyterlab_server's
/// `get_page_config` builds it: the plugins each enabled extension's
/// `jupyterlab.disabledExtensions` names (jupyterlab-lsp turns off the
/// core language-server plugins it replaces), then `page_config.json` on
/// top, where `true` adds a name and `false` takes one out.
pub fn page_disabled_extensions(
    page_config: &FsPath,
    extensions: &[FederatedExtension],
) -> Vec<String> {
    let config: Vec<(String, bool)> = match read_json(page_config)
        .as_ref()
        .and_then(|v| v.get("disabledExtensions"))
    {
        Some(Value::Object(m)) => m
            .iter()
            .filter_map(|(k, v)| v.as_bool().map(|b| (k.clone(), b)))
            .collect(),
        Some(Value::Array(a)) => a
            .iter()
            .filter_map(Value::as_str)
            .map(|k| (k.to_string(), true))
            .collect(),
        _ => Vec::new(),
    };
    let off = |name: &str| config.iter().any(|(k, b)| k == name && *b);
    let mut out: Vec<String> = extensions
        .iter()
        .filter(|e| !off(&e.name))
        .flat_map(|e| e.disables.iter().cloned())
        .collect();
    for (k, b) in &config {
        if *b {
            out.push(k.clone());
        } else {
            out.retain(|x| x != k);
        }
    }
    out.sort();
    out.dedup();
    out
}

// ----- installed bundles ------------------------------------------------

/// Ganymede's data directory: `$GANYMEDE_DATA_DIR`, else `ganymede` under
/// the platform's local data dir (`$XDG_DATA_HOME` or `~/.local/share` on
/// Linux, `~/Library/Application Support` on macOS, `%LOCALAPPDATA%` on
/// Windows).
pub fn data_dir() -> Option<PathBuf> {
    match std::env::var_os("GANYMEDE_DATA_DIR") {
        Some(d) if !d.is_empty() => Some(PathBuf::from(d)),
        _ => dirs::data_local_dir().map(|d| d.join("ganymede")),
    }
}

/// Where `ganymede lab install` keeps JupyterLab bundles, one directory per
/// version holding `static/`, `schemas/`, `themes/`, and `LICENSE`:
/// `lab` under [`data_dir`].
pub fn installs_dir() -> Option<PathBuf> {
    data_dir().map(|d| d.join("lab"))
}

/// Where `ganymede lab extension install` puts prebuilt extensions, laid
/// out as a Jupyter `share/jupyter/labextensions` directory:
/// `labextensions` under [`data_dir`]. `ganymede serve` always looks here.
pub fn extensions_dir() -> Option<PathBuf> {
    data_dir().map(|d| d.join("labextensions"))
}

/// A JupyterLab bundle installed under [`installs_dir`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Installed {
    pub version: String,
    /// The application directory: `static/`, `schemas/`, `themes/`.
    pub dir: PathBuf,
}

impl Installed {
    pub fn static_dir(&self) -> PathBuf {
        self.dir.join("static")
    }
}

/// Bundles under `root`, newest version first. A directory counts once its
/// `static/index.html` exists; installs are renamed into place whole, and
/// names starting with `.` (unfinished installs) are skipped.
pub fn installed(root: &FsPath) -> Vec<Installed> {
    let mut out: Vec<Installed> = read_dir_sorted(root)
        .into_iter()
        .filter(|d| !file_name(d).starts_with('.') && d.join("static/index.html").is_file())
        .map(|dir| Installed {
            version: file_name(&dir),
            dir,
        })
        .collect();
    out.sort_by(|a, b| compare_versions(&b.version, &a.version));
    out
}

/// Orders versions such as `4.6.4`, `4.10.0`, and `4.7.0a2`: numeric
/// components compare as numbers, and a pre-release sorts before the
/// release it leads up to.
pub fn compare_versions(a: &str, b: &str) -> std::cmp::Ordering {
    fn key(v: &str) -> (Vec<u64>, bool, &str) {
        let split = v
            .find(|c: char| !(c.is_ascii_digit() || c == '.'))
            .unwrap_or(v.len());
        let (nums, pre) = v.split_at(split);
        let nums = nums
            .split('.')
            .filter(|p| !p.is_empty())
            .map(|p| p.parse().unwrap_or(0))
            .collect();
        (nums, pre.is_empty(), pre)
    }
    key(a).cmp(&key(b))
}

/// Renders the packaged `index.html`, which is a Jinja template, with the
/// handful of constructs it uses: `{# #}` comments, `{% set %}`,
/// `{% block %}`, `{% if custom_css %}`, and `{{ }}` for the page config,
/// `base_url`, and `page_config.fullStaticUrl`.
pub fn render_template(template: &str, config: &Value, base_url: &str) -> String {
    let mut out = String::with_capacity(template.len() + 4096);
    let mut rest = template;
    // Depth of `{% if %}` blocks being skipped; `custom_css` is never set.
    let mut skipping = 0usize;
    while let Some(start) = rest.find('{') {
        let (before, tail) = rest.split_at(start);
        if skipping == 0 {
            out.push_str(before);
        }
        let close = match tail.get(..2) {
            Some("{#") => "#}",
            Some("{%") => "%}",
            Some("{{") => "}}",
            _ => {
                if skipping == 0 {
                    out.push('{');
                }
                rest = &tail[1..];
                continue;
            }
        };
        let Some(end) = tail.find(close) else {
            out.push_str(tail);
            return out;
        };
        let inner = tail[2..end].trim();
        rest = &tail[end + 2..];
        match &tail[..2] {
            "{%" => {
                let word = inner.split_whitespace().next().unwrap_or("");
                match word {
                    "if" => skipping += 1,
                    "endif" => skipping = skipping.saturating_sub(1),
                    _ => {}
                }
            }
            "{{" if skipping == 0 => {
                let expr: String = inner.split_whitespace().collect();
                match expr.as_str() {
                    "page_config_full|tojson" | "page_config|tojson" => {
                        out.push_str(&script_safe_json(config))
                    }
                    "base_url|escape" | "base_url" => out.push_str(&html_escape(base_url)),
                    _ => {
                        let key = expr
                            .strip_prefix("page_config.")
                            .or_else(|| expr.strip_prefix("page_config_full."));
                        match key.and_then(|k| config.get(k)).and_then(Value::as_str) {
                            Some(v) => out.push_str(v),
                            None => tracing::warn!("index.html: unknown expression {expr}"),
                        }
                    }
                }
            }
            _ => {}
        }
    }
    if skipping == 0 {
        out.push_str(rest);
    }
    out
}

/// JSON safe inside `<script>`, as Jinja's `tojson` makes it.
fn script_safe_json(v: &Value) -> String {
    serde_json::to_string(v)
        .unwrap()
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('&', "\\u0026")
        .replace('\'', "\\u0027")
}

pub(crate) fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&#34;")
        .replace('\'', "&#39;")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A settings file's times, as chrono's `to_rfc3339` wrote them before
    /// the port to jiff.
    #[test]
    fn times_use_the_shortest_exact_fraction() {
        // 2026-01-02T03:04:05Z
        let at = |nanos: i32| jiff::Timestamp::new(1_767_323_045, nanos).unwrap();
        for (nanos, want) in [
            (0, "2026-01-02T03:04:05+00:00"),
            (123_000_000, "2026-01-02T03:04:05.123+00:00"),
            (1_000_000, "2026-01-02T03:04:05.001+00:00"),
            (123_456_000, "2026-01-02T03:04:05.123456+00:00"),
            (1_000, "2026-01-02T03:04:05.000001+00:00"),
            (123_456_789, "2026-01-02T03:04:05.123456789+00:00"),
            (100, "2026-01-02T03:04:05.000000100+00:00"),
            (999_999_999, "2026-01-02T03:04:05.999999999+00:00"),
        ] {
            assert_eq!(rfc3339(at(nanos)), want, "nanos {nanos}");
        }
        // Before 1970 the fraction still counts forward from the second.
        let before = jiff::Timestamp::try_from(
            std::time::UNIX_EPOCH - std::time::Duration::from_millis(1500),
        )
        .unwrap();
        assert_eq!(rfc3339(before), "1969-12-31T23:59:58.500+00:00");
    }

    /// Slugs as `jupyterlab_server` 2.28's `slugify` makes them (#492).
    #[test]
    fn workspace_slugs_match_jupyterlab_server() {
        assert_eq!(workspace_slug("default"), "default-37a8");
        assert_eq!(workspace_slug("a/b"), "ab-c14c");
        assert_eq!(workspace_slug("a:b"), "ab-6783");
        assert_eq!(workspace_slug("My  Space -- 2"), "my-space-2-a73d");
        assert_eq!(workspace_slug("/lead"), "lead-e345");
        assert_eq!(
            workspace_slug(&"x".repeat(300)),
            format!("{}-0d4e", "x".repeat(102))
        );
    }

    #[test]
    fn semver_versions_as_jupyterlab_converts_them() {
        for (py, semver) in [
            ("1.2.3", "1.2.3"),
            ("1.2.3.post1", "1.2.3"),
            ("1.2.3.dev4", "1.2.3"),
            ("1.2.3a1", "1.2.3-alpha.1"),
            ("1.2.3b2", "1.2.3-beta.2"),
            ("1.2.3rc10", "1.2.3-rc.10"),
            ("1.2.3rc1.dev0", "1.2.3-rc.1"),
            ("1.2.3-beta.1", "1.2.3-beta.1"),
        ] {
            assert_eq!(semver_version(py), semver, "{py}");
        }
    }

    #[test]
    fn extensions_disable_the_plugins_they_replace() {
        let dir = tempfile::tempdir().unwrap();
        let f = page_config_file(dir.path());
        let ext = |name: &str, disables: &[&str]| FederatedExtension {
            name: name.into(),
            dir: dir.path().into(),
            build: Map::new(),
            version: "1.0.0".into(),
            disables: disables.iter().map(|s| s.to_string()).collect(),
        };
        let exts = [
            ext(
                "@jupyter-lsp/jupyterlab-lsp",
                &["core:lsp", "core:completer"],
            ),
            ext("other", &["core:x"]),
        ];
        assert_eq!(
            page_disabled_extensions(&f, &exts),
            ["core:completer", "core:lsp", "core:x"]
        );
        // `false` re-enables a plugin; a disabled extension disables nothing.
        std::fs::create_dir_all(f.parent().unwrap()).unwrap();
        std::fs::write(
            &f,
            r#"{"disabledExtensions": {"core:completer": false, "other": true, "mine": true}}"#,
        )
        .unwrap();
        assert_eq!(
            page_disabled_extensions(&f, &exts),
            ["core:lsp", "mine", "other"]
        );
    }

    #[test]
    fn reads_disabled_extensions_in_both_shapes() {
        let dir = tempfile::tempdir().unwrap();
        let f = page_config_file(dir.path());
        assert!(disabled_extensions(&f).is_empty());
        std::fs::create_dir_all(f.parent().unwrap()).unwrap();
        std::fs::write(
            &f,
            r#"{"disabledExtensions": {"b": true, "a:plugin": true, "c": false}}"#,
        )
        .unwrap();
        assert_eq!(disabled_extensions(&f), ["a:plugin", "b"]);
        std::fs::write(&f, r#"{"disabledExtensions": ["x", "x", "w"]}"#).unwrap();
        assert_eq!(disabled_extensions(&f), ["w", "x"]);
    }

    #[test]
    fn renders_the_packaged_template_constructs() {
        let t = "<head>{# note #} {% set x = y.copy() %}<script id=\"jupyter-config-data\">{{ page_config_full | tojson }}</script>{% block favicon %}<link href=\"{{ base_url | escape }}static/f.ico\">{% endblock %} {% if custom_css %}<link href=\"{{ base_url }}custom.css\">{% endif %}<script src=\"{{page_config.fullStaticUrl}}/main.js\"></script>{}</head>";
        let html = render_template(
            t,
            &json!({"fullStaticUrl": "/b/static/lab", "x": "</script>"}),
            "/b/",
        );
        assert_eq!(
            html,
            "<head> <script id=\"jupyter-config-data\">{\"fullStaticUrl\":\"/b/static/lab\",\"x\":\"\\u003c/script\\u003e\"}</script><link href=\"/b/static/f.ico\"> <script src=\"/b/static/lab/main.js\"></script>{}</head>"
        );
    }

    #[test]
    fn orders_versions_numerically_with_prereleases_first() {
        let mut v = vec!["4.7.0a2", "4.10.0", "4.6.4", "4.7.0", "4.7.0rc1", "4.6.10"];
        v.sort_by(|a, b| compare_versions(a, b));
        assert_eq!(
            v,
            ["4.6.4", "4.6.10", "4.7.0a2", "4.7.0rc1", "4.7.0", "4.10.0"]
        );
    }

    #[test]
    fn lists_complete_installs_newest_first() {
        let root = tempfile::tempdir().unwrap();
        for v in ["4.6.4", "4.10.0", ".4.11.0.partial", "4.9.0"] {
            let s = root.path().join(v).join("static");
            std::fs::create_dir_all(&s).unwrap();
            if v != "4.9.0" {
                std::fs::write(s.join("index.html"), "").unwrap();
            }
        }
        let found: Vec<String> = installed(root.path())
            .into_iter()
            .map(|i| i.version)
            .collect();
        assert_eq!(found, ["4.10.0", "4.6.4"]);
        assert!(installed(&root.path().join("missing")).is_empty());
    }

    #[test]
    fn rejects_unsafe_settings_ids() {
        assert!(safe_segments("@jupyterlab/apputils-extension"));
        assert!(!safe_segments("@jupyterlab/../../etc"));
        assert!(!safe_segments("a//b"));
    }

    #[test]
    fn multi_root_page_config_omits_single_root_lsp_uris() {
        let tmp = tempfile::tempdir().unwrap();
        let static_dir = tmp.path().join("static");
        let cfg_dir = tmp.path().join("cfg");
        let root_dir = tmp.path().join("root");
        std::fs::create_dir_all(&static_dir).unwrap();
        std::fs::create_dir_all(&cfg_dir).unwrap();
        std::fs::create_dir_all(&root_dir).unwrap();
        std::fs::write(
            static_dir.join("index.html"),
            r#"<script id="jupyter-config-data">{{ page_config_full | tojson }}</script>"#,
        )
        .unwrap();
        std::fs::write(
            static_dir.join("package.json"),
            r#"{"name":"lab","version":"4.4.0","jupyterlab":{"name":"JupyterLab"}}"#,
        )
        .unwrap();

        let single = Lab::detect(&static_dir, &[], &cfg_dir, &root_dir).unwrap();
        let single_cfg = single.page_config("/", None, "", "default", true);
        assert_eq!(
            single_cfg["serverRoot"],
            root_dir.to_string_lossy().as_ref()
        );
        assert!(single_cfg.get("rootUri").is_some());
        assert!(single_cfg.get("virtualDocumentsUri").is_some());

        let multi = Lab::detect_multi_root(&static_dir, &[], &cfg_dir).unwrap();
        let multi_cfg = multi.page_config("/", None, "", "default", true);
        assert_eq!(multi_cfg["serverRoot"], "");
        assert!(multi_cfg.get("rootUri").is_none());
        assert!(multi_cfg.get("virtualDocumentsUri").is_none());
    }
}
