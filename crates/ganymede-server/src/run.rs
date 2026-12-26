//! `POST /api/notebooks/run` (#652): the run contract over HTTP, beside
//! `ganymede execute -p --results` (#650) and the host API's
//! `notebooks.run` (`docs/host-api.md`). A Ganymede extension;
//! jupyter_server has no such route.
//!
//! ```text
//! {"path": "reports/daily.ipynb", "params": {"day": "2026-11-10"}, "timeout": 600}
//! ```
//!
//! Runs the notebook top to bottom in a fresh kernel from its own
//! kernelspec, with `params` in `GANYMEDE_PARAMS` (`{}` without), and
//! answers when it ends with what one line of `--results` holds:
//!
//! ```text
//! {"path": "...", "status": "ok" | "error", "results": {name: value}, "error"?: "..."}
//! ```
//!
//! With `"expect": {"tolerance"?, "results": {name: expected}}` (the file
//! `ganymede execute --expect` reads, #1161) the answer also holds
//! `"checks"`: each listed result's expected and actual value and whether it
//! matched, and `"passed"`. A failed check does not change `status`, which
//! says whether the run ended; callers read `checks.passed`. A bad `expect`
//! is a `400`, before a kernel starts.
//!
//! The notebook is read from its room when one is open, so unsaved edits
//! run, and neither the notebook nor its room is written. `"save":
//! "copy"` (#658) keeps the executed notebook under [`RUNS_DIR`] and adds
//! its path to the answer as `copy`. The run's
//! kernel is listed in `/api/kernels` while it runs and shut down when the
//! run ends, times out, or the client goes away. `400` for a bad request
//! (an uninstalled kernelspec among them) and `404` for a notebook that
//! can't be read are answered before a
//! kernel starts; once one has, a failure is `200` with `status: "error"`
//! and the results the cells published before it.

use crate::routes::{HttpError, LenientJson};
use crate::AppState;
use axum::extract::State;
use axum::Json;
use ganymede_api::KernelManager;
use ganymede_contents::{ContentType, GetOptions};
use ganymede_exec::{Event, Options};
use ganymede_nbformat::{
    check_results, named_results_of, params_env, parse_expect, Cell, Expectation, PARAMS_ENV,
};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::BTreeSet;
use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::sync::Notify;

/// The longest run, and the run's limit when the request names none.
const MAX_RUN: Duration = Duration::from_secs(3600);

/// Where `save: "copy"` writes runs, under the root: `runs/<notebook's
/// path without .ipynb>/<UTC start time>.ipynb`.
pub const RUNS_DIR: &str = "runs";

#[derive(Deserialize, Default)]
pub struct RunBody {
    path: Option<String>,
    params: Option<Value>,
    /// Seconds for the whole run.
    timeout: Option<f64>,
    /// `false` (the default) writes nothing; `"copy"` writes the executed
    /// notebook under [`RUNS_DIR`] and answers its path as `copy`.
    save: Option<Value>,
    /// Expected results to check the run's results against (#1161):
    /// `{ "tolerance"?, "results" }`, as `ganymede execute --expect`.
    /// `null` is none.
    expect: Option<Value>,
    /// The caller's name for this run, so `DELETE /api/notebooks/run/{id}`
    /// can stop it. `null` is none.
    id: Option<String>,
}

fn bad(msg: impl Into<String>) -> HttpError {
    HttpError(400, msg.into())
}

/// Shuts the run's kernel down when dropped: when the run ends, and when
/// the client goes away and the handler's future is dropped mid-run.
struct KernelGuard {
    kernels: Arc<KernelManager>,
    id: String,
}

impl Drop for KernelGuard {
    fn drop(&mut self) {
        let (kernels, id) = (self.kernels.clone(), std::mem::take(&mut self.id));
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            if id.is_empty() {
                return;
            }
            rt.spawn(async move {
                let _ = kernels.shutdown(&id).await;
            });
        }
    }
}

pub async fn run(
    State(state): State<AppState>,
    user: Option<axum::Extension<crate::auth::TailnetUser>>,
    LenientJson(body): LenientJson<RunBody>,
) -> Result<Json<Value>, HttpError> {
    let request = RunRequest::parse(body).map_err(bad)?;
    let run_by = user.map(|axum::Extension(u)| u.0);
    run_notebook_as(&state, &request, Vec::new(), run_by)
        .await
        .map(Json)
        .map_err(|e| HttpError(e.status, e.message))
}

