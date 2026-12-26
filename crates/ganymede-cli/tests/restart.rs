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
    /// Another server's runtime directory, to run beside it.
    runtime: Option<PathBuf>,
}

impl Dirs {
    fn new() -> Dirs {
        Dirs {
            root: tempfile::tempdir().unwrap(),
            state: tempfile::tempdir().unwrap(),
            runtime: None,
        }
    }

    fn runtime(&self) -> PathBuf {
        self.runtime
            .clone()
            .unwrap_or_else(|| self.state.path().join("runtime"))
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
        Server::launch(program, &["--port", "0"], extra)
    }

    /// `ganymede serve` with `extra` alone, its port from the file `config`,
    /// which is given `port = 0` first.
    fn start_on(extra: &[&str], config: &Path) -> Server {
        std::fs::write(config, "port = 0\n").unwrap();
        Server::launch(None, &[], extra)
    }

    fn launch(program: Option<&Path>, port: &[&str], extra: &[&str]) -> Server {
        Server::spawn(Dirs::new(), program, port, extra, &[], true)
    }

    /// `ganymede serve` with the config file `config` and `envs`, its root
    /// directory the config's to say: `root` when `config` names none.
    fn configured(program: Option<&Path>, config: &Path, envs: &[(&str, &str)]) -> Server {
        let args = ["--config", config.to_str().unwrap()];
        Server::spawn(Dirs::new(), program, &[], &args, envs, false)
    }

