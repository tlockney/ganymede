//! Kernels kept across a real `exec` (#1306). This binary is all three
//! parts: the runner, each image of the host (`HANDOFF_STAGE=name:n`), and
//! the kernel (`HANDOFF_STAGE=kernel`), a process that speaks ZeroMQ and
//! holds a counter. It has its own `main` so that a host can fork kernels
//! from the main thread, as `ganymede serve` would.

#[cfg(not(unix))]
fn main() {}

#[cfg(unix)]
fn main() {
    unix::main()
}

#[cfg(unix)]
mod unix {
    use ganymede_api::{
        KernelManager, KernelManagerConfig, KernelState, SessionCreate, SessionManager,
        SessionState, StaticKernelspecs, ZmqTransportFactory,
    };
    use ganymede_kernel_host::handoff;
    use ganymede_kernel_host::protocol::content::ExecuteRequest;
    use ganymede_kernel_host::protocol::{wire, Channel, ConnectionInfo, Message};
    use ganymede_kernel_host::{InterruptMode, Kernelspec, SubprocessProvisioner};
    use serde::{Deserialize, Serialize};
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    const STAGE: &str = "HANDOFF_STAGE";
    const DIR: &str = "HANDOFF_DIR";
    /// The longest any one poll or scenario waits.
    const LIMIT: Duration = Duration::from_secs(60);

    pub fn main() {
        match std::env::var(STAGE).ok().as_deref() {
            None => run_scenarios(),
            Some("kernel") => fake_kernel(Path::new(&std::env::args().nth(1).unwrap())),
            Some(stage) => host(stage),
        }
    }

    fn run_scenarios() {
        let args: Vec<String> = std::env::args().skip(1).collect();
        if args.iter().any(|a| a == "--list") {
            return;
        }
        let filters: Vec<&String> = args.iter().filter(|a| !a.starts_with('-')).collect();
        for name in ["kept", "busy", "exit", "gone", "died", "failed"] {
            if !filters.is_empty() && !filters.iter().any(|f| name.contains(f.as_str())) {
                continue;
            }
            scenario(name);
            println!("test handoff::{name} ... ok");
        }
    }