/// A run, checked: what `POST /api/notebooks/run` and the host API's
/// `notebooks.run` both take.
pub struct RunRequest {
    pub path: String,
    pub params: Map<String, Value>,
    pub limit: Duration,
    /// Write the executed notebook as a copy (`save: "copy"`).
    pub save_copy: bool,
    /// Expected results (`expect`); the answer then holds `checks`.
    pub expect: Option<Expectation>,
    /// The caller's name for the run (`id`), which
    /// `DELETE /api/notebooks/run/{id}` stops it by.
    pub id: Option<String>,
}

impl RunRequest {
    /// `{ path, params?, timeout?, save?, expect? }`, with the HTTP body's checks.
    pub fn parse(body: RunBody) -> Result<RunRequest, String> {
        let path = body
            .path
            .map(|p| ganymede_contents::normalize_api_path(&p))
            .filter(|p| !p.is_empty())
            .ok_or("path is required")?;
        let params = match body.params {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(m)) => m,
            Some(other) => return Err(format!("params must be a JSON object, got {other}")),
        };
        let limit = match body.timeout {
            None => MAX_RUN,
            // Clamped first: `from_secs_f64` panics past `Duration::MAX`.
            Some(t) if t.is_finite() && t > 0.0 => {
                Duration::from_secs_f64(t.min(MAX_RUN.as_secs_f64()))
            }
            Some(t) => {
                return Err(format!(
                    "timeout must be a positive number of seconds, got {t}"
                ))
            }
        };
        let save_copy = match body.save {
            None | Some(Value::Bool(false)) | Some(Value::Null) => false,
            Some(Value::String(s)) if s == "copy" => true,
            Some(other) => return Err(format!("save must be false or \"copy\", got {other}")),
        };
        let expect = match body.expect {
            None | Some(Value::Null) => None,
            Some(v) => Some(parse_expect(&v).map_err(|e| format!("expect: {e}"))?),
        };
        let id = match body.id {
            None => None,
            Some(id) if valid_run_id(&id) => Some(id),
            Some(id) => {
                return Err(format!(
                    "id must be 1 to {MAX_RUN_ID} letters, digits, '-' or '_', got {id:?}"
                ))
            }
        };
        Ok(RunRequest {
            path,
            params,
            limit,
            save_copy,
            expect,
            id,
        })
    }

    /// The same checks on a JSON value, as the host API gets it.
    pub fn from_value(v: Value) -> Result<RunRequest, String> {
        let body: RunBody =
            serde_json::from_value(v).map_err(|e| format!("bad notebooks.run params: {e}"))?;
        Self::parse(body)
    }
}

/// The longest run `id`: a UUID fits.
const MAX_RUN_ID: usize = 64;

fn valid_run_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_RUN_ID
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Runs going that named an `id`, each with what stops it. Stop in a
/// browser aborts the request, but the connection can stay open (seen in
/// WebKit), so the server never sees the client go and the run's kernel
/// stays. Shared by every server in the process: ids are the callers'
/// random names, and a second run with an id in use is refused.
static RUNNING: LazyLock<Mutex<HashMap<String, Arc<Notify>>>> = LazyLock::new(Default::default);

/// A run's place in [`RUNNING`], left when the run ends or is dropped.
struct Running(String);

impl Running {
    fn enter(id: &str) -> Option<(Running, Arc<Notify>)> {
        let mut map = RUNNING.lock().unwrap_or_else(|e| e.into_inner());
        if map.contains_key(id) {
            return None;
        }
        let stop = Arc::new(Notify::new());
        map.insert(id.to_string(), stop.clone());
        Some((Running(id.to_string()), stop))
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        RUNNING
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
    }
}

/// `DELETE /api/notebooks/run/{id}`: stop the run whose request
/// named `id`. Its kernel is shut down and its request answered
/// `status: "error"`, "the run was stopped". `204`; `404` when no run by
/// that id is going.
pub async fn stop(axum::extract::Path(id): axum::extract::Path<String>) -> axum::http::StatusCode {
    let stop = RUNNING
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&id)
        .cloned();
    match stop {
        // A permit: a stop before the run waits for one still counts.
        Some(stop) => {
            stop.notify_one();
            axum::http::StatusCode::NO_CONTENT
        }
        None => axum::http::StatusCode::NOT_FOUND,
    }
}

/// Why a run didn't start: an HTTP status and a message.
#[derive(Debug)]
pub struct RunError {
    pub status: u16,
    pub message: String,
}

/// The launch variable naming the notebook a run's kernel runs, by its
/// file id, so a rename during the run keeps its grant. The host API
/// answers that kernel as the notebook's, with its grant (#745): a run
/// has no session to find it by.
pub const NOTEBOOK_ENV: &str = "GANYMEDE_HOST_NOTEBOOK";