    fn spawn(
        dirs: Dirs,
        program: Option<&Path>,
        port: &[&str],
        extra: &[&str],
        envs: &[(&str, &str)],
        root_flag: bool,
    ) -> Server {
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
        command.arg("serve").args(port).args(extra);
        if root_flag {
            command.arg("--root-dir").arg(dirs.root.path());
        }
        let mut child = command
            .envs(envs.iter().copied())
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
    copy_program(bin().as_ref(), &program);
    (dir, program)
}

/// Copy a program to run, in another process: a file this one holds open for
/// writing is inherited by whatever another test forks meanwhile, and can't
/// be executed until that has exec'ed ("Text file busy").
fn copy_program(from: &Path, to: &Path) {
    let copied = Command::new("cp").arg(from).arg(to).status().unwrap();
    assert!(copied.success(), "cp {} {}", from.display(), to.display());
}

/// Put `script` where the program was, as a new file.
fn replace_with(program: &Path, script: &str) {
    let new = program.with_extension("new");
    let text = program.with_extension("text");
    std::fs::write(&text, script).unwrap();
    copy_program(&text, &new);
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

            copy_program(bin().as_ref(), &program.with_extension("new"));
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
        copy_program(bin().as_ref(), &real);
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

/// The process ids of the children of `server`.
#[cfg(target_os = "linux")]
fn children(server: u32) -> Vec<u32> {
    let parent = format!("PPid:\t{server}");
    std::fs::read_dir("/proc")
        .unwrap()
        .flatten()
        .filter_map(|e| e.file_name().to_str()?.parse::<u32>().ok())
        .filter(|pid| {
            std::fs::read_to_string(format!("/proc/{pid}/status"))
                .is_ok_and(|s| s.lines().any(|l| l == parent))
        })
        .collect()
}

/// Whether the thread or process whose status file this is blocks SIGINT or
/// SIGTERM.
#[cfg(target_os = "linux")]
fn blocks_a_stop_signal(status: &str) -> bool {
    let text = std::fs::read_to_string(status).unwrap_or_default();
    let Some(line) = text.lines().find(|l| l.starts_with("SigBlk:")) else {
        return false;
    };
    let bits = u64::from_str_radix(line.split_whitespace().nth(1).unwrap(), 16).unwrap();
    bits & ((1 << (2 - 1)) | (1 << (15 - 1))) != 0
}

/// The new server blocks no stop signal, and neither does anything it
/// starts: a kernel, a terminal or a language server.
#[cfg(target_os = "linux")]
#[test]
fn nothing_a_restarted_server_starts_has_stop_signals_blocked() {
    let rt = runtime();
    let config = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(
        config.path(),
        "terminals_enabled = true\n\
         [language_servers.fake]\nargv = [\"sleep\", \"600\"]\nlanguages = [\"fake\"]\n",
    )
    .unwrap();
    for c in kernels() {
        let s = Server::start(None, &["--config", config.path().to_str().unwrap()]);
        rt.block_on(async {
            let (_, kernel) = s.session("before.ipynb", c.kernel).await;
            // Idle, or the restart is refused.
            s.printed(&kernel, c.set).await;
            s.restart(json!({})).await;
            // Each from here is started by the new image.
            let before = children(s.child.id());
            s.session("after.ipynb", c.kernel).await;
            let (status, terminal) = s.post("api/terminals", json!({})).await;
            assert_eq!(status, 200, "{terminal}");
            let name = terminal["name"].as_str().unwrap();
            let _terminal = s.connect(&format!("terminals/websocket/{name}?")).await;
            let _language = s.connect("lsp/ws/fake").await;
            let deadline = Instant::now() + Duration::from_secs(30);
            let new = loop {
                let new: Vec<u32> = children(s.child.id())
                    .into_iter()
                    .filter(|p| !before.contains(p))
                    .collect();
                if new.len() >= 3 {
                    break new;
                }
                assert!(Instant::now() < deadline, "{new:?}\n{}", s.log());
                tokio::time::sleep(Duration::from_millis(100)).await;
            };
            for pid in new {
                // A shell blocks SIGINT for a moment of its own accord; what
                // was inherited stays.
                let status = format!("/proc/{pid}/status");
                while blocks_a_stop_signal(&status) {
                    assert!(
                        Instant::now() < deadline,
                        "child {pid} {}",
                        std::fs::read_to_string(&status).unwrap_or_default()
                    );
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            }
        });
        let tasks = format!("/proc/{}/task", s.child.id());
        for task in std::fs::read_dir(tasks).unwrap().flatten() {
            let status = task.path().join("status");
            assert!(
                !blocks_a_stop_signal(status.to_str().unwrap()),
                "{}",
                status.display()
            );
        }
    }
}

/// A stop signal sent just after a restart was accepted ends the server,
/// cleanly, wherever in the restart it lands, and leaves no kernel.
#[test]
fn a_stop_signal_after_an_accepted_restart_stops_the_server() {
    let rt = runtime();
    for c in kernels().take(1) {
        // Milliseconds after the 202: through the old server's stopping, the
        // `exec` and the new one's start.
        for delay in [
            0, 1, 2, 3, 5, 7, 10, 13, 17, 20, 25, 30, 40, 50, 75, 100, 200,
        ] {
            let mut s = Server::start(None, &[]);
            let pid = rt.block_on(async {
                let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
                let pid = s.printed(&kernel, c.pid).await;
                let (status, answer) = s.post("api/server/restart", json!({})).await;
                assert_eq!(status, 202, "{answer}");
                pid
            });
            std::thread::sleep(Duration::from_millis(delay));
            let status = s.stop();
            assert!(status.success(), "{delay} ms: {status}\n{}", s.log());
            assert!(gone(&pid), "{delay} ms: the kernel outlived the server");
            assert_eq!(
                s.dirs.runtime_files("ganymede-restart-"),
                Vec::<String>::new(),
                "{delay} ms"
            );
        }
    }
}

/// A kernel two notebooks share keeps the grant of the one it was started
/// for, although the other's session id sorts first.
#[test]
fn a_shared_kernel_keeps_its_own_notebooks_grant() {
    if !have_kernel(CDP.kernel) {
        return;
    }
    let rt = runtime();
    let s = Server::start(None, &[]);
    let root = s.dirs.root.path();
    let empty = r#"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#;
    for dir in ["mine", "theirs"] {
        std::fs::create_dir(root.join(dir)).unwrap();
        std::fs::write(root.join(dir).join("data.ipynb"), empty).unwrap();
    }
    let notebook = |name: &str, reads: &str| {
        std::fs::write(root.join(name), empty).unwrap();
        (name.to_string(), json!({"read": [reads]}))
    };
    rt.block_on(async {
        let grant = |(name, grant): (String, Value)| {
            let s = &s;
            async move {
                let path = format!("api/host/grants/{name}");
                let (status, body) = s
                    .send(reqwest::Method::PUT, &path, Some(grant), true)
                    .await
                    .unwrap();
                assert!(status < 300, "{status} {body}");
            }
        };
        let read = |dir: &str| {
            format!(
                "console.log(await h.call('notebooks.read', {{path: '{dir}/data.ipynb'}})\
                 .then(() => 'ok', (e) => e.code))"
            )
        };
        // Session ids are random, so try until another's sorts before the
        // owner's.
        let mut shared = None;
        'owners: for n in 0..8 {
            let name = format!("owner{n}.ipynb");
            grant(notebook(&name, "mine")).await;
            let (owner, kernel) = s.session(&name, CDP.kernel).await;
            // Its first call settles whose grant it has.
            s.printed(&kernel, "var h = await jupyter.host()").await;
            assert_eq!(s.printed(&kernel, &read("theirs")).await, "denied");
            for m in 0..8 {
                let other = format!("other{n}-{m}.ipynb");
                grant(notebook(&other, "theirs")).await;
                let (status, session) = s
                    .post(
                        "api/sessions",
                        json!({"path": other, "name": other, "type": "notebook",
                               "kernel": {"id": kernel}}),
                    )
                    .await;
                assert_eq!(status, 201, "{session}");
                assert_eq!(session["kernel"]["id"], kernel.as_str());
                if session["id"].as_str().unwrap() < owner.as_str() {
                    shared = Some(kernel);
                    break 'owners;
                }
            }
        }
        let kernel = shared.expect("a session id sorting before the owner's");
        assert_eq!(s.printed(&kernel, &read("mine")).await, "ok");
        s.restart(json!({})).await;
        s.printed(&kernel, "h = await jupyter.host()").await;
        assert_eq!(s.printed(&kernel, &read("theirs")).await, "denied");
        assert_eq!(s.printed(&kernel, &read("mine")).await, "ok");

        // And the new server goes by its sessions again for a new kernel.
        grant(notebook("later.ipynb", "mine")).await;
        let (_, later) = s.session("later.ipynb", CDP.kernel).await;
        s.printed(&later, "var h = await jupyter.host()").await;
        assert_eq!(s.printed(&later, &read("theirs")).await, "denied");
    });
}

/// A new config that names a log file that can't be opened, or a port that is
/// taken, is refused while the server still runs.
#[test]
fn a_config_the_new_server_could_not_start_with_is_refused() {
    let rt = runtime();
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = taken.local_addr().unwrap().port();
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("ganymede.toml");
    std::fs::write(&config, "").unwrap();
    // No `--port` here, or it would win over the config file's.
    let s = Server::start_on(&["--config", config.to_str().unwrap()], &config);
    rt.block_on(async {
        let started = s.started().await;
        for (text, said) in [
            (format!("port = {port}\n"), "binding"),
            (
                format!("port = 0\nlog_file = {:?}\n", dir.path()),
                "log file",
            ),
        ] {
            std::fs::write(&config, text).unwrap();
            let (status, refused) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 422, "{refused}");
            let message = refused["message"].as_str().unwrap();
            assert!(message.contains(said), "{message}");
            assert_eq!(s.started().await, started);
        }
    });
}

const EMPTY_NOTEBOOK: &str = r#"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#;

/// A config file in a directory of its own, holding `text`.
fn config_file(text: &str) -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("ganymede.toml");
    std::fs::write(&path, text).unwrap();
    (dir, path)
}

