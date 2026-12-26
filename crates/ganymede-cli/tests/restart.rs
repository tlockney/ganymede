//! `POST /api/server/restart` and `ganymede restart` (#1307): the real
//! program replacing itself, with real kernels living through it.

#![cfg(unix)]

mod common;

use common::*;
use futures::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::io::BufRead;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message as WsMessage;

struct Code {
    kernel: &'static str,
    set: &'static str,
    read: &'static str,
    pid: &'static str,
    nonce: &'static str,
    sleep: &'static str,
}

const CDP: Code = Code {
    kernel: "cdp-node",
    set: "var kept = 'state'",
    read: "console.log(kept)",
    // A string, which the kernel prints without colour.
    pid: "console.log(String(process.pid))",
    nonce: "console.log(process.env.GANYMEDE_RESTART_NONCE ?? 'unset')",
    sleep: "await new Promise((r) => setTimeout(r, 60000))",
};

const IPY: Code = Code {
    kernel: "python3",
    set: "kept = 'state'",
    read: "print(kept)",
    pid: "import os; print(os.getpid())",
    nonce: "import os; print(os.environ.get('GANYMEDE_RESTART_NONCE', 'unset'))",
    sleep: "import time; time.sleep(60)",
};

/// The kernels to run on; each is skipped when not installed.
fn kernels() -> impl Iterator<Item = &'static Code> {
    [&CDP, &IPY].into_iter().filter(|c| have_kernel(c.kernel))
}

struct Dirs {
    root: tempfile::TempDir,
    state: tempfile::TempDir,
}

impl Dirs {
    fn new() -> Dirs {
        Dirs {
            root: tempfile::tempdir().unwrap(),
            state: tempfile::tempdir().unwrap(),
        }
    }

    fn runtime(&self) -> PathBuf {
        self.state.path().join("runtime")
    }

    fn log(&self) -> PathBuf {
        self.state.path().join("ganymede.log")
    }

    /// The runtime directory's files whose names start with `prefix`.
    fn runtime_files(&self, prefix: &str) -> Vec<String> {
        std::fs::read_dir(self.runtime())
            .map(|d| {
                d.flatten()
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|n| n.starts_with(prefix))
                    .collect()
            })
            .unwrap_or_default()
    }
}

struct Server {
    child: Child,
    base: String,
    token: String,
    dirs: Dirs,
}

