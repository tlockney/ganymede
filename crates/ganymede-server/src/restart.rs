//! Restarting `ganymede serve` in place, keeping its kernels (#1307):
//! `POST /api/server/restart` checks the new program, holds launches and
//! tells [`serve::run_with`](crate::serve::run_with), which stops serving,
//! writes a state file and `exec`s the program again
//! ([`ganymede_kernel_host::handoff`]). The new image reads the file
//! ([`resume_from_env`]) and adopts the kernels and sessions.
//!
//! Unix only, and only for a binary that gives [`InPlace`]: elsewhere the
//! route answers 501.

use crate::routes::LenientJson;
use crate::AppState;
use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::Deserialize;
use serde_json::json;
use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

mod work;
pub(crate) use work::{Running, Work};
#[cfg(all(unix, feature = "subprocess"))]
mod state;
#[cfg(all(unix, feature = "subprocess"))]
pub(crate) use state::{hand_over, Handover};
#[cfg(all(unix, feature = "subprocess"))]
pub use state::{resume_from_env, Resume};

/// The state file's format. A new image reads only its own, so bump it when
/// a change to the file, or to what it holds, would mislead an older or a
/// newer build.
pub const STATE_FORMAT: u32 = 1;

/// The variable that tells a new image it has a state file to read, and
/// holds the nonce the file must carry.
pub const NONCE_ENV: &str = "GANYMEDE_RESTART_NONCE";

/// The hidden subcommand that asks a program whether it can take over:
/// `restart-check --format N --ip=IP --port=PORT (--running-root PATH |
/// --running-mount NAME PATH...) -- ARGS`, the address and root being the
/// running server's.
pub const CHECK_COMMAND: &str = "restart-check";

/// How long the program has to answer the check.
const CHECK_LIMIT: Duration = Duration::from_secs(10);

/// How much of the check's stderr a refusal repeats.
const CHECK_LINES: usize = 10;
const CHECK_BYTES: usize = 2000;

/// What a server serves: its root dir (no name), or its mounts by name,
/// each path canonical. A restart in place keeps it, since sessions, grant
/// owners and kernels' notebooks are API paths under it.
pub type Served = Vec<(Option<String>, PathBuf)>;

/// A variable the server set in its own environment, which a restart in
/// place inherits: what was there before, to put back.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, Deserialize)]
pub struct Replaced {
    pub before: Option<String>,
}

/// What a binary that can be restarted in place gives the server. All are
/// fixed at startup: a client chooses none.
#[derive(Debug, Clone)]
pub struct InPlace {
    /// The program to check and to `exec` ([`program_path`]).
    pub program: PathBuf,
    /// The arguments this process was started with, after the program's
    /// name. They must run `serve`.
    pub args: Vec<OsString>,
    /// Set when the server set the kernels' crash reporting variable.
    pub kernel_env: Option<Replaced>,
}

/// The restart route's side of the server, in [`AppState`]. The default
/// answers 501.
#[derive(Default)]
pub struct Control {
    in_place: Option<Supported>,
    /// A restart is under way.
    under_way: Arc<AtomicBool>,
    /// The server's runs, which a restart waits for no more than it does
    /// for a busy kernel.
    pub(crate) work: Work,
}

struct Supported {
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    program: InPlace,
    /// To `run_with`, which does the restart.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    requests: mpsc::Sender<Request>,
    /// `--ip` and `--port` as configured, for the check.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    listening: (String, u16),
    /// For the check.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    served: Served,
    /// Kept out of what a refusal repeats.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    secrets: Vec<String>,
}