/// A root directory holding the notebook `a.ipynb`.
fn a_root() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.ipynb"), EMPTY_NOTEBOOK).unwrap();
    root
}

/// Replace `program` with one that passes the check, then gives `config` the
/// root directory `root` and runs `real`.
fn change_root_after_the_check(program: &Path, real: &Path, config: &Path, root: &Path) {
    replace_with(
        program,
        &format!(
            "#!/bin/sh\nif [ \"$1\" = restart-check ]; then exit 0; fi\n\
             printf 'port = 0\\nroot_dir = \"%s\"\\n' '{}' > '{}'\nexec '{}' \"$@\"\n",
            root.display(),
            config.display(),
            real.display()
        ),
    );
}

/// A kernel kept across a changed root is no longer its notebook's: what it
/// runs is not recorded under a path that now names another file.
#[test]
fn a_changed_root_clears_a_kept_kernels_notebook() {
    let rt = runtime();
    for c in kernels().take(1) {
        let (old, new) = (a_root(), a_root());
        let (_config_dir, config) =
            config_file(&format!("port = 0\nroot_dir = {:?}\n", old.path()));
        let (dir, program) = installed_copy();
        let real = dir.path().join("real");
        copy_program(bin().as_ref(), &real);
        let s = Server::configured(Some(&program), &config, &[]);
        rt.block_on(async {
            let (_, kernel) = s.session("a.ipynb", c.kernel).await;
            let newest = format!("api/kernels/{kernel}/executions");
            s.printed(&kernel, c.set).await;
            let runs = s.get(&newest).await;
            assert_eq!(runs[0]["notebook"], "a.ipynb", "{runs}");
            change_root_after_the_check(&program, &real, &config, new.path());
            s.restart(json!({})).await;
            s.printed(&kernel, c.read).await;
            let runs = s.get(&newest).await;
            assert_eq!(runs[0]["notebook"], Value::Null, "{runs}");
        });
    }
}