/// Run `request` in a fresh kernel, with `env` added to the kernel's
/// launch variables beside `GANYMEDE_PARAMS` and `GANYMEDE_HOST_NOTEBOOK`,
/// and answer with what one line of `--results` holds. An error is a run
/// that never started.
pub async fn run_notebook(
    state: &AppState,
    request: &RunRequest,
    env: Vec<(String, String)>,
) -> Result<Value, RunError> {
    run_notebook_as(state, request, env, None).await
}

async fn run_notebook_as(
    state: &AppState,
    request: &RunRequest,
    mut env: Vec<(String, String)>,
    run_by: Option<String>,
) -> Result<Value, RunError> {
    let path = &request.path;
    let mut work = state.restart.work.begin(None).ok_or_else(|| RunError {
        status: 503,
        message: crate::execute::RESTARTING.into(),
    })?;
    let (_running, stop) = match &request.id {
        Some(id) => match Running::enter(id) {
            Some((running, stop)) => (Some(running), Some(stop)),
            None => {
                return Err(RunError {
                    status: 409,
                    message: format!("a run named {id:?} is already going"),
                })
            }
        },
        None => (None, None),
    };
    let _run_guard = state
        .collab
        .mount_of(path)
        .map(|m| state.mounts.track_run(&m));
    let params = params_env(&request.params).map_err(|e| RunError {
        status: 400,
        message: e,
    })?;
    let limit = request.limit;
    let started = jiff::Timestamp::now();
    let not_found = || RunError {
        status: 404,
        message: format!("cannot read {path} as a notebook"),
    };
    let mut nb = crate::mcp::notebook_for_search(state, path)
        .await
        .ok_or_else(not_found)?;
    // In multi-root mode, fail fast before starting a kernel when `save: "copy"`
    // targets a read-only mount (which cannot accept `<mount>/runs/...`).
    if request.save_copy {
        if let Some(mount) = state.collab.mount_of(path) {
            match state.contents.get(&mount, GetOptions::default()).await {
                Ok(model) if !model.writable => {
                    return Err(RunError {
                        status: 403,
                        message: format!("mount {mount:?} is read-only; cannot save run copy"),
                    });
                }
                _ => {}
            }
        }
    }
    // Only a notebook that exists gets a file id (#574), so a bad path
    // leaves no id behind.
    let options = GetOptions {
        content: false,
        type_hint: Some(ContentType::Notebook),
        ..Default::default()
    };
    let (id, _) = state
        .collab
        .index_existing(&state.contents, path, options)
        .await
        .map_err(|e| match e {
            ganymede_contents::Error::NotFound(_) => not_found(),
            e => RunError {
                status: 500,
                message: e.to_string(),
            },
        })?;
    env.insert(0, (PARAMS_ENV.to_string(), params));
    env.insert(1, (NOTEBOOK_ENV.to_string(), id));
    let kernel_name = nb
        .metadata
        .get("kernelspec")
        .and_then(|k| k.get("name"))
        .and_then(Value::as_str)
        .filter(|n| !n.is_empty())
        .map(str::to_string)
        .ok_or_else(|| RunError {
            status: 400,
            message: format!("{path} has no metadata.kernelspec.name"),
        })?;

    let name = path.rsplit('/').next().unwrap_or(path).to_string();
    let model = state
        .kernels
        .start_with_env(
            Some(&kernel_name),
            Some(path),
            Some(state.kernels.session_name(path, &name)),
            env,
        )
        .await
        .map_err(|e| match e.status {
            // A kernelspec that isn't installed: the request's fault, and a
            // 404 would read as a missing notebook.
            404 => RunError {
                status: 400,
                message: format!("{path} needs the kernel {kernel_name}, which isn't installed"),
            },
            status => RunError {
                status,
                message: e.message,
            },
        })?;
    work.set_kernel(&model.id);
    let mut guard = KernelGuard {
        kernels: state.kernels.clone(),
        id: model.id.clone(),
    };

    let opts = Options {
        // As `ganymede execute`: a cell that asks for input fails.
        allow_stdin: false,
        // The run names the source each cell ran, as a room run does.
        record_source_hash: true,
        ..Default::default()
    };
    // Cells this run started: only their outputs are its results. A cell
    // after a failure keeps what an earlier run saved.
    let mut ran = BTreeSet::new();
    let run = tokio::time::timeout(limit, async {
        let kernel = state.kernels.wait_started(&model.id).await;
        if let Err(e) = kernel {
            // `e` says which kernel and, when its boot failed, why.
            return Err(format!("{kernel_name}: {}", e.message));
        }
        let kernel = state.kernels.get(&model.id).map_err(|e| e.message)?;
        let session = kernel.session();
        struct RunHandler<'a> {
            ran: &'a mut BTreeSet<usize>,
            kernel: Arc<ganymede_api::RunningKernel>,
            notebook: String,
            run_by: Option<String>,
            current_cell_id: Option<String>,
            msg_id: Option<String>,
        }
        impl ganymede_exec::NotebookHandler for RunHandler<'_> {
            fn on_event(&mut self, e: Event<'_>) {
                if let Event::CellStarted { index, cell } = e {
                    self.ran.insert(index);
                    self.current_cell_id = cell.id.clone();
                }
            }

            fn on_request(&mut self, _index: usize, msg_id: &str) {
                self.msg_id = Some(msg_id.to_string());
                self.kernel.record_execution_start(
                    msg_id,
                    Some(self.notebook.clone()),
                    self.current_cell_id.clone(),
                    self.run_by.clone(),
                );
            }

            fn on_reply(
                &mut self,
                _index: usize,
                msg_id: &str,
                reply: &ganymede_kernel_host::protocol::Message,
            ) {
                self.kernel
                    .finish_execution(msg_id, ganymede_api::executions::status_from_reply(reply));
            }
        }
        let mut handler = RunHandler {
            ran: &mut ran,
            kernel: kernel.clone(),
            notebook: path.to_string(),
            run_by,
            current_cell_id: None,
            msg_id: None,
        };
        let res = ganymede_exec::execute_notebook_with(&session, &mut nb, &opts, &mut handler)
            .await
            .map(|_| ())
            .map_err(|e| e.to_string());
        if res.is_err() {
            if let Some(msg_id) = handler.msg_id.as_deref() {
                kernel.finish_execution(msg_id, ganymede_api::ExecutionStatus::Error);
            }
        }
        res
    });
    let stopped = async {
        match &stop {
            Some(stop) => stop.notified().await,
            None => std::future::pending().await,
        }
    };
    let outcome = tokio::select! {
        done = run => done.unwrap_or_else(|_| {
            Err(format!(
                "the run didn't finish in {} seconds",
                limit.as_secs_f64()
            ))
        }),
        () = stopped => Err("the run was stopped".to_string()),
    };

    // Shut the kernel down before answering, so a caller that counts
    // kernels, or waits for a slot, sees it gone. The guard covers a call
    // dropped before this point.
    let _ = state.kernels.shutdown(&guard.id).await;
    guard.id.clear();

    let results = named_results_of(ran.iter().flat_map(|&i| match nb.cells.get(i) {
        Some(Cell::Code(c)) => c.outputs.as_slice(),
        _ => &[],
    }));
    let mut answer = json!({
        "path": path,
        "status": if outcome.is_ok() { "ok" } else { "error" },
        "results": results,
    });
    if let Err(e) = outcome {
        answer["error"] = e.into();
    }
    // Checked against what the run produced, also when it failed: a listed
    // result that never came is a failed check.
    if let Some(expect) = &request.expect {
        answer["checks"] = check_results(&results, expect).json;
    }
    // A failed run is kept too: its copy shows where it stopped. Cells
    // the run never started lose what an older run saved in them —
    // outputs, count, and `ran_source_hash` — so the copy holds only
    // this run's outputs (and results).
    if request.save_copy {
        for (i, cell) in nb.cells.iter_mut().enumerate() {
            if let Cell::Code(c) = cell {
                if !ran.contains(&i) {
                    c.outputs.clear();
                    c.execution_count = None;
                    ganymede_exec::clear_ran_source_hash(c);
                }
            }
        }
        // As `ganymede execute` records them: the copy says what it ran with.
        ganymede_nbformat::record_params(
            &mut nb,
            (!request.params.is_empty()).then_some(&request.params),
        );
        match save_copy(state, path, &nb, started).await {
            Ok(copy) => answer["copy"] = copy.into(),
            Err(e) => {
                answer["status"] = "error".into();
                let before = answer["error"].as_str().map(|b| format!("{b}; "));
                answer["error"] =
                    format!("{}the copy wasn't saved: {e}", before.unwrap_or_default()).into();
            }
        }
    }
    Ok(answer)
}