impl Server {
    /// `ganymede serve`, or `program serve`, on a port of its choosing and
    /// with the token it generates.
    fn start(program: Option<&Path>, extra: &[&str]) -> Server {
        let dirs = Dirs::new();
        let mut command = match program {
            Some(program) => {
                let like = ganymede(&[]);
                let mut c = Command::new(program);
                for (k, v) in like.get_envs() {
                    if let Some(v) = v {
                        c.env(k, v);
                    }
                }
                c
            }
            None => ganymede(&[]),
        };
        let log = std::fs::File::create(dirs.log()).unwrap();
        let mut child = command
            .args(["serve", "--port", "0"])
            .args(extra)
            .arg("--root-dir")
            .arg(dirs.root.path())
            .arg("--config-dir")
            .arg(dirs.state.path())
            .arg("--notary-dir")
            .arg(dirs.state.path().join("notary"))
            .env("JUPYTER_RUNTIME_DIR", dirs.runtime())
            .stdout(Stdio::piped())
            .stderr(log)
            .spawn()
            .unwrap();
        let mut line = String::new();
        std::io::BufReader::new(child.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        let (base, query) = line.trim().split_once('?').unwrap_or((line.trim(), ""));
        Server {
            base: base.to_string(),
            token: query.trim_start_matches("token=").to_string(),
            child,
            dirs,
        }
    }

    /// A request with the token, or with none when `auth` is false.
    async fn send(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
        auth: bool,
    ) -> Result<(u16, Value), reqwest::Error> {
        let mut r = reqwest::Client::new()
            .request(method, format!("{}{path}", self.base))
            .timeout(Duration::from_secs(60));
        if auth && !self.token.is_empty() {
            r = r.header("Authorization", format!("token {}", self.token));
        }
        if auth && self.token.is_empty() {
            // Auth off still wants the XSRF cookie and its header.
            r = r.header("Cookie", "_xsrf=e2e").header("X-XSRFToken", "e2e");
        }
        if let Some(body) = body {
            r = r.json(&body);
        }
        let response = r.send().await?;
        let status = response.status().as_u16();
        let text = response.text().await?;
        Ok((status, serde_json::from_str(&text).unwrap_or(Value::Null)))
    }

    async fn get(&self, path: &str) -> Value {
        let (status, body) = self
            .send(reqwest::Method::GET, path, None, true)
            .await
            .unwrap();
        assert_eq!(status, 200, "GET {path}: {body}");
        body
    }

    async fn post(&self, path: &str, body: Value) -> (u16, Value) {
        self.send(reqwest::Method::POST, path, Some(body), true)
            .await
            .unwrap()
    }

    async fn started(&self) -> String {
        self.get("api/status").await["started"]
            .as_str()
            .unwrap()
            .to_string()
    }

    /// Ask for a restart, expect it to be accepted and wait for the new
    /// server. Returns the answer.
    async fn restart(&self, body: Value) -> Value {
        let before = self.started().await;
        let (status, answer) = self.post("api/server/restart", body).await;
        assert_eq!(status, 202, "{answer}\n{}", self.log());
        self.wait_restarted(&before).await;
        answer
    }

    async fn wait_restarted(&self, before: &str) {
        let deadline = Instant::now() + Duration::from_secs(60);
        loop {
            if let Ok((200, status)) = self
                .send(reqwest::Method::GET, "api/status", None, true)
                .await
            {
                if status["started"] != before {
                    return;
                }
            }
            assert!(Instant::now() < deadline, "not back:\n{}", self.log());
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    fn log(&self) -> String {
        std::fs::read_to_string(self.dirs.log()).unwrap_or_default()
    }

    /// A session on a notebook, returning its id and its kernel's.
    async fn session(&self, path: &str, kernel: &str) -> (String, String) {
        let (status, session) = self
            .post(
                "api/sessions",
                json!({"path": path, "name": path, "type": "notebook", "kernel": {"name": kernel}}),
            )
            .await;
        assert_eq!(status, 201, "{session}");
        (
            session["id"].as_str().unwrap().into(),
            session["kernel"]["id"].as_str().unwrap().into(),
        )
    }

    async fn kernel_ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self
            .get("api/kernels")
            .await
            .as_array()
            .unwrap()
            .iter()
            .map(|k| k["id"].as_str().unwrap().into())
            .collect();
        ids.sort();
        ids
    }

    async fn connect(&self, path: &str) -> Ws {
        let url = format!(
            "{}{path}{}token={}",
            self.base.replacen("http://", "ws://", 1),
            if path.contains('?') { "&" } else { "?" },
            self.token
        );
        tokio::time::timeout(
            Duration::from_secs(30),
            tokio_tungstenite::connect_async(url),
        )
        .await
        .expect("connecting a websocket")
        .unwrap()
        .0
    }

    async fn channels(&self, kernel: &str) -> Ws {
        self.connect(&format!("api/kernels/{kernel}/channels?session_id=e2e"))
            .await
    }

    /// Run `code` on `kernel`: what it printed, trimmed, and the types of
    /// every message the kernel sent while it ran.
    async fn run(&self, kernel: &str, code: &str) -> (String, Vec<String>) {
        let mut ws = self.channels(kernel).await;
        let id = send_execute(&mut ws, code).await;
        let (mut out, mut types) = (String::new(), Vec::new());
        let (mut replied, mut idle) = (false, false);
        while !(replied && idle) {
            let frame = tokio::time::timeout(Duration::from_secs(60), ws.next())
                .await
                .unwrap_or_else(|_| panic!("no answer to {code}:\n{}", self.log()));
            let Some(Ok(WsMessage::Text(text))) = frame else {
                assert!(matches!(frame, Some(Ok(_))), "{code}: {frame:?}");
                continue;
            };
            let m: Value = serde_json::from_str(&text).unwrap();
            let msg_type = m["header"]["msg_type"].as_str().unwrap().to_string();
            types.push(msg_type.clone());
            if m["parent_header"]["msg_id"] != id.as_str() {
                continue;
            }
            match msg_type.as_str() {
                "stream" => out.push_str(m["content"]["text"].as_str().unwrap()),
                "error" => panic!("{code}: {}", m["content"]),
                "execute_reply" => replied = true,
                "status" => idle |= m["content"]["execution_state"] == "idle",
                _ => {}
            }
        }
        (out.trim().to_string(), types)
    }

    async fn printed(&self, kernel: &str, code: &str) -> String {
        self.run(kernel, code).await.0
    }

    /// SIGTERM, and how the server exited.
    fn stop(&mut self) -> std::process::ExitStatus {
        unsafe {
            kill(self.child.id() as i32, 15);
        }
        self.exited()
    }

    fn exited(&mut self) -> std::process::ExitStatus {
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("the server did not exit:\n{}", self.log());
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            unsafe {
                kill(self.child.id() as i32, 15);
            }
            let deadline = Instant::now() + Duration::from_secs(10);
            while Instant::now() < deadline && matches!(self.child.try_wait(), Ok(None)) {
                std::thread::sleep(Duration::from_millis(50));
            }
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
        if std::thread::panicking() {
            eprintln!("--- server log ---\n{}", self.log());
        }
    }
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn send_execute(ws: &mut Ws, code: &str) -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(1);
    let id = format!("restart-{}", N.fetch_add(1, Ordering::Relaxed));
    let message = json!({
        "header": {"msg_id": id, "msg_type": "execute_request", "session": "e2e",
                   "username": "e2e", "date": "2026-01-01T00:00:00.000000Z", "version": "5.3"},
        "parent_header": {}, "metadata": {}, "channel": "shell", "buffers": [],
        "content": {"code": code, "silent": false, "store_history": true,
                    "user_expressions": {}, "allow_stdin": false, "stop_on_error": true},
    });
    ws.send(WsMessage::text(message.to_string())).await.unwrap();
    id
}

/// The close code and reason a websocket ends with.
async fn closed(ws: &mut Ws) -> Option<(u16, String)> {
    tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            match ws.next().await {
                Some(Ok(WsMessage::Close(Some(f)))) => {
                    return Some((u16::from(f.code), f.reason.to_string()))
                }
                Some(Ok(_)) => {}
                _ => return None,
            }
        }
    })
    .await
    .expect("the close frame")
}