/// Another server started meanwhile over the folder is not attached to by
/// the new image, which would leave the kernels behind.
#[test]
fn a_restart_attaches_to_no_other_server() {
    let rt = runtime();
    for c in kernels().take(1) {
        let dirs = Dirs::new();
        let root = dirs.root.path().to_path_buf();
        let sub = root.join("sub");
        std::fs::create_dir(&sub).unwrap();
        let args = ["--root-dir", sub.to_str().unwrap()];
        let a = Server::spawn(dirs, None, &["--port", "0"], &args, &[], false);
        let beside = Dirs {
            runtime: Some(a.dirs.runtime()),
            ..Dirs::new()
        };
        let args = ["--own-server", "--root-dir", root.to_str().unwrap()];
        let _b = Server::spawn(beside, None, &["--port", "0"], &args, &[], false);
        rt.block_on(async {
            let (_, kernel) = a.session("nb.ipynb", c.kernel).await;
            a.printed(&kernel, c.set).await;
            let started = a.started().await;
            let pid = a.child.id().to_string();
            let out = cli(&a.dirs, &["restart", "--pid", &pid]);
            assert!(out.status.success(), "{}\n{}", stderr(&out), a.log());
            assert_ne!(a.started().await, started);
            assert_eq!(a.kernel_ids().await, std::slice::from_ref(&kernel));
            assert_eq!(a.printed(&kernel, c.read).await, "state");
        });
    }
}

/// A refusal repeats neither the MCP token nor the gateway's, whatever the
/// new program prints.
#[test]
fn a_refusal_repeats_no_configured_token() {
    let rt = runtime();
    let (mcp, gateway) = ("mcp-5ecret-value", "gw-5ecret-value");
    let (_config_dir, config) = config_file(&format!(
        "mcp_token = \"{mcp}\"\ngateway_token = \"{gateway}\"\n"
    ));
    let (_dir, program) = installed_copy();
    let s = Server::start(Some(&program), &["--config", config.to_str().unwrap()]);
    rt.block_on(async {
        replace_with(
            &program,
            &format!("#!/bin/sh\necho \"boom {mcp} {gateway}\" >&2\nexit 1\n"),
        );
        let (status, refused) = s.post("api/server/restart", json!({})).await;
        assert_eq!(status, 422, "{refused}");
        let message = refused["message"].as_str().unwrap();
        assert!(message.contains("boom [token] [token]"), "{message}");
    });
}