/// The API path of `path`'s copy for a run started at `started`, `n`
/// for the nth of that second.
fn copy_path(path: &str, started: jiff::Timestamp, n: u32) -> String {
    // A leading dot would hide the copy's folder, and with hidden files
    // off the copy could not be written or read; `.private` becomes
    // `_private`.
    let stem = path
        .strip_suffix(".ipynb")
        .unwrap_or(path)
        .split('/')
        .map(|part| match part.strip_prefix('.') {
            Some(rest) => format!("_{rest}"),
            None => part.to_string(),
        })
        .collect::<Vec<_>>()
        .join("/");
    let stamp = started.strftime("%Y-%m-%dT%H%M%SZ");
    match n {
        0 | 1 => format!("{RUNS_DIR}/{stem}/{stamp}.ipynb"),
        n => format!("{RUNS_DIR}/{stem}/{stamp}-{n}.ipynb"),
    }
}

/// The API path of `path`'s copy for a run started at `started`, `n`
/// for the nth of that second. In multi-root mode (`mount = Some(m)`),
/// writes inside the notebook's own mount (`<mount>/runs/<rel_stem>/<stamp>.ipynb`)
/// because the virtual root `""` is read-only.
fn copy_path_in_mount(path: &str, started: jiff::Timestamp, n: u32, mount: Option<&str>) -> String {
    match mount {
        Some(m) => {
            let rel = ganymede_contents::path_under(path, m)
                .map(ganymede_contents::normalize_api_path)
                .unwrap_or_else(|| path.to_string());
            format!("{m}/{}", copy_path(&rel, started, n))
        }
        None => copy_path(path, started, n),
    }
}