/// Whether process `pid` is running (a zombie is not).
fn running(pid: &str) -> bool {
    assert!(pid.parse::<u32>().is_ok(), "not a pid: {pid:?}");
    let out = Command::new("ps")
        .args(["-o", "stat=", "-p", pid])
        .output()
        .unwrap();
    let stat = stdout(&out);
    !stat.trim().is_empty() && !stat.trim().starts_with('Z')
}

fn gone(pid: &str) -> bool {
    let deadline = Instant::now() + Duration::from_secs(10);
    while running(pid) {
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    true
}

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Runtime::new().unwrap()
}

/// Kernels keep their ids, sessions, processes and state through two
/// restarts; the server keeps its port and generated token; nothing of the
/// restart is left behind.
#[test]
fn kernels_live_through_two_restarts() {
    let rt = runtime();
    for c in kernels() {
        let mut s = Server::start(None, &[]);
        assert!(!s.token.is_empty(), "a generated token");
        let kernel_pid = rt.block_on(async {
            let (session, kernel) = s.session("nb.ipynb", c.kernel).await;
            s.printed(&kernel, c.set).await;
            let pid = s.printed(&kernel, c.pid).await;
            for round in 1..=2 {
                let mut events = s.connect("api/events/subscribe").await;
                let mut channels = s.channels(&kernel).await;
                let answer = s.restart(json!({})).await;
                assert_eq!(answer, json!({"kept": [kernel], "ended": []}), "{round}");
                let restarting = Some((1001, "server restarting".to_string()));
                assert_eq!(closed(&mut events).await, restarting);
                assert_eq!(closed(&mut channels).await, restarting);

                assert_eq!(
                    s.kernel_ids().await,
                    std::slice::from_ref(&kernel),
                    "{round}"
                );
                let sessions = s.get("api/sessions").await;
                assert_eq!(sessions[0]["id"], session.as_str(), "{sessions}");
                assert_eq!(sessions[0]["kernel"]["id"], kernel.as_str(), "{sessions}");
                assert_eq!(s.printed(&kernel, c.read).await, "state", "{round}");
                assert_eq!(s.printed(&kernel, c.pid).await, pid, "{round}");

                // A kernel started now inherits the new server's variables.
                let (_, new) = s.session("new.ipynb", c.kernel).await;
                assert_eq!(s.printed(&new, c.nonce).await, "unset", "{round}");
                let (status, _) = s
                    .send(
                        reqwest::Method::DELETE,
                        &format!("api/kernels/{new}"),
                        None,
                        true,
                    )
                    .await
                    .unwrap();
                assert_eq!(status, 204);
                assert_eq!(
                    s.dirs.runtime_files("ganymede-restart-"),
                    Vec::<String>::new()
                );
            }
            pid
        });
        let log = s.log();
        assert!(
            log.lines().any(|l| l
                == "Restarting: keeping 1 kernel, \
                    closing 2 client connections."),
            "{log}"
        );
        assert!(running(&kernel_pid));
        assert!(s.stop().success(), "{}", s.log());
        assert!(gone(&kernel_pid), "the kernel outlived the server");
    }
}