/// A new server that exits on its arguments ends the kernels handed to it.
#[test]
fn a_new_server_that_rejects_its_arguments_ends_its_kernels() {
    let rt = runtime();
    for c in kernels().take(1) {
        let (dir, program) = installed_copy();
        let real = dir.path().join("real");
        copy_program(bin().as_ref(), &real);
        let mut s = Server::start(Some(&program), &[]);
        let pid = rt.block_on(async {
            let (_, kernel) = s.session("nb.ipynb", c.kernel).await;
            let pid = s.printed(&kernel, c.pid).await;
            replace_with(
                &program,
                &format!(
                    "#!/bin/sh\nif [ \"$1\" = restart-check ]; then exit 0; fi\n\
                     exec '{}' \"$@\" --no-such-flag\n",
                    real.display()
                ),
            );
            let (status, answer) = s.post("api/server/restart", json!({})).await;
            assert_eq!(status, 202, "{answer}");
            pid
        });
        assert_eq!(s.exited().code(), Some(2), "{}", s.log());
        assert!(gone(&pid), "the kernel outlived the server");
        assert_eq!(
            s.dirs.runtime_files("kernel-"),
            Vec::<String>::new(),
            "{}",
            s.log()
        );
    }
}

/// A new configuration with another root directory is refused; one that
/// changes between the check and the `exec` keeps the kernels, without
/// their sessions or any grant, also across a later restart.
#[test]
fn a_restart_keeps_the_root() {
    if !have_kernel(CDP.kernel) {
        return;
    }
    let rt = runtime();
    let (old, new) = (a_root(), a_root());
    let text = |root: &Path| format!("port = 0\nroot_dir = {root:?}\n");
    let (_config_dir, config) = config_file(&text(old.path()));
    let (dir, program) = installed_copy();
    let real = dir.path().join("real");
    copy_program(bin().as_ref(), &real);
    let s = Server::configured(Some(&program), &config, &[]);
    rt.block_on(async {
        let (_, kernel) = s.session("a.ipynb", CDP.kernel).await;
        s.printed(&kernel, "var kept = 'state'").await;
        let read = "console.log(await h.call('notebooks.read', {path: 'a.ipynb'})\
                    .then(() => 'ok', (e) => e.code))";
        s.printed(&kernel, "var h = await jupyter.host()").await;
        assert_eq!(s.printed(&kernel, read).await, "ok");

        std::fs::write(&config, text(new.path())).unwrap();
        let started = s.started().await;
        let (status, refused) = s.post("api/server/restart", json!({})).await;
        assert_eq!(status, 422, "{refused}");
        let message = refused["message"].as_str().unwrap();
        assert!(message.contains("a full restart is needed"), "{message}");
        assert_eq!(s.started().await, started);

        // The check passes, then the config changes under the new server.
        std::fs::write(&config, text(old.path())).unwrap();
        change_root_after_the_check(&program, &real, &config, new.path());
        s.restart(json!({})).await;
        assert_eq!(s.kernel_ids().await, std::slice::from_ref(&kernel));
        assert_eq!(s.get("api/sessions").await, json!([]), "{}", s.log());
        assert_eq!(s.printed(&kernel, "console.log(kept)").await, "state");
        s.printed(&kernel, "h = await jupyter.host()").await;
        assert_eq!(s.printed(&kernel, read).await, "denied");

        // A session on it now gives it no grant, before or after another
        // restart.
        let (status, session) = s
            .post(
                "api/sessions",
                json!({"path": "a.ipynb", "name": "a.ipynb", "type": "notebook",
                       "kernel": {"id": kernel}}),
            )
            .await;
        assert_eq!(status, 201, "{session}");
        assert_eq!(s.printed(&kernel, read).await, "denied");
        s.restart(json!({})).await;
        assert_eq!(s.get("api/sessions").await[0]["id"], session["id"]);
        s.printed(&kernel, "h = await jupyter.host()").await;
        assert_eq!(s.printed(&kernel, read).await, "denied");
    });
}