    fn scenario(name: &str) {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("out");
        let file = std::fs::File::create(&out).unwrap();
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .env(STAGE, format!("{name}:1"))
            .env(DIR, dir.path())
            .stdout(file.try_clone().unwrap())
            .stderr(file)
            .spawn()
            .unwrap();
        let deadline = Instant::now() + LIMIT * 2;
        let status = loop {
            if let Some(status) = child.try_wait().unwrap() {
                break Some(status);
            }
            if Instant::now() > deadline {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            std::thread::sleep(Duration::from_millis(20));
        };
        let said = std::fs::read_to_string(&out).unwrap_or_default();
        assert!(
            status.is_some_and(|s| s.success()) && dir.path().join("done").exists(),
            "scenario {name} failed ({status:?}):\n{said}"
        );
        if name == "exit" && cfg!(target_os = "linux") {
            let pid = std::fs::read_to_string(dir.path().join("pid")).unwrap();
            let pid: u32 = pid.parse().unwrap();
            let end = Instant::now() + LIMIT;
            while running(pid) {
                assert!(Instant::now() < end, "kernel {pid} outlived its host");
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }

    // ----- the host ------------------------------------------------------

    fn host(stage: &str) {
        let (name, n) = stage.split_once(':').unwrap();
        let n: u32 = n.parse().unwrap();
        let dir = PathBuf::from(std::env::var_os(DIR).unwrap());
        let run = || {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap()
                .block_on(async {
                    match (name, n) {
                        ("kept", 1) => kept_launch(&dir).await,
                        ("kept", 2) => kept_adopt(&dir).await,
                        ("kept", 3) => kept_again(&dir).await,
                        ("kept", 4) => kept_crash(&dir).await,
                        ("busy", 1) => busy_launch(&dir).await,
                        ("busy", 2) => busy_adopt(&dir).await,
                        ("busy", 3) => busy_stop(&dir).await,
                        ("exit", 1) => exit_launch(&dir, "exit:2").await,
                        ("exit", 2) => exit_adopt(&dir).await,
                        ("gone", 1) => exit_launch(&dir, "gone:2").await,
                        ("gone", 2) => gone_adopt(&dir).await,
                        ("died", 1) => died_launch(&dir).await,
                        ("died", 2) => died_adopt(&dir).await,
                        ("failed", 1) => failed_exec(&dir).await,
                        other => panic!("no stage {other:?}"),
                    }
                })
        };
        // The first image forks from a thread of its own, as a server that
        // was not built for this would; later ones from the main thread,
        // except `exit:2` and `gone:2`, which check what happens without
        // that.
        if n == 1 || name == "exit" || name == "gone" {
            run();
        } else {
            handoff::host_kernels_on_this_thread(run).unwrap();
        }
        std::fs::write(dir.join("done"), "").unwrap();
    }

    /// What one image leaves for the next.
    #[derive(Serialize, Deserialize)]
    struct Saved {
        kernels: Vec<KernelState>,
        sessions: Vec<SessionState>,
        /// Whatever the stage wants to check against.
        ids: Vec<String>,
        pids: Vec<u32>,
        /// Each kernel's pipes, in the order of `ids`, and what was
        /// inheritable before there were kernels (`died`).
        #[serde(default)]
        pipes: Vec<Vec<String>>,
        #[serde(default)]
        inherited: Vec<String>,
    }

    /// What each fd of this process above the standard streams names, and
    /// whether an `exec` would keep it. Empty where there is no `/proc`.
    fn open_fds() -> Vec<(i32, String, bool)> {
        let Ok(dir) = std::fs::read_dir("/proc/self/fd") else {
            return Vec::new();
        };
        // Collected first, so the directory's own fd is closed again.
        let fds: Vec<i32> = dir
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok())
            .collect();
        fds.into_iter()
            .filter(|&fd| fd > 2)
            .filter_map(|fd| {
                // SAFETY: F_GETFD only reads the fd's flags.
                let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
                let name = std::fs::read_link(format!("/proc/self/fd/{fd}")).ok()?;
                Some((
                    fd,
                    name.to_string_lossy().into_owned(),
                    flags >= 0 && flags & libc::FD_CLOEXEC == 0,
                ))
            })
            .collect()
    }

    fn inheritable() -> Vec<String> {
        let mut names: Vec<String> = open_fds()
            .into_iter()
            .filter_map(|(_, name, kept)| kept.then_some(name))
            .collect();
        names.sort();
        names
    }

    /// The pipes a kernel's handoff names.
    fn pipes(kernel: &KernelState) -> Vec<String> {
        let process = &kernel.process.process;
        [process.stdout, process.stderr]
            .into_iter()
            .flatten()
            .filter_map(|fd| std::fs::read_link(format!("/proc/self/fd/{fd}")).ok())
            .map(|name| name.to_string_lossy().into_owned())
            .collect()
    }

    fn load(dir: &Path) -> Saved {
        serde_json::from_slice(&std::fs::read(dir.join("state.json")).unwrap()).unwrap()
    }

    /// Hand off everything and exec stage `next`. Never returns.
    async fn exec_to(dir: &Path, next: &str, host: &Host, ids: Vec<String>, pids: Vec<u32>) {
        let handed = host.m.hand_off();
        assert!(handed.left.is_empty(), "{:?}", handed.left);
        let saved = Saved {
            kernels: handed.kernels,
            sessions: host.s.hand_off(),
            ids,
            pids,
            pipes: Vec::new(),
            inherited: Vec::new(),
        };
        std::fs::write(dir.join("state.json"), serde_json::to_vec(&saved).unwrap()).unwrap();
        let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
        cmd.env(STAGE, next);
        let e = handoff::exec(cmd, handed.pipes).await;
        panic!("exec: {e}");
    }

    struct Host {
        m: Arc<KernelManager>,
        s: SessionManager,
    }

    fn spec(dir: &Path) -> Kernelspec {
        Kernelspec {
            name: "counter".into(),
            resource_dir: dir.join("spec"),
            gateway: false,
            argv: vec![
                std::env::current_exe()
                    .unwrap()
                    .to_string_lossy()
                    .into_owned(),
                "{connection_file}".into(),
            ],
            display_name: "Counter".into(),
            language: "none".into(),
            interrupt_mode: InterruptMode::Signal,
            env: [(STAGE.to_string(), "kernel".to_string())].into(),
            metadata: Default::default(),
            extra: Default::default(),
        }
    }

    fn manager(dir: &Path, startup: Duration, restart_limit: u32) -> Host {
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![spec(dir)])),
            Arc::new(SubprocessProvisioner {
                runtime_dir: dir.join("runtime"),
                ip: "127.0.0.1".into(),
            }),
            Arc::new(ZmqTransportFactory),
            KernelManagerConfig {
                startup_timeout: startup,
                shutdown_grace: Duration::from_secs(2),
                quiet: true,
                restart_limit,
                root_dir: dir.to_path_buf(),
                ..Default::default()
            },
        ));
        Host {
            s: SessionManager::new(m.clone()),
            m,
        }
    }

    impl Host {
        async fn start(&self) -> String {
            let k = self
                .m
                .start_with_env(
                    Some("counter"),
                    Some("sub"),
                    Some("named".into()),
                    vec![("MARK".into(), "kept".into())],
                )
                .await
                .unwrap();
            self.m.wait_started(&k.id).await.unwrap();
            k.id
        }

        async fn session(&self, path: &str, kernel: &str) -> String {
            self.s
                .create(SessionCreate {
                    path: path.into(),
                    kernel: ganymede_api::sessions::KernelRef {
                        id: Some(kernel.into()),
                        name: None,
                    },
                    ..Default::default()
                })
                .await
                .unwrap()
                .id
        }

        fn pid(&self, id: &str) -> u32 {
            self.m.get(id).unwrap().session().pid().unwrap()
        }

        /// Run a cell and return the reply's status and what it streamed.
        async fn run(&self, id: &str, code: &str) -> (String, String) {
            let session = self.m.get(id).unwrap().session();
            let done = session
                .execute(ExecuteRequest::new(code), LIMIT)
                .await
                .unwrap();
            let text = done
                .outputs
                .iter()
                .filter_map(|m| m.content["text"].as_str())
                .collect();
            let status = done.reply.content["status"].as_str().unwrap().to_string();
            (status, text)
        }

        async fn out(&self, id: &str, code: &str) -> String {
            self.run(id, code).await.1
        }

        /// Send a cell without waiting for it, and wait until it runs.
        async fn start_cell(&self, id: &str, code: &str) -> tokio::task::JoinHandle<String> {
            let session = self.m.get(id).unwrap().session();
            let code = code.to_string();
            let cell = tokio::spawn(async move {
                let done = session.execute(ExecuteRequest::new(code), LIMIT).await;
                done.unwrap().reply.content["status"]
                    .as_str()
                    .unwrap()
                    .to_string()
            });
            until("the cell to run", || {
                self.m.model(id).unwrap().execution_state == "busy"
            })
            .await;
            cell
        }

        fn log(&self, id: &str) -> Vec<(u64, String, String)> {
            let log = self.m.log(id, None, usize::MAX).unwrap();
            log.lines
                .into_iter()
                .map(|l| (l.seq, l.source, l.text))
                .collect()
        }

        fn logged(&self, id: &str, text: &str) -> bool {
            self.log(id).iter().any(|l| l.2.contains(text))
        }

        fn connection_file(&self, dir: &Path, id: &str) -> PathBuf {
            dir.join("runtime").join(format!("kernel-{id}.json"))
        }
    }

    async fn until(what: &str, mut done: impl FnMut() -> bool) {
        let end = Instant::now() + LIMIT;
        while !done() {
            assert!(Instant::now() < end, "timed out waiting for {what}");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// Alive and not a zombie.
    fn running(pid: u32) -> bool {
        // SAFETY: signal 0 only checks that the process exists.
        if unsafe { libc::kill(pid as i32, 0) } != 0 {
            return false;
        }
        match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            Ok(stat) => !stat
                .rsplit_once(')')
                .is_some_and(|(_, rest)| rest.trim_start().starts_with('Z')),
            Err(_) => !cfg!(target_os = "linux"),
        }
    }

    fn number(text: &str, key: &str) -> u32 {
        let rest = text.split_once(&format!("{key}=")).unwrap().1;
        rest.split_whitespace().next().unwrap().parse().unwrap()
    }

    // ----- kept: state, output, restarts, a second handoff -----------------

    async fn kept_launch(dir: &Path) {
        let host = manager(dir, LIMIT, 5);
        let id = host.start().await;
        let other = host.start().await;
        let session = host.session("sub/nb.ipynb", &id).await;
        assert_eq!(number(&host.out(&id, "incr").await, "count"), 1);
        assert_eq!(number(&host.out(&id, "incr").await, "count"), 2);
        host.run(&id, "print before").await;
        until("the line in the log", || host.logged(&id, "before-err")).await;
        let background = number(&host.out(&other, "background").await, "background");
        let kernel = host.m.get(&id).unwrap();
        kernel.record_execution_start("done", None, None, None);
        kernel.finish_execution("done", ganymede_api::ExecutionStatus::Ok);
        kernel.record_execution_start("running", None, None, None);

        // A failed exec leaves everything as it was.
        let handed = host.m.hand_off();
        assert_eq!(handed.pipes.len(), 4);
        let before = inheritable();
        let open = open_fds().len();
        let here = std::env::current_dir().unwrap();
        let mut cmd = std::process::Command::new(dir.join("no-such-program"));
        cmd.current_dir(dir.join("sub"));
        let e = handoff::exec(cmd, handed.pipes).await;
        assert_eq!(e.kind(), std::io::ErrorKind::NotFound, "{e}");
        assert_eq!(std::env::current_dir().unwrap(), here);
        assert_eq!(inheritable(), before);
        if cfg!(target_os = "linux") {
            assert_eq!(open_fds().len(), open - 4, "the duplicates stayed open");
        }
        // SAFETY: an all-zero `sigaction` is a valid place to write one, and
        // a null new action only reads.
        let sigpipe = unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            libc::sigaction(libc::SIGPIPE, std::ptr::null(), &mut action);
            action.sa_sigaction
        };
        assert_eq!(sigpipe, libc::SIG_IGN, "exec left SIGPIPE reset");
        assert_eq!(number(&host.out(&id, "incr").await, "count"), 3);

        let pids = vec![host.pid(&id), host.pid(&other), background];
        exec_to(dir, "kept:2", &host, vec![id, other, session], pids).await;
    }

    async fn kept_adopt(dir: &Path) {
        let saved = load(dir);
        let [id, other, session] = &saved.ids[..] else {
            panic!()
        };
        let host = manager(dir, LIMIT, 5);
        let old_last = saved
            .kernels
            .iter()
            .find(|k| &k.id == id)
            .unwrap()
            .log_last_seq;
        let mut adopted = host.m.adopt(saved.kernels).await;
        adopted.sort();
        let mut both = vec![id.clone(), other.clone()];
        both.sort();
        assert_eq!(adopted, both);
        assert_eq!(host.s.adopt(saved.sessions), std::slice::from_ref(session));
        host.m.wait_started(id).await.unwrap();
        host.m.wait_started(other).await.unwrap();
        assert_eq!(host.m.model(id).unwrap().execution_state, "idle");
        assert_eq!(host.pid(id), saved.pids[0]);
        assert_eq!(host.session("sub/nb.ipynb", id).await, *session);
        assert_eq!(host.s.get(session).unwrap().kernel.id, *id);
        let kernel = host.m.get(id).unwrap();
        assert_eq!(kernel.spec.name, "counter");
        assert_eq!(kernel.spec.resource_dir, dir.join("spec"));
        assert_eq!(kernel.notebook().as_deref(), Some("sub/nb.ipynb"));

        let out = host.out(id, "incr").await;
        assert_eq!(number(&out, "count"), 4);
        assert_eq!(number(&out, "pid"), saved.pids[0]);

        host.run(id, "print after").await;
        until("the lines written after the exec", || {
            host.logged(id, "after-out") && host.logged(id, "after-err")
        })
        .await;
        let log = host.log(id);
        let at = |text: &str| log.iter().position(|l| l.2.contains(text)).unwrap();
        assert!(at("before-err") < at("kept running while the server restarted"));
        assert!(at("kept running while the server restarted") < at("after-err"));
        assert!(log.windows(2).all(|w| w[1].0 == w[0].0 + 1), "{log:?}");
        assert!(log[at("after-err")].0 > old_last);

        use ganymede_api::ExecutionStatus::{Aborted, Ok};
        let records: Vec<_> = host
            .m
            .kernel_executions(id, 10)
            .unwrap()
            .into_iter()
            .map(|r| (r.execution_id, r.status))
            .collect();
        assert_eq!(records, [("running".into(), Aborted), ("done".into(), Ok)]);
        kernel.record_execution_start("new", None, None, None);
        assert_eq!(host.m.executions(1)[0].execution_id, "new");
        kernel.finish_execution("new", ganymede_api::ExecutionStatus::Ok);

        assert!(host.m.busy().is_empty());
        let cell = host.start_cell(id, "sleep").await;
        assert_eq!(host.m.busy(), std::slice::from_ref(id));
        host.m.interrupt(id).await.unwrap();
        assert_eq!(cell.await.unwrap(), "error");

        assert!(running(saved.pids[2]));
        host.m.shutdown(other).await.unwrap();
        until("the kernel's group to go", || {
            !running(saved.pids[1]) && !running(saved.pids[2])
        })
        .await;
        assert!(!host.connection_file(dir, other).exists());

        until("the kernel to be idle", || host.m.busy().is_empty()).await;
        let pids = vec![host.pid(id)];
        exec_to(dir, "kept:3", &host, vec![id.clone()], pids).await;
    }

    async fn kept_again(dir: &Path) {
        let saved = load(dir);
        let id = &saved.ids[0];
        let host = manager(dir, LIMIT, 5);
        assert_eq!(host.m.adopt(saved.kernels).await, std::slice::from_ref(id));
        host.s.adopt(saved.sessions);
        host.m.wait_started(id).await.unwrap();
        assert_eq!(host.pid(id), saved.pids[0]);
        assert_eq!(number(&host.out(id, "incr").await, "count"), 5);

        let check = |shown: String| {
            let cwd = std::fs::canonicalize(dir.join("sub")).unwrap();
            assert_eq!(
                shown,
                format!("mark=kept cwd={} session=named", cwd.display())
            );
        };
        host.m.restart(id).await.unwrap();
        let restarted = host.pid(id);
        assert_ne!(restarted, saved.pids[0]);
        check(host.out(id, "show").await);
        until("the old process to go", || !running(saved.pids[0])).await;
        host.m.shutdown(id).await.unwrap();

        // An adopted kernel that crashes is restarted: from a third image.
        let id = host.start().await;
        exec_to(dir, "kept:4", &host, vec![id.clone()], vec![host.pid(&id)]).await;
    }

    async fn kept_crash(dir: &Path) {
        let saved = load(dir);
        let id = &saved.ids[0];
        let host = manager(dir, LIMIT, 5);
        assert_eq!(host.m.adopt(saved.kernels).await, std::slice::from_ref(id));
        host.m.wait_started(id).await.unwrap();
        let session = host.m.get(id).unwrap().session();
        let exit = session.message("execute_request", &ExecuteRequest::new("exit 7"));
        session.send(Channel::Shell, exit).await.unwrap();
        until("the restart", || {
            host.logged(id, "exited with code 7") && host.logged(id, "restarting it (1/5)")
        })
        .await;
        host.m.wait_started(id).await.unwrap();
        assert_ne!(host.pid(id), saved.pids[0]);
        assert_eq!(number(&host.out(id, "incr").await, "count"), 1);
        assert!(host.out(id, "show").await.starts_with("mark=kept "));
        let pid = host.pid(id);
        host.m.shutdown(id).await.unwrap();
        until("the kernel to go", || !running(pid)).await;
        assert!(!host.connection_file(dir, id).exists());
    }

    // ----- busy: adopted in the middle of a long cell ----------------------

    async fn busy_launch(dir: &Path) {
        let host = manager(dir, LIMIT, 5);
        let id = host.start().await;
        host.run(&id, "incr").await;
        let _cell = host
            .start_cell(&id, &format!("wait {}", dir.join("release").display()))
            .await;
        assert_eq!(host.m.busy(), std::slice::from_ref(&id));
        let pid = host.pid(&id);
        exec_to(dir, "busy:2", &host, vec![id], vec![pid]).await;
    }

    async fn busy_adopt(dir: &Path) {
        let saved = load(dir);
        let id = &saved.ids[0];
        let host = manager(dir, Duration::from_secs(1), 5);
        assert_eq!(host.m.adopt(saved.kernels).await, std::slice::from_ref(id));
        // Listed at once, and left alone past the startup timeout.
        assert_eq!(host.m.list().len(), 1);
        until("the first nudge to time out", || {
            host.logged(id, "has not answered yet")
        })
        .await;
        assert_eq!(host.m.model(id).unwrap().execution_state, "busy");
        assert_eq!(host.m.busy(), std::slice::from_ref(id));
        assert_eq!(host.pid(id), saved.pids[0]);
        assert!(running(saved.pids[0]));
        std::fs::write(dir.join("release"), "").unwrap();
        host.m.wait_started(id).await.unwrap();
        assert_eq!(host.m.model(id).unwrap().execution_state, "idle");
        let out = host.out(id, "incr").await;
        assert_eq!(number(&out, "count"), 2);
        assert_eq!(number(&out, "pid"), saved.pids[0]);

        let second = host.start().await;
        let never = format!("wait {}", dir.join("never").display());
        let _a = host.start_cell(id, &never).await;
        let _b = host.start_cell(&second, &never).await;
        let pids = vec![host.pid(id), host.pid(&second)];
        exec_to(dir, "busy:3", &host, vec![id.clone(), second], pids).await;
    }

    async fn busy_stop(dir: &Path) {
        let saved = load(dir);
        let [stop, restart] = &saved.ids[..] else {
            panic!()
        };
        // The first nudge outlasts the test, so only being asked ends it.
        let host = manager(dir, LIMIT * 10, 5);
        assert_eq!(host.m.adopt(saved.kernels).await.len(), 2);
        let started = Instant::now();
        host.m.shutdown(stop).await.unwrap();
        host.m.restart(restart).await.unwrap();
        assert!(started.elapsed() < Duration::from_secs(30));
        until("both processes to go", || {
            !running(saved.pids[0]) && !running(saved.pids[1])
        })
        .await;
        assert!(!host.connection_file(dir, stop).exists());
        assert_eq!(number(&host.out(restart, "incr").await, "count"), 1);
        host.m.shutdown_all().await;
    }

    // ----- exit: the host goes away without shutting down ------------------

    async fn exit_launch(dir: &Path, next: &str) {
        let host = manager(dir, LIMIT, 5);
        let id = host.start().await;
        let pid = host.pid(&id);
        exec_to(dir, next, &host, vec![id], vec![pid]).await;
    }

    async fn exit_adopt(dir: &Path) {
        let saved = load(dir);
        let id = &saved.ids[0];
        let host = manager(dir, LIMIT, 5);
        assert_eq!(host.m.adopt(saved.kernels).await, std::slice::from_ref(id));
        host.m.wait_started(id).await.unwrap();

        // This image does not fork from its main thread, so on Linux a
        // second exec would kill the adopted kernel: it is refused.
        if cfg!(target_os = "linux") {
            let cmd = std::process::Command::new(std::env::current_exe().unwrap());
            let e = handoff::exec(cmd, host.m.hand_off().pipes).await;
            assert!(e.to_string().contains("host_kernels_on_this_thread"), "{e}");
            assert!(handoff::host_kernels_on_this_thread(|| ()).is_err());
            assert_eq!(number(&host.out(id, "incr").await, "count"), 1);
        }

        std::fs::write(dir.join("pid"), host.pid(id).to_string()).unwrap();
        std::fs::write(dir.join("done"), "").unwrap();
        std::process::exit(0);
    }

    // ----- gone: an exec is allowed once no adopted kernel is left ----------

    async fn gone_adopt(dir: &Path) {
        let saved = load(dir);
        let id = &saved.ids[0];
        let host = manager(dir, LIMIT, 5);
        assert_eq!(host.m.adopt(saved.kernels).await, std::slice::from_ref(id));
        host.m.wait_started(id).await.unwrap();
        let missing = || std::process::Command::new(dir.join("no-such-program"));
        if cfg!(target_os = "linux") {
            let e = handoff::exec(missing(), Vec::new()).await;
            assert!(e.to_string().contains("host_kernels_on_this_thread"), "{e}");
        }
        // Shutting down waits for the process, so it is reaped by now.
        host.m.shutdown(id).await.unwrap();
        let e = handoff::exec(missing(), Vec::new()).await;
        assert_eq!(e.kind(), std::io::ErrorKind::NotFound, "{e}");
    }

    // ----- died: kernels that end between the two images -------------------

    async fn died_launch(dir: &Path) {
        let inherited = inheritable();
        // No restarts: a new process would not be in the handoff.
        let host = manager(dir, LIMIT, 0);
        let mut ids = Vec::new();
        for i in 0..4 {
            let id = host.start().await;
            host.session(&format!("{i}.ipynb"), &id).await;
            ids.push(id);
        }
        let pids: Vec<u32> = ids.iter().map(|id| host.pid(id)).collect();
        let handed = host.m.hand_off();
        let of = |id: &String| pipes(handed.kernels.iter().find(|k| &k.id == id).unwrap());
        let saved = Saved {
            pipes: ids.iter().map(of).collect(),
            kernels: handed.kernels,
            sessions: host.s.hand_off(),
            ids: ids.clone(),
            pids: pids.clone(),
            inherited,
        };
        std::fs::write(dir.join("state.json"), serde_json::to_vec(&saved).unwrap()).unwrap();
        // The third can't be taken over: its connection file is gone.
        std::fs::remove_file(host.connection_file(dir, &ids[2])).unwrap();
        // The first dies and is reaped before the exec.
        // SAFETY: `kill` takes no pointers.
        unsafe { libc::kill(pids[0] as i32, libc::SIGKILL) };
        until("the reap", || host.m.list().len() == 3).await;
        // Whatever it had open is free now: opening more reuses the numbers.
        let _churn: Vec<std::fs::File> = (0..64)
            .map(|_| std::fs::File::open("/dev/null").unwrap())
            .collect();
        let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
        cmd.env(STAGE, "died:2");
        let e = handoff::exec(cmd, handed.pipes).await;
        panic!("exec: {e}");
    }

    async fn died_adopt(dir: &Path) {
        let saved = load(dir);
        let [reaped, zombie, unreadable, kept] = &saved.ids[..] else {
            panic!()
        };
        // The exec kept the kernels' pipes and nothing else.
        if cfg!(target_os = "linux") {
            let mut expected: Vec<String> = saved.inherited.clone();
            expected.extend(saved.pipes.iter().flatten().cloned());
            expected.sort();
            assert_eq!(inheritable(), expected);
        }
        let by_id = |id: &String| saved.pids[saved.ids.iter().position(|i| i == id).unwrap()];
        // The second dies now, so it is exited but not reaped.
        // SAFETY: `kill` takes no pointers.
        unsafe { libc::kill(by_id(zombie) as i32, libc::SIGKILL) };
        // SAFETY: an all-zero `siginfo_t` is a valid place to write one;
        // WNOWAIT leaves the child to be reaped.
        unsafe {
            let mut info: libc::siginfo_t = std::mem::zeroed();
            let rc = libc::waitid(
                libc::P_PID,
                by_id(zombie) as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOWAIT,
            );
            assert_eq!(rc, 0);
        }
        let host = manager(dir, LIMIT, 0);
        let kernels = saved.kernels.clone();
        assert_eq!(host.m.adopt(kernels).await, std::slice::from_ref(kept));
        assert_eq!(host.s.adopt(saved.sessions.clone()).len(), 1);
        for id in [reaped, zombie, unreadable] {
            assert!(host.m.get(id).is_err());
            assert!(host.logged(id, "could not keep the kernel"));
            assert!(!host.connection_file(dir, id).exists());
        }
        assert!(host.logged(unreadable, "No such file"));
        assert!(!running(by_id(unreadable)), "left running");
        let open: Vec<String> = open_fds().into_iter().map(|(_, name, _)| name).collect();
        for pipe in saved.pipes[..3].iter().flatten() {
            assert!(!open.contains(pipe), "{pipe} is still open");
        }
        host.m.wait_started(kept).await.unwrap();
        assert_eq!(number(&host.out(kept, "incr").await, "count"), 1);
        host.m.shutdown_all().await;
    }

    // ----- failed: an exec that fails leaves kernels that can be stopped ---

    async fn failed_exec(dir: &Path) {
        let host = manager(dir, LIMIT, 5);
        let id = host.start().await;
        let pid = host.pid(&id);
        let cmd = std::process::Command::new(dir.join("no-such-program"));
        handoff::exec(cmd, host.m.hand_off().pipes).await;
        assert_eq!(number(&host.out(&id, "incr").await, "count"), 1);
        host.m.shutdown_all().await;
        until("the kernel to go", || !running(pid)).await;
        assert!(!host.connection_file(dir, &id).exists());
    }

    // ----- the kernel ------------------------------------------------------

    static INTERRUPTED: AtomicBool = AtomicBool::new(false);

    extern "C" fn interrupted(_: libc::c_int) {
        INTERRUPTED.store(true, Ordering::SeqCst);
    }

    fn fake_kernel(connection_file: &Path) {
        // SAFETY: the handler only stores to an atomic.
        unsafe {
            libc::signal(
                libc::SIGINT,
                interrupted as extern "C" fn(libc::c_int) as libc::sighandler_t,
            );
        }
        let info: ConnectionInfo =
            serde_json::from_slice(&std::fs::read(connection_file).unwrap()).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(serve_kernel(info));
    }

    // The `background` cell's child is meant to be left running.
    #[allow(clippy::zombie_processes)]
    async fn serve_kernel(info: ConnectionInfo) {
        use zeromq::{Socket, SocketRecv, SocketSend, ZmqMessage};
        let at = |port: u16| format!("tcp://{}:{port}", info.ip);
        let mut shell = zeromq::RouterSocket::new();
        let mut control = zeromq::RouterSocket::new();
        let mut stdin = zeromq::RouterSocket::new();
        let mut iopub = zeromq::PubSocket::new();
        let mut hb = zeromq::RepSocket::new();
        shell.bind(&at(info.shell_port)).await.unwrap();
        control.bind(&at(info.control_port)).await.unwrap();
        stdin.bind(&at(info.stdin_port)).await.unwrap();
        iopub.bind(&at(info.iopub_port)).await.unwrap();
        hb.bind(&at(info.hb_port)).await.unwrap();
        let signer = info.signer().unwrap();

        let (publish, mut published) = tokio::sync::mpsc::unbounded_channel::<ZmqMessage>();
        tokio::spawn(async move {
            while let Some(m) = published.recv().await {
                iopub.send(m).await.unwrap();
            }
        });
        tokio::spawn(async move {
            loop {
                let m = hb.recv().await.unwrap();
                hb.send(m).await.unwrap();
            }
        });
        let encode = |ids: &[bytes::Bytes], m: &Message| {
            ZmqMessage::try_from(wire::encode(&signer, ids, m).unwrap()).unwrap()
        };
        let say = |req: &Message, msg_type: &str, content: serde_json::Value| {
            let m = Message::reply_to(req, msg_type, &content);
            let topic = [bytes::Bytes::from(msg_type.to_string())];
            publish.send(encode(&topic, &m)).unwrap();
        };
        let kernel_info = serde_json::json!({
            "status": "ok", "protocol_version": "5.4",
            "implementation": "counter", "implementation_version": "0",
            "language_info": {"name": "none", "version": "0", "mimetype": "text/plain", "file_extension": ".txt"},
            "banner": "", "help_links": [],
        });

        let answer_control = async {
            loop {
                let frames = control.recv().await.unwrap().into_vec();
                let w = wire::decode(&signer, &frames).unwrap();
                let req = &w.message;
                let reply_type = req.msg_type().replace("_request", "_reply");
                let content = if req.msg_type() == "kernel_info_request" {
                    kernel_info.clone()
                } else {
                    serde_json::json!({"status": "ok"})
                };
                say(
                    req,
                    "status",
                    serde_json::json!({"execution_state": "busy"}),
                );
                let reply = Message::reply_to(req, &reply_type, &content);
                control.send(encode(&w.identities, &reply)).await.unwrap();
                say(
                    req,
                    "status",
                    serde_json::json!({"execution_state": "idle"}),
                );
                if req.msg_type() == "shutdown_request" {
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    std::process::exit(0);
                }
            }
        };

        let answer_shell = async {
            let mut count = 0u32;
            loop {
                let frames = shell.recv().await.unwrap().into_vec();
                let w = wire::decode(&signer, &frames).unwrap();
                let req = &w.message;
                say(
                    req,
                    "status",
                    serde_json::json!({"execution_state": "busy"}),
                );
                let mut content = kernel_info.clone();
                if req.msg_type() == "execute_request" {
                    let code = req.content["code"].as_str().unwrap().to_string();
                    let (word, rest) = code.split_once(' ').unwrap_or((&code, ""));
                    let mut status = "ok";
                    let text = match word {
                        "incr" => {
                            count += 1;
                            format!("count={count} pid={}", std::process::id())
                        }
                        "show" => format!(
                            "mark={} cwd={} session={}",
                            std::env::var("MARK").unwrap_or_default(),
                            std::env::current_dir().unwrap().display(),
                            std::env::var("JPY_SESSION_NAME").unwrap_or_default(),
                        ),
                        "print" => {
                            println!("{rest}-out");
                            eprintln!("{rest}-err");
                            String::new()
                        }
                        "background" => {
                            let child = std::process::Command::new("sleep")
                                .arg("120")
                                .stdout(std::process::Stdio::null())
                                .stderr(std::process::Stdio::null())
                                .spawn()
                                .unwrap();
                            format!("background={}", child.id())
                        }
                        "sleep" => {
                            INTERRUPTED.store(false, Ordering::SeqCst);
                            wait_for(|| INTERRUPTED.load(Ordering::SeqCst)).await;
                            status = "error";
                            String::new()
                        }
                        "wait" => {
                            wait_for(|| Path::new(rest).exists()).await;
                            String::new()
                        }
                        "exit" => std::process::exit(rest.parse().unwrap()),
                        other => panic!("no cell {other:?}"),
                    };
                    if !text.is_empty() {
                        say(
                            req,
                            "stream",
                            serde_json::json!({"name": "stdout", "text": text}),
                        );
                    }
                    content = serde_json::json!({"status": status, "execution_count": count});
                }
                let reply_type = req.msg_type().replace("_request", "_reply");
                let reply = Message::reply_to(req, &reply_type, &content);
                shell.send(encode(&w.identities, &reply)).await.unwrap();
                say(
                    req,
                    "status",
                    serde_json::json!({"execution_state": "idle"}),
                );
            }
        };
        tokio::join!(answer_control, answer_shell);
    }

    async fn wait_for(done: impl Fn() -> bool) {
        while !done() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}