/// A cell that runs, and a caller who isn't signed in, stop a restart; the
/// server and its kernels carry on.
#[test]
fn a_restart_is_refused_while_a_cell_runs_and_without_the_token() {
    let rt = runtime();
    for c in kernels().take(1) {
        let s = Server::start(None, &[]);
        rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            let started = s.started().await;

            let post = reqwest::Method::POST;
            let (status, _) = s
                .send(post.clone(), "api/server/restart", None, false)
                .await
                .unwrap();
            let (other, _) = s
                .send(post, "api/kernels", Some(json!({})), false)
                .await
                .unwrap();
            assert_eq!((status, other), (403, 403));

            let mut ws = s.channels(&kernel).await;
            let id = send_execute(&mut ws, c.sleep).await;
            loop {
                let frame = ws.next().await.unwrap().unwrap();
                let WsMessage::Text(text) = frame else {
                    continue;
                };
                let m: Value = serde_json::from_str(&text).unwrap();
                if m["parent_header"]["msg_id"] == id.as_str()
                    && m["header"]["msg_type"] == "execute_input"
                {
                    break;
                }
            }
            for end_kernels in [false, true] {
                let (status, refused) = s
                    .post("api/server/restart", json!({"end_kernels": end_kernels}))
                    .await;
                assert_eq!(status, 409, "{refused}");
                assert_eq!(refused["reason"], "busy");
                assert_eq!(refused["kernels"], json!([kernel]));
            }

            // `ganymede restart` says which kernel.
            let out = cli(&s.dirs, &["restart"]);
            assert!(!out.status.success());
            let said = stderr(&out);
            assert!(said.contains("not restarted"), "{said}");
            assert!(
                said.contains(&format!("{}, nb.ipynb ({kernel})", c.kernel)),
                "{said}"
            );

            // The refusal released its hold on launches.
            let (_, other) = s.session("other.ipynb", c.kernel).await;
            assert_eq!(s.started().await, started);
            assert_eq!(s.printed(&other, "1").await, "");
        });
    }
}

/// A copy of the program in a directory of its own, to be replaced as an
/// update replaces it.
fn installed_copy() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let program = dir.path().join("ganymede");
    std::fs::copy(bin(), &program).unwrap();
    (dir, program)
}