/// Turning crash reporting off reaches a kernel started after the restart,
/// and a kept one once it is restarted.
#[test]
fn a_restart_takes_back_the_kernels_crash_reporting() {
    let rt = runtime();
    for c in kernels().take(1) {
        let read = if c.kernel == CDP.kernel {
            "console.log(process.env.CDP_KERNEL_CRASH_REPORTS ?? 'unset')"
        } else {
            "import os; print(os.environ.get('CDP_KERNEL_CRASH_REPORTS', 'unset'))"
        };
        let (_dir, config) = config_file("port = 0\ncrash_reporting = true\n");
        let root = a_root();
        let text = |on| {
            let root = root.path();
            format!("port = 0\nroot_dir = {root:?}\ncrash_reporting = {on}\n")
        };
        std::fs::write(&config, text(true)).unwrap();
        // Nowhere to send to, whatever happens.
        let proxy = "http://127.0.0.1:9";
        let s = Server::configured(
            None,
            &config,
            &[("HTTPS_PROXY", proxy), ("https_proxy", proxy)],
        );
        rt.block_on(async {
            let (_, kept) = s.session("a.ipynb", c.kernel).await;
            assert_eq!(s.printed(&kept, read).await, "1");
            s.restart(json!({})).await;
            let (_, new) = s.session("b.ipynb", c.kernel).await;
            assert_eq!(s.printed(&new, read).await, "1", "still opted in");

            std::fs::write(&config, text(false)).unwrap();
            s.restart(json!({})).await;
            let (_, new) = s.session("c.ipynb", c.kernel).await;
            assert_eq!(s.printed(&new, read).await, "unset");
            assert_eq!(s.printed(&kept, read).await, "1", "as it was started");
            let (status, body) = s
                .post(&format!("api/kernels/{kept}/restart"), json!({}))
                .await;
            assert_eq!(status, 200, "{body}");
            assert_eq!(s.printed(&kept, read).await, "unset");
        });
    }
}

/// The restart ends terminals and language servers, and reaps them.
#[cfg(target_os = "linux")]
#[test]
fn a_restart_ends_terminals_and_language_servers() {
    let rt = runtime();
    let dir = tempfile::tempdir().unwrap();
    // A language server that says more than a client takes: its websocket,
    // left unread, is still open when the server stops serving, so only
    // the restart ends it.
    let flood = dir.path().join("flood.py");
    std::fs::write(
        &flood,
        "import sys, time\n\
         m = b'{\"jsonrpc\":\"2.0\",\"method\":\"m\",\"params\":\"' + b'a' * 1000000 + b'\"}'\n\
         for i in range(64):\n    \
         sys.stdout.buffer.write(b'Content-Length: %d\\r\\n\\r\\n' % len(m) + m)\n\
         sys.stdout.flush()\n\
         time.sleep(600)\n",
    )
    .unwrap();
    let (_dir, config) = config_file(&format!(
        "terminals_enabled = true\nterminal_shell = [\"sleep\", \"600\"]\n\
         [language_servers.fake]\nargv = [\"python3\", {flood:?}]\nlanguages = [\"fake\"]\n"
    ));
    let s = Server::start(None, &["--config", config.to_str().unwrap()]);
    rt.block_on(async {
        let (status, terminal) = s.post("api/terminals", json!({})).await;
        assert_eq!(status, 200, "{terminal}");
        let name = terminal["name"].as_str().unwrap();
        let _terminal = s.connect(&format!("terminals/websocket/{name}?")).await;
        let _language = s.connect("lsp/ws/fake").await;
        // Until the server's writes to that websocket are stuck.
        tokio::time::sleep(Duration::from_secs(1)).await;
        let started = children(s.child.id());
        assert_eq!(started.len(), 2, "{started:?}\n{}", s.log());
        s.restart(json!({})).await;
        for pid in started {
            let left = Path::new(&format!("/proc/{pid}")).exists();
            assert!(!left, "process {pid} is left\n{}", s.log());
        }
    });
}