/// Write the executed notebook as `path`'s copy for this run, and return
/// the copy's API path. The source notebook and its room are untouched.
async fn save_copy(
    state: &AppState,
    path: &str,
    nb: &ganymede_nbformat::Notebook,
    started: jiff::Timestamp,
) -> Result<String, String> {
    use ganymede_contents::{ContentType, Format, GetOptions, SaveRequest};
    let mount = state.collab.mount_of(path);
    let first = copy_path_in_mount(path, started, 0, mount.as_deref());
    let dir = first.rsplit_once('/').map(|(d, _)| d).unwrap_or_default();
    let (mut at, sub_dir) = match mount.as_deref() {
        Some(m) => {
            // Do not PUT on the mount root itself (`403 Forbidden`); start
            // creating directories at `<mount>/runs`.
            let rest = dir
                .strip_prefix(m)
                .and_then(|s| s.strip_prefix('/'))
                .unwrap_or_default();
            (m.to_string(), rest)
        }
        None => (String::new(), dir),
    };
    for part in sub_dir.split('/').filter(|p| !p.is_empty()) {
        if !at.is_empty() {
            at.push('/');
        }
        at.push_str(part);
        let request = SaveRequest {
            kind: ContentType::Directory,
            format: None,
            content: None,
            last_modified: None,
            chunk: None,
            if_match: None,
        };
        state
            .contents
            .save(&at, request)
            .await
            .map_err(|e| e.to_string())?;
    }
    let content = serde_json::to_value(nb).map_err(|e| e.to_string())?;
    // One copy at a time, so two runs started in the same second can't
    // both find the same name free.
    static PICKING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _picking = PICKING.lock().await;
    for n in 1..=100 {
        let copy = copy_path_in_mount(path, started, n, mount.as_deref());
        let exists = state
            .contents
            .get(
                &copy,
                GetOptions {
                    content: false,
                    ..Default::default()
                },
            )
            .await
            .is_ok();
        if exists {
            continue;
        }
        let request = SaveRequest {
            kind: ContentType::Notebook,
            format: Some(Format::Json),
            content: Some(content),
            last_modified: None,
            chunk: None,
            if_match: None,
        };
        state
            .contents
            .save(&copy, request)
            .await
            .map_err(|e| e.to_string())?;
        return Ok(copy);
    }
    Err(format!("too many runs of {path} in one second"))
}

#[cfg(test)]
mod tests {
    use super::{copy_path, copy_path_in_mount};

    #[test]
    fn expect_is_checked_when_the_request_is_parsed() {
        use super::RunRequest;
        use serde_json::json;
        let parse = |expect: serde_json::Value| {
            RunRequest::from_value(json!({"path": "a.ipynb", "expect": expect}))
        };
        assert!(parse(json!(null)).unwrap().expect.is_none());
        assert!(parse(json!({"results": {"m": 1}}))
            .unwrap()
            .expect
            .is_some());
        let e = parse(json!({"results": 1})).err().unwrap();
        assert!(e.starts_with("expect: "), "{e}");
        assert!(parse(json!({"result": {}})).is_err());
        // Absent, as before.
        assert!(RunRequest::from_value(json!({"path": "a.ipynb"}))
            .unwrap()
            .expect
            .is_none());
    }