/// Put `script` where the program was, as a new file.
fn replace_with(program: &Path, script: &str) {
    let new = program.with_extension("new");
    std::fs::write(&new, script).unwrap();
    std::fs::set_permissions(&new, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::rename(new, program).unwrap();
}

/// A new program that fails its check changes nothing; a good one put in
/// its place is what runs next.
#[test]
fn a_replaced_program_is_checked_before_anything_stops() {
    let rt = runtime();
    for c in kernels().take(1) {
        let (_dir, program) = installed_copy();
        let s = Server::start(Some(&program), &[]);
        rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            s.printed(&kernel, c.set).await;
            let started = s.started().await;
            replace_with(
                &program,
                &format!("#!/bin/sh\necho \"boom {}\" >&2\nexit 1\n", s.token),
            );
            let (status, refused) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 422, "{refused}");
            let message = refused["message"].as_str().unwrap();
            assert!(message.contains("boom"), "{message}");
            assert!(!message.contains(&s.token), "{message}");
            assert_eq!(s.started().await, started);
            assert_eq!(s.printed(&kernel, c.read).await, "state");

            std::fs::copy(bin(), program.with_extension("new")).unwrap();
            std::fs::rename(program.with_extension("new"), &program).unwrap();
            s.restart(json!({})).await;
            assert_eq!(s.printed(&kernel, c.read).await, "state");
        });
    }
}

/// A program that can't be run after all ends the kernels and the server,
/// leaving no state file.
#[test]
fn a_failed_exec_ends_the_kernels_and_the_server() {
    let rt = runtime();
    for c in kernels().take(1) {
        let (_dir, program) = installed_copy();
        let mut s = Server::start(Some(&program), &[]);
        let pid = rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            let pid = s.printed(&kernel, c.pid).await;
            // Passes the check, then can't be executed.
            replace_with(&program, "#!/bin/sh\nchmod -x \"$0\"\n");
            let (status, answer) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 202, "{answer}");
            pid
        });
        assert!(!s.exited().success(), "{}", s.log());
        // Asked to shut down, not merely left to die with the server.
        assert!(s.log().contains("kernel exited"), "{}", s.log());
        assert!(gone(&pid), "the kernel outlived the server");
        assert_eq!(
            s.dirs.runtime_files("ganymede-restart-"),
            Vec::<String>::new()
        );
        assert_eq!(s.dirs.runtime_files("kernel-"), Vec::<String>::new());
    }
}

/// A new server that fails to start ends the kernels handed to it.
#[test]
fn a_new_server_that_cannot_start_ends_its_kernels() {
    let rt = runtime();
    for c in kernels().take(1) {
        let (dir, program) = installed_copy();
        let real = dir.path().join("real");
        std::fs::copy(bin(), &real).unwrap();
        let mut s = Server::start(Some(&program), &[]);
        let root = s.dirs.root.path().to_path_buf();
        let pid = rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            let pid = s.printed(&kernel, c.pid).await;
            // Passes the check, then takes the root directory from the
            // server that follows.
            replace_with(
                &program,
                &format!(
                    "#!/bin/sh\nif [ \"$1\" = restart-check ]; then exit 0; fi\n\
                     rm -rf '{}'\nexec '{}' \"$@\"\n",
                    root.display(),
                    real.display()
                ),
            );
            let (status, answer) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 202, "{answer}");
            pid
        });
        assert!(!s.exited().success(), "{}", s.log());
        assert!(gone(&pid), "the kernel outlived the server");
        assert_eq!(
            s.dirs.runtime_files("ganymede-restart-"),
            Vec::<String>::new()
        );
        assert_eq!(
            s.dirs.runtime_files("kernel-"),
            Vec::<String>::new(),
            "{}",
            s.log()
        );
    }
}