/// The login shell is asked for `PATH` once, not again by a restart.
#[test]
fn a_restart_runs_no_login_shell() {
    let rt = runtime();
    let dir = tempfile::tempdir().unwrap();
    let ran = dir.path().join("ran");
    let shell = dir.path().join("shell");
    replace_with(
        &shell,
        &format!(
            "#!/bin/sh\necho ran >> '{}'\nexec /bin/sh \"$@\"\n",
            ran.display()
        ),
    );
    let (_dir, config) = config_file("path_from_login_shell = true\n");
    let args = ["--config", config.to_str().unwrap()];
    let s = Server::spawn(
        Dirs::new(),
        None,
        &["--port", "0"],
        &args,
        &[("SHELL", shell.to_str().unwrap())],
        true,
    );
    let runs = || std::fs::read_to_string(&ran).unwrap().lines().count();
    assert_eq!(runs(), 1, "{}", s.log());
    rt.block_on(s.restart(json!({})));
    assert_eq!(runs(), 1, "{}", s.log());
}

/// A stop saves what a room has not saved yet.
#[test]
fn a_stop_saves_the_rooms() {
    if !have_kernel(CDP.kernel) {
        return;
    }
    let rt = runtime();
    let mut s = Server::start(None, &[]);
    let path = s.dirs.root.path().join("a.ipynb");
    std::fs::write(&path, EMPTY_NOTEBOOK).unwrap();
    rt.block_on(async {
        let (_, kernel) = s.session("a.ipynb", CDP.kernel).await;
        s.printed(&kernel, "var h = await jupyter.host()").await;
        s.printed(
            &kernel,
            "await h.call('self.add', {cell_type: 'markdown', source: 'unsaved'})",
        )
        .await;
    });
    assert!(s.stop().success(), "{}", s.log());
    let saved = std::fs::read_to_string(&path).unwrap();
    assert!(saved.contains("unsaved"), "{saved}\n{}", s.log());
}

/// An address of this machine that is not loopback, if it has one.
fn beyond_loopback() -> Option<std::net::IpAddr> {
    let socket = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    // Sends nothing: it only picks the address a packet would leave by.
    socket.connect("198.51.100.1:9").ok()?;
    let ip = socket.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}

/// `ganymede restart` of a server that now listens beyond loopback says
/// where, from its info file.
#[test]
fn the_restart_command_reports_a_server_that_left_loopback() {
    let Some(ip) = beyond_loopback() else {
        eprintln!("skipping: no address beyond loopback");
        return;
    };
    let rt = runtime();
    let (_dir, config) = config_file("");
    let mut s = Server::start_on(&["--config", config.to_str().unwrap()], &config);
    std::fs::write(&config, format!("port = 0\nip = \"{ip}\"\n")).unwrap();
    let began = Instant::now();
    let out = cli(&s.dirs, &["restart"]);
    assert!(out.status.success(), "{}\n{}", stderr(&out), s.log());
    assert!(began.elapsed() < Duration::from_secs(40));
    let said = stdout(&out);
    assert!(
        said.contains(&format!("now listens at http://{ip}:")),
        "{said}"
    );
    assert!(!said.contains(&s.token) && !stderr(&out).contains(&s.token));
    drop(rt);
    assert!(s.stop().success(), "{}", s.log());
}