    #[test]
    fn copies_are_named_for_the_notebook_and_the_start() {
        let at: jiff::Timestamp = "2026-11-11T19:30:05.250Z".parse().unwrap();
        assert_eq!(
            copy_path("reports/daily.ipynb", at, 1),
            "runs/reports/daily/2026-11-11T193005Z.ipynb"
        );
        assert_eq!(
            copy_path("reports/daily.ipynb", at, 0),
            copy_path("reports/daily.ipynb", at, 1)
        );
        assert_eq!(
            copy_path("reports/daily.ipynb", at, 2),
            "runs/reports/daily/2026-11-11T193005Z-2.ipynb"
        );
        assert_eq!(
            copy_path("index.ipynb", at, 3),
            "runs/index/2026-11-11T193005Z-3.ipynb"
        );
        assert_eq!(
            copy_path(".private/.nb.ipynb", at, 1),
            "runs/_private/_nb/2026-11-11T193005Z.ipynb"
        );
    }

    #[test]
    fn multi_root_copies_live_inside_the_notebooks_mount() {
        let at: jiff::Timestamp = "2026-11-11T19:30:05.250Z".parse().unwrap();
        assert_eq!(
            copy_path_in_mount("Work/reports/daily.ipynb", at, 1, Some("Work")),
            "Work/runs/reports/daily/2026-11-11T193005Z.ipynb"
        );
        assert_eq!(
            copy_path_in_mount("Work/index.ipynb", at, 2, Some("Work")),
            "Work/runs/index/2026-11-11T193005Z-2.ipynb"
        );
        assert_eq!(
            copy_path_in_mount("reports/daily.ipynb", at, 1, None),
            "runs/reports/daily/2026-11-11T193005Z.ipynb"
        );
    }