impl Control {
    /// A server that `program` can restart, and the requests to do so. On
    /// a platform without `exec` it is the default, and the receiver never
    /// gets one.
    pub(crate) fn new(
        program: Option<InPlace>,
        listening: (String, u16),
        served: Served,
        secrets: Vec<String>,
    ) -> (Self, mpsc::Receiver<Request>) {
        let (requests, received) = mpsc::channel(1);
        let program = program.filter(|_| cfg!(all(unix, feature = "subprocess")));
        let control = Control {
            in_place: program.map(|program| Supported {
                program,
                requests,
                listening,
                served,
                secrets,
            }),
            under_way: Arc::default(),
            work: Work::default(),
        };
        (control, received)
    }

    /// Whether the route does anything but answer 501.
    pub fn supported(&self) -> bool {
        self.in_place.is_some()
    }

    /// The one restart at a time, or `None` when one is under way.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    fn take(&self) -> Option<Flag> {
        self.under_way
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .ok()
            .map(|_| Flag(self.under_way.clone()))
    }
}

/// Held by the restart under way; dropping it lets another be asked for.
struct Flag(Arc<AtomicBool>);

impl Drop for Flag {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

/// An accepted restart. Dropping it releases the hold on launches.
pub(crate) struct Request {
    /// The ids of the kernels to be kept, and of those that will end, as
    /// the route answered.
    pub kept: usize,
    pub ended: usize,
    _hold: ganymede_api::LaunchHold,
    /// Keeps new runs from starting.
    _work: work::Hold,
    _flag: Flag,
}

#[derive(Debug, Default, Deserialize)]
pub(crate) struct RestartBody {
    /// Restart although some kernels can't be carried over, ending them.
    #[serde(default)]
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    end_kernels: bool,
}

/// A refusal, as `{"message", "reason", "kernels"}`; `reason` and `kernels`
/// are left out when there is nothing to say.
fn refuse(
    status: StatusCode,
    reason: Option<&str>,
    message: String,
    kernels: Option<Vec<String>>,
) -> Response {
    let mut body = json!({"message": message, "reason": reason});
    if let Some(kernels) = kernels {
        body["kernels"] = json!(kernels);
    }
    (status, Json(body)).into_response()
}

fn unsupported() -> Response {
    refuse(
        StatusCode::NOT_IMPLEMENTED,
        None,
        "this server can't restart in place: only `ganymede serve` on Linux and macOS can".into(),
        None,
    )
}

#[cfg(not(all(unix, feature = "subprocess")))]
pub(crate) async fn route(State(_): State<AppState>, _: LenientJson<RestartBody>) -> Response {
    unsupported()
}

/// `POST /api/server/restart`.
#[cfg(all(unix, feature = "subprocess"))]
pub(crate) async fn route(
    State(s): State<AppState>,
    LenientJson(body): LenientJson<RestartBody>,
) -> Response {
    let Some(supported) = &s.restart.in_place else {
        return unsupported();
    };
    let restarting = || {
        refuse(
            StatusCode::CONFLICT,
            Some("restarting"),
            "a restart is already under way".into(),
            None,
        )
    };
    // Each of these is let go by being dropped: on a refusal, and when the
    // client goes away while the program is checked.
    let Some(flag) = s.restart.take() else {
        return restarting();
    };
    let checked = check(
        &supported.program,
        &supported.listening,
        &supported.served,
        &supported.secrets,
    );
    if let Err(why) = checked.await {
        return refuse(StatusCode::UNPROCESSABLE_ENTITY, None, why, None);
    }
    let hold = s.kernels.hold_launches();
    // Held and looked at in one step: a run is in `runs`, or is refused.
    let (work, runs) = s.restart.work.hold();
    let mut busy = s.kernels.busy();
    if !busy.is_empty() || runs.is_some() {
        busy.extend(runs.into_iter().flatten());
        busy.sort();
        busy.dedup();
        return refuse(
            StatusCode::CONFLICT,
            Some("busy"),
            "kernels are busy or starting, or cells are queued or a run is under way; try again \
             once they are done"
                .into(),
            Some(busy),
        );
    }
    // Only its ids are wanted here; the pipes are dropped with it.
    let (kept, ended) = {
        let handed = s.kernels.hand_off();
        let kept: Vec<String> = handed.kernels.iter().map(|k| k.id.clone()).collect();
        (kept, handed.left)
    };
    if !ended.is_empty() && !body.end_kernels {
        return refuse(
            StatusCode::CONFLICT,
            Some("would_end"),
            "some kernels can't be kept across a restart (on a gateway or a kernel provider); \
             pass end_kernels to end them"
                .into(),
            Some(ended),
        );
    }
    let request = Request {
        kept: kept.len(),
        ended: ended.len(),
        _hold: hold,
        _work: work,
        _flag: flag,
    };
    // Full or closed: the server is already stopping.
    if supported.requests.try_send(request).is_err() {
        return restarting();
    }
    (
        StatusCode::ACCEPTED,
        Json(json!({"kept": kept, "ended": ended})),
    )
        .into_response()
}

/// Ask the program whether it can take over from this one: whether it reads
/// this state format, accepts these arguments, and could open its log file
/// and, if it is to listen somewhere else than `listening`, bind that. It
/// leaves nothing changed.
#[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
async fn check(
    program: &InPlace,
    listening: &(String, u16),
    served: &Served,
    secrets: &[String],
) -> Result<(), String> {
    check_within(program, listening, served, secrets, CHECK_LIMIT).await
}

async fn check_within(
    program: &InPlace,
    (ip, port): &(String, u16),
    served: &Served,
    secrets: &[String],
    limit: Duration,
) -> Result<(), String> {
    let shown = program.program.display();
    let mut command = tokio::process::Command::new(&program.program);
    command
        .arg(CHECK_COMMAND)
        .arg("--format")
        .arg(STATE_FORMAT.to_string())
        .arg(format!("--ip={ip}"))
        .arg(format!("--port={port}"));
    for (name, path) in served {
        match name {
            Some(name) => command.arg("--running-mount").arg(name).arg(path),
            None => command.arg("--running-root").arg(path),
        };
    }
    command
        .arg("--")
        .args(&program.args)
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = match tokio::time::timeout(limit, command.output()).await {
        Err(_) => {
            return Err(format!(
                "{shown} did not answer the check within {limit:?}; the server keeps running"
            ))
        }
        Ok(Err(e)) => return Err(format!("could not run {shown}: {e}")),
        Ok(Ok(output)) => output,
    };
    if output.status.success() {
        return Ok(());
    }
    let said = last_lines(&String::from_utf8_lossy(&output.stderr));
    let said = redact(&said, secrets, &program.args);
    Err(format!(
        "{shown} can't take over from this server ({}); it keeps running\n{said}",
        output.status
    ))
}

fn last_lines(text: &str) -> String {
    let lines: Vec<&str> = text.trim_end().lines().collect();
    let mut tail = lines[lines.len().saturating_sub(CHECK_LINES)..].join("\n");
    if tail.len() > CHECK_BYTES {
        let mut cut = tail.len() - CHECK_BYTES;
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        // Whole lines only, so no secret is cut in two and then missed.
        cut += tail[cut..].find('\n').map_or(tail.len() - cut, |n| n + 1);
        tail.drain(..cut);
    }
    tail
}

/// Take tokens out of what the check printed: the ones this server knows,
/// the ones in its arguments, and any line that sets one, such as a config
/// file's line quoted by a parse error.
fn redact(text: &str, secrets: &[String], args: &[OsString]) -> String {
    let mut secrets: Vec<String> = secrets.to_vec();
    let mut args = args.iter().map(|a| a.to_string_lossy());
    while let Some(arg) = args.next() {
        if !(arg.starts_with("--") && arg.contains("token")) {
            continue;
        }
        match arg.split_once('=') {
            Some((_, value)) => secrets.push(value.to_string()),
            None => secrets.extend(args.next().map(|v| v.into_owned())),
        }
    }
    // Longest first, so one that holds another is replaced whole.
    secrets.retain(|s| !s.is_empty());
    secrets.sort_by_key(|s| std::cmp::Reverse(s.len()));
    text.lines()
        .map(|line| {
            if quotes_source(line) || sets_token(line) {
                return "[line withheld]".to_string();
            }
            secrets
                .iter()
                .fold(line.to_string(), |l, s| l.replace(s.as_str(), "[token]"))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// A line of a file as a TOML error quotes it: `3 | key = "value"`.
fn quotes_source(line: &str) -> bool {
    line.trim_start()
        .trim_start_matches(|c: char| c.is_ascii_digit())
        .trim_start()
        .starts_with('|')
}

/// Whether `line` gives a value to something named `…token`.
fn sets_token(line: &str) -> bool {
    let line = line.to_ascii_lowercase();
    line.match_indices("token").any(|(at, word)| {
        line[at + word.len()..]
            .trim_start_matches(['"', '\'', ' '])
            .starts_with(['=', ':'])
    })
}

/// The program a restart runs, fixed at startup: on Linux, the name this
/// process was started by (`argv0`, looked up in `path` when it has no
/// `/`) while it is the running file, so a symlink an update repoints is
/// followed; otherwise, and on other systems, [`std::env::current_exe`].
/// Call it before anything changes `PATH`.
pub fn program_path(argv0: Option<&std::ffi::OsStr>) -> std::io::Result<PathBuf> {
    #[cfg(target_os = "linux")]
    {
        let named = argv0.and_then(|a| {
            program_named(
                a,
                std::env::var_os("PATH").as_deref(),
                "/proc/self/exe".as_ref(),
            )
        });
        if let Some(named) = named {
            return Ok(named);
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = argv0;
    std::env::current_exe()
}

/// `argv0` as an absolute path, if it names the file `running` is.
#[cfg(target_os = "linux")]
fn program_named(
    argv0: &std::ffi::OsStr,
    path: Option<&std::ffi::OsStr>,
    running: &std::path::Path,
) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let named = if argv0.as_bytes().contains(&b'/') {
        PathBuf::from(argv0)
    } else {
        std::env::split_paths(path?)
            .map(|dir| {
                // An empty entry is the current directory.
                let dir = if dir.as_os_str().is_empty() {
                    PathBuf::from(".")
                } else {
                    dir
                };
                dir.join(argv0)
            })
            .find(|p| {
                std::fs::metadata(p)
                    .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
            })?
    };
    let named = std::path::absolute(named).ok()?;
    let file = |p: &std::path::Path| std::fs::metadata(p).ok().map(|m| (m.dev(), m.ino()));
    (file(&named)? == file(running)?).then_some(named)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "linux")]
    #[test]
    fn the_program_is_the_name_it_was_started_by_while_that_is_the_running_file() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let make = |name: &str| {
            let p = d.join(name);
            std::fs::write(&p, name).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
            p
        };
        let running = make("v1");
        let other = make("other");
        let bin = d.join("bin");
        std::fs::create_dir(&bin).unwrap();
        symlink(&running, bin.join("ganymede")).unwrap();
        let link = bin.join("ganymede");
        let path = std::env::join_paths([d.join("none"), bin.clone()]).unwrap();
        let named = |argv0: &std::ffi::OsStr, path| program_named(argv0, path, &running);

        // The symlink stays, so an update that repoints it is followed.
        assert_eq!(named(link.as_os_str(), None), Some(link.clone()));
        assert_eq!(
            named("ganymede".as_ref(), Some(path.as_os_str())),
            Some(link.clone())
        );
        // Another file, none at all, and no PATH.
        assert_eq!(named(other.as_os_str(), None), None);
        assert_eq!(named("ganymede".as_ref(), None), None);
        assert_eq!(named("nothing".as_ref(), Some(path.as_os_str())), None);
        // The first match in PATH decides, even when a later one is right.
        let first = d.join("first");
        std::fs::create_dir(&first).unwrap();
        symlink(&other, first.join("ganymede")).unwrap();
        let path = std::env::join_paths([first, bin]).unwrap();
        assert_eq!(named("ganymede".as_ref(), Some(path.as_os_str())), None);
        // A relative name is made absolute.
        let relative = std::path::Path::new("relative-argv0");
        assert_eq!(named(relative.join("x").as_os_str(), None), None);
    }

    #[test]
    fn a_refusal_repeats_no_token() {
        let secrets = ["server-secret".to_string()];
        let args: Vec<OsString> = [
            "serve",
            "--token",
            "flag-secret",
            "--gateway-token=gw-secret",
        ]
        .into_iter()
        .map(OsString::from)
        .collect();
        let said = "error: server-secret flag-secret gw-secret\n\
                    error: unexpected argument '--token' found\n\
                    3 | token = \"toml-one\"\n\
                    bad mcp_token = 'toml-two'\n\
                    http://h/?token=query-secret\n\
                    \"gateway_token\": \"json-secret\"";
        let out = redact(said, &secrets, &args);
        for secret in [
            "server-secret",
            "flag-secret",
            "gw-secret",
            "toml-",
            "query-",
            "json-",
        ] {
            assert!(!out.contains(secret), "{secret} in {out}");
        }
        assert!(out.contains("unexpected argument '--token' found"), "{out}");
    }

    #[test]
    fn the_tail_of_a_long_stderr_is_bounded_to_whole_lines() {
        let text = (0..40).map(|n| format!("line {n}")).collect::<Vec<_>>();
        let tail = last_lines(&text.join("\n"));
        assert_eq!(tail.lines().count(), CHECK_LINES);
        assert!(tail.ends_with("line 39"));
        let long = format!("{}\nlast", "x".repeat(CHECK_BYTES * 2));
        assert_eq!(last_lines(&long), "last");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_check_reports_a_refusal_a_timeout_and_a_missing_program() {
        let sh = |script: &str| InPlace {
            program: "/bin/sh".into(),
            // `sh restart-check …` reads a file of that name, so the script
            // is one.
            args: vec![script.into()],
            kernel_env: None,
        };
        let missing = InPlace {
            program: "/nonexistent/ganymede".into(),
            args: Vec::new(),
            kernel_env: None,
        };
        let here = ("127.0.0.1".to_string(), 0);
        let root: Served = vec![(None, "/served".into())];
        let why = check(&missing, &here, &root, &[]).await.unwrap_err();
        assert!(why.contains("could not run"), "{why}");

        let dir = tempfile::tempdir().unwrap();
        let script = |body: &str| {
            use std::os::unix::fs::PermissionsExt;
            let p = dir.path().join(format!("p{}", body.len()));
            std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
            InPlace {
                program: p,
                args: sh("x").args,
                kernel_env: None,
            }
        };
        // Where the server listens, and what it serves, go with the
        // question.
        let told = r#"[ "$4 $5 $6 $7" = "--ip=127.0.0.1 --port=0 --running-root /served" ]"#;
        check(&script(told), &here, &root, &[]).await.unwrap();
        let why = check(
            &script("echo no-such-format >&2; exit 1"),
            &here,
            &root,
            &[],
        )
        .await
        .unwrap_err();
        assert!(why.contains("no-such-format"), "{why}");
        let why = check_within(
            &script("sleep 30"),
            &here,
            &root,
            &[],
            Duration::from_millis(200),
        )
        .await
        .unwrap_err();
        assert!(why.contains("did not answer"), "{why}");
    }

    /// An accepted restart holds launches until it is done with, and another
    /// is refused meanwhile; work under way refuses it.
    #[cfg(all(unix, feature = "subprocess"))]
    #[tokio::test]
    async fn an_accepted_restart_holds_launches_and_refuses_a_second() {
        let dir = tempfile::tempdir().unwrap();
        let mut state = testing::Fake::new(dir.path()).state;
        let program = InPlace {
            program: "/bin/true".into(),
            args: Vec::new(),
            kernel_env: None,
        };
        let here = ("127.0.0.1".to_string(), 0);
        let (control, mut requests) = Control::new(Some(program), here, Vec::new(), Vec::new());
        state.restart = Arc::new(control);
        let ask = || {
            let state = state.clone();
            async move {
                let body = LenientJson(RestartBody::default());
                let response = route(State(state), body).await;
                let status = response.status().as_u16();
                let body = axum::body::to_bytes(response.into_body(), 1 << 20)
                    .await
                    .unwrap();
                let body: serde_json::Value = serde_json::from_slice(&body).unwrap();
                (status, body)
            }
        };
        let launch = || async {
            match state.kernels.start(Some("fake"), None).await {
                Ok(kernel) => {
                    state.kernels.shutdown(&kernel.id).await.unwrap();
                    201
                }
                Err(e) => e.status,
            }
        };

        // A run, before it has a kernel and once it has one.
        let mut run = state.restart.work.begin(None).unwrap();
        for kernels in [json!([]), json!(["k"])] {
            let (status, refused) = ask().await;
            assert_eq!((status, &refused["reason"]), (409, &json!("busy")));
            assert_eq!(refused["kernels"], kernels);
            run.set_kernel("k");
        }
        drop(run);
        // The refusals let go of everything.
        assert_ne!(launch().await, 503);
        assert!(state.restart.work.begin(None).is_some());

        assert_eq!(ask().await.0, 202);
        assert_eq!(launch().await, 503, "launches are held");
        assert!(state.restart.work.begin(None).is_none(), "runs are held");
        let (status, refused) = ask().await;
        assert_eq!((status, &refused["reason"]), (409, &json!("restarting")));
        drop(requests.try_recv().unwrap());
        assert_ne!(launch().await, 503);
        assert!(state.restart.work.begin(None).is_some());
    }

    /// A restart asked for while another's program is being checked is
    /// refused without checking again.
    #[cfg(all(unix, feature = "subprocess"))]
    #[tokio::test]
    async fn one_restart_is_decided_at_a_time() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let checks = dir.path().join("checks");
        let program = dir.path().join("program");
        let script = format!("#!/bin/sh\necho >> '{}'\nsleep 1\n", checks.display());
        std::fs::write(&program, script).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        let mut state = testing::Fake::new(dir.path()).state;
        let program = InPlace {
            program,
            args: Vec::new(),
            kernel_env: None,
        };
        let here = ("127.0.0.1".to_string(), 0);
        let (control, _requests) = Control::new(Some(program), here, Vec::new(), Vec::new());
        state.restart = Arc::new(control);
        let ask = || async {
            let body = LenientJson(RestartBody::default());
            route(State(state.clone()), body).await.status().as_u16()
        };
        let (first, second) = tokio::join!(ask(), ask());
        assert_eq!((first, second), (202, 409));
        assert_eq!(std::fs::read_to_string(checks).unwrap().lines().count(), 1);
    }

    /// Every way the server runs a notebook's cells counts as under way,
    /// and is refused while a restart is being decided or done.
    #[tokio::test]
    async fn every_run_is_seen_and_is_refused_while_held() {
        use ganymede_host::Responder;
        let dir = tempfile::tempdir().unwrap();
        let fake = testing::Fake::new(dir.path());
        let state = &fake.state;
        testing::notebook(dir.path(), "nb.ipynb", "sleep 1500");
        let kernel = state.kernels.start(Some("fake"), None).await.unwrap().id;
        state.kernels.wait_started(&kernel).await.unwrap();

        let (hold, runs) = state.restart.work.hold();
        assert_eq!(runs, None);
        let timeout = Duration::from_secs(20);
        let queued = || {
            crate::execute::run_and_wait(
                state,
                "nb.ipynb",
                &kernel,
                vec!["c".into()],
                "test".into(),
                timeout,
                None,
            )
        };
        assert_eq!(
            queued().await.err().as_deref(),
            Some("the server is restarting")
        );
        let body = serde_json::from_value(json!({
            "document_id": "json:notebook:nb.ipynb", "cells": "all",
        }))
        .unwrap();
        let refused = crate::execute::execute(
            State(state.clone()),
            axum::extract::Path(kernel.clone()),
            None,
            LenientJson(body),
        )
        .await;
        assert_eq!(refused.err().map(|e| e.0), Some(503));
        let request = || crate::run::RunRequest::from_value(json!({"path": "nb.ipynb"})).unwrap();
        let refused = crate::run::run_notebook(state, &request(), Vec::new()).await;
        assert_eq!(refused.err().map(|e| e.status), Some(503));
        let host = crate::host::HostApi::new(
            state.clone(),
            &crate::host::HostConfig {
                run: vec![String::new()],
                ..Default::default()
            },
        );
        let caller = ganymede_host::Caller {
            kernel_id: kernel.clone(),
        };
        // A path that is no notebook: without the check here it fails on
        // that instead.
        let refused = host
            .call(&caller, "notebooks.run", json!({"path": "none.ipynb"}))
            .await
            .unwrap_err();
        assert!(
            refused.message.contains("restarting"),
            "{}",
            refused.message
        );
        drop(hold);

        // Queued cells count under their kernel, until they have all run.
        let seen = || state.restart.work.hold().1;
        let run = queued();
        tokio::pin!(run);
        loop {
            tokio::select! {
                _ = &mut run => panic!("ran unseen"),
                () = tokio::time::sleep(Duration::from_millis(20)) => {}
            }
            if seen() == Some(vec![kernel.clone()]) {
                break;
            }
        }
        assert!(run.await.unwrap().finished);
        testing::until(|| seen().is_none()).await;

        // A run, under the kernel it starts.
        let request = request();
        let run = crate::run::run_notebook(state, &request, Vec::new());
        tokio::pin!(run);
        loop {
            tokio::select! {
                _ = &mut run => panic!("ran unseen"),
                () = tokio::time::sleep(Duration::from_millis(20)) => {}
            }
            if seen().is_some_and(|k| k.len() == 1 && k[0] != kernel) {
                break;
            }
        }
        run.await.unwrap();
        assert_eq!(seen(), None);

        // One a kernel asked for counts under that kernel too, which need
        // not be waiting for it.
        let run = host.call(&caller, "notebooks.run", json!({"path": "nb.ipynb"}));
        tokio::pin!(run);
        loop {
            tokio::select! {
                _ = &mut run => panic!("ran unseen"),
                () = tokio::time::sleep(Duration::from_millis(20)) => {}
            }
            if seen().is_some_and(|k| k.len() == 2 && k.contains(&kernel)) {
                break;
            }
        }
        run.await.unwrap();
        assert_eq!(seen(), None);
    }
}

#[cfg(test)]
pub(crate) mod testing {
    //! A server's state on fake kernels.

    use crate::AppState;
    use async_trait::async_trait;
    use ganymede_api::{KernelManager, KernelManagerConfig, SessionManager};
    use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
    use ganymede_kernel_host::{
        in_process, in_process_pair, KernelProcess, KernelTransport, Kernelspec, LaunchOptions,
        LaunchedKernel, Provisioner, TransportFactory,
    };
    use std::path::Path;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::time::Duration;
    use tokio::sync::Semaphore;

    /// Launches fake kernels, each once `open` has a permit.
    pub(crate) struct Kernels {
        pub open: Semaphore,
        pub launched: AtomicUsize,
        /// Each shutdown of a kernel needs a permit to finish.
        pub ends: Arc<Semaphore>,
        /// The shutdowns that got that far.
        pub ending: Arc<AtomicUsize>,
    }

    /// An in-process kernel whose shutdown waits for [`Kernels::ends`].
    struct Ends {
        kernel: Arc<dyn KernelProcess>,
        ends: Arc<Semaphore>,
        ending: Arc<AtomicUsize>,
    }

    #[async_trait]
    impl KernelProcess for Ends {
        fn pid(&self) -> Option<u32> {
            None
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            self.kernel.interrupt().await
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            self.ending.fetch_add(1, Ordering::SeqCst);
            self.ends.acquire().await.unwrap().forget();
            self.kernel.kill().await
        }
        async fn wait(&self) -> Option<i32> {
            self.kernel.wait().await
        }
        fn is_alive(&self) -> bool {
            self.kernel.is_alive()
        }
    }

    #[async_trait]
    impl Provisioner for Kernels {
        async fn launch(
            &self,
            _: &Kernelspec,
            _: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.launched.fetch_add(1, Ordering::SeqCst);
            self.open.acquire().await.unwrap().forget();
            let mut launched = in_process();
            launched.process = Arc::new(Ends {
                kernel: launched.process.clone(),
                ends: self.ends.clone(),
                ending: self.ending.clone(),
            });
            Ok(launched)
        }
    }

    #[async_trait]
    impl TransportFactory for Kernels {
        async fn connect(
            &self,
            _: &LaunchedKernel,
        ) -> ganymede_kernel_host::Result<KernelTransport> {
            let (host, side) = in_process_pair(256);
            FakeKernel::spawn(side, ReplyOrder::ReplyThenIdle);
            Ok(host)
        }
    }

    struct Specs;

    impl ganymede_kernel_host::KernelspecSource for Specs {
        fn list(&self) -> ganymede_kernel_host::Result<Vec<Kernelspec>> {
            let mut spec: Kernelspec =
                serde_json::from_value(serde_json::json!({"argv": ["fake"]})).unwrap();
            spec.name = "fake".into();
            Ok(vec![spec])
        }
    }

    pub(crate) struct Fake {
        pub state: AppState,
        pub kernels: Arc<Kernels>,
    }

    impl Fake {
        /// Serving `root`, with a kernel named `fake`.
        pub(crate) fn new(root: &Path) -> Fake {
            let kernels = Arc::new(Kernels {
                open: Semaphore::new(100),
                launched: AtomicUsize::new(0),
                ends: Arc::new(Semaphore::new(100)),
                ending: Arc::default(),
            });
            let config = KernelManagerConfig {
                default_kernel: Some("fake".into()),
                shutdown_grace: Duration::from_secs(60),
                startup_timeout: Duration::from_secs(60),
                // Culls nothing by itself: a test calls for it.
                cull_idle: Some(Duration::from_millis(1)),
                ..Default::default()
            };
            let manager = Arc::new(KernelManager::new(
                Arc::new(Specs),
                kernels.clone(),
                kernels.clone(),
                config,
            ));
            let mut state = crate::serve::LocalHost::new(&crate::config::Config::default(), root)
                .unwrap()
                .state();
            state.sessions = Arc::new(SessionManager::new(manager.clone()));
            state.kernels = manager;
            Fake { state, kernels }
        }
    }

    /// A notebook at `root`/`name` for the fake kernel, with one cell, `c`.
    pub(crate) fn notebook(root: &Path, name: &str, source: &str) {
        let cell = serde_json::json!({
            "cell_type": "code", "id": "c", "source": source, "metadata": {},
            "outputs": [], "execution_count": null,
        });
        let nb = serde_json::json!({
            "cells": [cell], "metadata": {"kernelspec": {"name": "fake", "display_name": "f"}},
            "nbformat": 4, "nbformat_minor": 5,
        });
        std::fs::write(root.join(name), nb.to_string()).unwrap();
    }

    pub(crate) async fn until(mut done: impl FnMut() -> bool) {
        for _ in 0..1000 {
            if done() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out");
    }
}