/// A kernel on a gateway can't be carried over: it takes `end_kernels`.
#[test]
fn kernels_that_cannot_be_kept_end_only_when_asked() {
    let rt = runtime();
    for c in kernels().take(1) {
        let gateway = Server::start(None, &[]);
        let s = Server::start(
            None,
            &[
                "--gateway-url",
                &gateway.base,
                "--gateway-token",
                &gateway.token,
            ],
        );
        rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            // A client's websocket is what makes a gateway's kernel report
            // its state. No cell is run: through a Ganymede gateway the
            // reply to one never arrives, which leaves the kernel busy.
            let channels = s.channels(&kernel).await;
            let deadline = Instant::now() + Duration::from_secs(60);
            while s.get("api/kernels").await[0]["execution_state"] != "idle" {
                assert!(Instant::now() < deadline, "never idle:\n{}", s.log());
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            drop(channels);
            let started = s.started().await;
            let (status, refused) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 409, "{refused}");
            assert_eq!(refused["reason"], "would_end");
            assert_eq!(refused["kernels"], json!([kernel]));
            assert_eq!(s.started().await, started);
            let out = cli(&s.dirs, &["restart"]);
            assert!(!out.status.success());
            assert!(stderr(&out).contains("--end-kernels"), "{}", stderr(&out));

            let out = cli(&s.dirs, &["restart", "--end-kernels"]);
            assert!(out.status.success(), "{}\n{}", stderr(&out), s.log());
            assert!(
                stdout(&out).contains("kept 0 kernels, ended 1 kernel."),
                "{}",
                stdout(&out)
            );
            assert_ne!(s.started().await, started);
            assert_eq!(gateway.get("api/kernels").await, json!([]));
        });
    }
}

/// `ganymede restart` against the server whose runtime directory `dirs` is.
fn cli(dirs: &Dirs, args: &[&str]) -> Output {
    ganymede(args)
        .env("JUPYTER_RUNTIME_DIR", dirs.runtime())
        .output()
        .unwrap()
}

/// `ganymede restart` finds the server, restarts it and says what it kept,
/// with auth on or off.
#[test]
fn the_restart_command() {
    let rt = runtime();
    let none = cli(&Dirs::new(), &["restart"]);
    assert!(!none.status.success());
    assert!(
        stderr(&none).contains("no running Ganymede server"),
        "{}",
        stderr(&none)
    );
    for c in kernels().take(1) {
        for extra in [&[][..], &["--token", ""][..]] {
            let s = Server::start(None, extra);
            rt.block_on(async {
                let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
                s.printed(&kernel, c.set).await;
                let started = s.started().await;
                let out = cli(&s.dirs, &["restart"]);
                assert!(out.status.success(), "{}\n{}", stderr(&out), s.log());
                // It returned only once the new server was up.
                assert!(s.log().contains("restarted in place"), "{}", s.log());
                let version = s.get("api/status").await["ganymede_version"]
                    .as_str()
                    .unwrap()
                    .to_string();
                assert_eq!(
                    stdout(&out),
                    format!("Restarted: Ganymede {version}, kept 1 kernel.\n")
                );
                assert_ne!(s.started().await, started);
                assert_eq!(s.printed(&kernel, c.read).await, "state");
            });
        }
    }
}

/// The host comm a kernel had is closed by the restart: a call on it is
/// refused in the kernel and reaches no client.
#[test]
fn the_old_host_comm_is_closed() {
    if !have_kernel(CDP.kernel) {
        return;
    }
    let rt = runtime();
    let s = Server::start(None, &[]);
    rt.block_on(async {
        let (_, kernel) = s.session("nb.ipynb", CDP.kernel).await;
        let call = "await h.call('notebooks.list', {}).then(() => 'ok', (e) => e.code)";
        s.printed(
            &kernel,
            "var h = await jupyter.host(); await h.call('notebooks.list', {})",
        )
        .await;
        assert_eq!(
            s.printed(&kernel, &format!("console.log({call})")).await,
            "ok"
        );
        s.restart(json!({})).await;
        let (said, types) = s.run(&kernel, &format!("console.log({call})")).await;
        assert_eq!(said, "disconnected");
        assert!(!types.iter().any(|t| t.starts_with("comm_")), "{types:?}");
        s.printed(&kernel, "h = await jupyter.host()").await;
        assert_eq!(
            s.printed(&kernel, &format!("console.log({call})")).await,
            "ok"
        );
    });
}