    /// Exercises `run_notebook_as`'s `state.mounts.track_run(&m)` call site
    /// (`run.rs`) *after* `start_with_env`, cell execution, and transient kernel
    /// shutdown have all returned, by pausing `save: "copy"` outside `Stamping`.
    /// That guarantees neither `kernels.in_flight.wait_for_mount`, nor
    /// `kernels.shutdown_for_mount`, nor `stamps.drain` can mask
    /// `MountRegistry::remove_mount`'s `self.runs.wait_drained` barrier (#1030).
    #[tokio::test]
    async fn remove_mount_blocks_on_run_notebook_track_run_after_start_with_env() {
        use super::{run_notebook, RunRequest};
        use crate::collab::{Collab, CollabMount};
        use crate::mounts::{LiveMounts, MountRegistry};
        use crate::serve::MultiRootResolver;
        use crate::AppState;
        use ganymede_api::{
            KernelManager, KernelManagerConfig, KernelRootResolver, SessionManager,
            StaticKernelspecs, TransportFactory,
        };
        use ganymede_contents::{
            Checkpoint, ContentType, Contents, ContentsModel, FileIds, FsOptions, GetOptions,
            MountSpec, MultiRootContents, Notary, SaveRequest,
        };
        use ganymede_kernel_host::protocol::ConnectionInfo;
        use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
        use ganymede_kernel_host::{
            attach, in_process_pair, KernelTransport, Kernelspec, LaunchOptions, LaunchedKernel,
            Provisioner,
        };
        use serde_json::json;
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;
        use std::time::Duration;
        use tokio::sync::Notify;

        struct FakeProvisioner;
        #[async_trait::async_trait]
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
        #[async_trait::async_trait]
        impl TransportFactory for FakeTransports {
            async fn connect(
                &self,
                _: &LaunchedKernel,
            ) -> ganymede_kernel_host::Result<KernelTransport> {
                let (host, side) = in_process_pair(64);
                FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
                Ok(host)
            }
        }

        struct SaveGate {
            entered: AtomicBool,
            entered_notify: Notify,
            released: AtomicBool,
            release_notify: Notify,
        }

        impl SaveGate {
            fn new() -> Arc<Self> {
                Arc::new(Self {
                    entered: AtomicBool::new(false),
                    entered_notify: Notify::new(),
                    released: AtomicBool::new(false),
                    release_notify: Notify::new(),
                })
            }

            async fn wait_entered(&self) {
                loop {
                    let notified = self.entered_notify.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    if self.entered.load(Ordering::SeqCst) {
                        return;
                    }
                    notified.await;
                }
            }

            fn release_all(&self) {
                self.released.store(true, Ordering::SeqCst);
                self.release_notify.notify_waiters();
            }
        }

        /// Wraps `Stamping` on the *outside* so pausing on `save` for `prefix`
        /// does not enter `Stamping::save` or hold a `Stamps` write guard.
        struct GatedSaveContents {
            inner: Arc<dyn Contents>,
            prefix: String,
            gate: Arc<SaveGate>,
        }

        #[async_trait::async_trait]
        impl Contents for GatedSaveContents {
            async fn get(
                &self,
                path: &str,
                options: GetOptions,
            ) -> ganymede_contents::Result<ContentsModel> {
                self.inner.get(path, options).await
            }

            async fn save(
                &self,
                path: &str,
                request: SaveRequest,
            ) -> ganymede_contents::Result<ContentsModel> {
                if path.starts_with(&self.prefix) && !self.gate.released.load(Ordering::SeqCst) {
                    self.gate.entered.store(true, Ordering::SeqCst);
                    self.gate.entered_notify.notify_waiters();
                    loop {
                        let notified = self.gate.release_notify.notified();
                        tokio::pin!(notified);
                        notified.as_mut().enable();
                        if self.gate.released.load(Ordering::SeqCst) {
                            break;
                        }
                        notified.await;
                    }
                }
                self.inner.save(path, request).await
            }

            async fn delete(&self, path: &str) -> ganymede_contents::Result<()> {
                self.inner.delete(path).await
            }

            async fn rename(
                &self,
                old_path: &str,
                new_path: &str,
            ) -> ganymede_contents::Result<ContentsModel> {
                self.inner.rename(old_path, new_path).await
            }

            async fn new_untitled(
                &self,
                parent_dir: &str,
                kind: ContentType,
                ext: Option<&str>,
            ) -> ganymede_contents::Result<ContentsModel> {
                self.inner.new_untitled(parent_dir, kind, ext).await
            }

            async fn copy(
                &self,
                from_path: &str,
                to_dir: Option<&str>,
            ) -> ganymede_contents::Result<ContentsModel> {
                self.inner.copy(from_path, to_dir).await
            }

            async fn list_checkpoints(
                &self,
                path: &str,
            ) -> ganymede_contents::Result<Vec<Checkpoint>> {
                self.inner.list_checkpoints(path).await
            }

            async fn create_checkpoint(&self, path: &str) -> ganymede_contents::Result<Checkpoint> {
                self.inner.create_checkpoint(path).await
            }

            async fn restore_checkpoint(
                &self,
                path: &str,
                checkpoint_id: &str,
            ) -> ganymede_contents::Result<()> {
                self.inner.restore_checkpoint(path, checkpoint_id).await
            }

            async fn delete_checkpoint(
                &self,
                path: &str,
                checkpoint_id: &str,
            ) -> ganymede_contents::Result<()> {
                self.inner.delete_checkpoint(path, checkpoint_id).await
            }
        }

        let a = tempfile::tempdir().unwrap();
        let c = tempfile::tempdir().unwrap();
        let cfg_dir = tempfile::tempdir().unwrap();
        let a_canon = a.path().canonicalize().unwrap();
        let c_canon = c.path().canonicalize().unwrap();

        let nb_json = |code: &str| {
            json!({
                "nbformat": 4,
                "nbformat_minor": 5,
                "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake", "language": "fake"}},
                "cells": [{
                    "cell_type": "code",
                    "id": "c1",
                    "source": code,
                    "metadata": {},
                    "outputs": [],
                    "execution_count": null
                }]
            })
            .to_string()
        };
        std::fs::write(a.path().join("a.ipynb"), nb_json("result sibling 1")).unwrap();
        std::fs::write(c.path().join("c.ipynb"), nb_json("result answer 42")).unwrap();

        let fake_spec = Kernelspec {
            name: "fake".into(),
            resource_dir: cfg_dir.path().to_path_buf(),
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
                &[
                    MountSpec {
                        name: "MountA".into(),
                        path: a.path().to_path_buf(),
                        read_only: false,
                    },
                    MountSpec {
                        name: "MountC".into(),
                        path: c.path().to_path_buf(),
                        read_only: false,
                    },
                ],
                FsOptions {
                    notary: Some(Arc::new(Notary::ephemeral().unwrap())),
                    ..Default::default()
                },
            )
            .unwrap(),
        );
        let resolver = Arc::new(MultiRootResolver::new(multi.clone()));
        let kernels = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![fake_spec])),
            Arc::new(FakeProvisioner),
            Arc::new(FakeTransports),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                restart_limit: 0,
                root_resolver: Some(resolver as Arc<dyn KernelRootResolver>),
                ..Default::default()
            },
        ));
        let sessions = Arc::new(SessionManager::new(kernels.clone()));
        let collab = Arc::new(Collab::new_multi(vec![
            CollabMount {
                name: "MountA".into(),
                ids: FileIds::in_memory(),
                root: Some(a_canon),
                configured_root: Some(a.path().to_path_buf()),
            },
            CollabMount {
                name: "MountC".into(),
                ids: FileIds::in_memory(),
                root: Some(c_canon),
                configured_root: Some(c.path().to_path_buf()),
            },
        ]));
        let registry = Arc::new(MountRegistry::new());
        registry.bind_multi_root(LiveMounts {
            multi: multi.clone(),
            collab: collab.clone(),
            sessions: sessions.clone(),
            kernels: kernels.clone(),
            terminals: None,
            info_files: None,
            file_ids: Arc::new(|_| FileIds::in_memory()),
            handle: tokio::runtime::Handle::current(),
        });

        let gate = SaveGate::new();
        let contents: Arc<dyn Contents> = Arc::new(GatedSaveContents {
            inner: collab.stamping(multi.clone()),
            prefix: "MountC/runs".into(),
            gate: gate.clone(),
        });

        let state = AppState {
            sessions,
            kernels: kernels.clone(),
            contents,
            token: None,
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
            config_dir: cfg_dir.path().to_path_buf(),
            lab: None,
            static_dir: None,
            static_headers: Arc::new([]),
            frame_ancestors: crate::frame_ancestors_directive("'self'").unwrap(),
            collab,
            write_observer: Default::default(),
            terminals: None,
            lsp: None,
            mcp: None,
            metrics: Default::default(),
            host: Default::default(),
            machines: Default::default(),
            mounts: registry.clone(),
            registered: None,
            update: Default::default(),
            conns: Default::default(),
            restart: Default::default(),
        };

        // Keep an unrelated sibling kernel on MountA running throughout.
        let kernel_a = state
            .kernels
            .start(Some("fake"), Some("MountA/a.ipynb"))
            .await
            .unwrap();
        state.kernels.wait_started(&kernel_a.id).await.unwrap();

        // Start a real `run_notebook` (`save: "copy"`) on MountC/c.ipynb.
        let run_state = state.clone();
        let req = RunRequest::from_value(json!({
            "path": "MountC/c.ipynb",
            "save": "copy"
        }))
        .unwrap();
        let run_task =
            tokio::spawn(async move { run_notebook(&run_state, &req, Vec::new()).await });

        // Wait until `start_with_env`, cell execution, and transient kernel
        // shutdown have ALL finished and `save_copy` pauses before `Stamping`.
        tokio::time::timeout(Duration::from_secs(5), gate.wait_entered())
            .await
            .expect("run_notebook did not reach save_copy after kernel execution");

        // Confirm zero MountC kernels remain (neither in-flight nor running),
        // so `kernels.shutdown_for_mount` cannot block `remove_mount`.
        let running = state.kernels.list();
        assert_eq!(
            running.len(),
            1,
            "expected only MountA sibling kernel once run_notebook shut down its transient kernel"
        );
        assert_eq!(running[0].id, kernel_a.id);

        // `remove_mount("MountC")` MUST block strictly on `self.runs.wait_drained`
        // via `_run_guard` acquired in `run_notebook_as`.
        let reg_c = registry.clone();
        let mut remove_c = tokio::spawn(async move { reg_c.remove_mount("MountC").await });
        assert!(
            tokio::time::timeout(Duration::from_millis(80), &mut remove_c)
                .await
                .is_err(),
            "remove_mount must stay blocked on runs.wait_drained while run_notebook_as holds _run_guard"
        );
        // Verify `remove_mount` already completed Step 1 (hiding MountC) and
        // reached Step 4 (`self.runs.wait_drained`), rather than stalling earlier.
        assert!(
            matches!(
                multi.get("MountC/c.ipynb", GetOptions::default()).await,
                Err(ganymede_contents::Error::NotFound(_))
            ),
            "MountC should already be hidden from public contents while remove_mount waits on runs"
        );

        // Releasing `save_copy` lets `run_notebook_as` finish and drop `_run_guard`,
        // unblocking `remove_mount("MountC")`.
        gate.release_all();
        tokio::time::timeout(Duration::from_secs(5), remove_c)
            .await
            .expect("remove_mount(MountC) did not finish after run_notebook returned")
            .unwrap()
            .unwrap();

        let answer = tokio::time::timeout(Duration::from_secs(5), run_task)
            .await
            .expect("run_notebook did not finish after gate released")
            .unwrap()
            .expect("run_notebook should return an answer after kernel ran");
        assert_eq!(
            answer["results"]["answer"],
            json!(42),
            "cell execution did not complete before save_copy paused: {answer}"
        );
        assert_eq!(answer["status"], "error", "{answer}");
        assert!(
            answer["error"]
                .as_str()
                .is_some_and(|e| e.contains("the copy wasn't saved")),
            "expected save_copy failure once MountC was hidden: {answer}"
        );

        // MountA and its sibling kernel remain intact.
        let mounts: Vec<String> = registry.list().into_iter().map(|m| m.name).collect();
        assert_eq!(mounts, vec!["MountA"]);
        let remaining = state.kernels.list();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].id, kernel_a.id);

        let _ = state.kernels.shutdown(&kernel_a.id).await;
    }
}
