//! Kernels kept while the host replaces itself (#1306): see
//! [`ganymede_kernel_host::handoff`].

use super::*;
use crate::kernel_log::KernelLogLine;
use ganymede_kernel_host::handoff::KernelHandoff;
use ganymede_kernel_host::protocol::content::KernelInfoRequest;
use serde::{Deserialize, Serialize};
use std::os::fd::OwnedFd;

/// A kernel, as [`KernelManager::hand_off`] gives it to a new image of the
/// host. It holds the variables the kernel was started with, so keep it as
/// private as they are; its `Debug` output names them without their values.
#[derive(Clone, Serialize, Deserialize)]
pub struct KernelState {
    pub id: String,
    pub name: String,
    pub spec: Kernelspec,
    /// `spec.resource_dir` and `spec.gateway`, which `spec` does not
    /// serialize (nor its name, which is `name`).
    #[serde(default)]
    pub resource_dir: PathBuf,
    #[serde(default)]
    pub gateway: bool,
    #[serde(default)]
    pub started: String,
    #[serde(default)]
    pub cwd: Option<PathBuf>,
    #[serde(default)]
    pub session_name: Option<String>,
    #[serde(default)]
    pub env: Vec<(String, String)>,
    #[serde(default)]
    pub last_activity: String,
    #[serde(default)]
    pub notebook: Option<String>,
    #[serde(default)]
    pub log: Vec<KernelLogLine>,
    #[serde(default)]
    pub log_last_seq: u64,
    /// Execution records with their order across kernels.
    #[serde(default)]
    pub executions: Vec<(u64, KernelExecution)>,
    /// A client asked the kernel to exit, so its exit is not a crash.
    #[serde(default)]
    pub asked_to_exit: bool,
    pub process: KernelHandoff,
}

impl std::fmt::Debug for KernelState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let env: Vec<&String> = self.env.iter().map(|(name, _)| name).collect();
        let spec_env: Vec<&String> = self.spec.env.keys().collect();
        f.debug_struct("KernelState")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("argv", &self.spec.argv)
            .field("cwd", &self.cwd)
            .field("env", &env)
            .field("spec_env", &spec_env)
            .field("process", &self.process)
            .finish_non_exhaustive()
    }
}

/// What [`KernelManager::hand_off`] gives.
#[derive(Debug)]
pub struct HandOff {
    /// The state of each kernel that can be carried across an exec.
    pub kernels: Vec<KernelState>,
    /// The ids of those that can't.
    pub left: Vec<String>,
    /// The pipes the states name by number: hold them until they are passed
    /// to [`ganymede_kernel_host::handoff::exec`].
    pub pipes: Vec<OwnedFd>,
}

impl KernelManager {
    /// The state of each kernel that can be carried across an exec, with the
    /// pipes to keep open for them, and the ids of those that can't: a
    /// gateway's, a kernel provider's, an in-process one, one between two
    /// processes, one that has exited, one whose pipes can't be
    /// duplicated, or one with a path that isn't UTF-8 (its working,
    /// kernelspec or connection file path), which its state couldn't be
    /// serialized with. Changes nothing, so after a failed exec every
    /// kernel is still managed here.
    ///
    /// First take [`Self::hold_launches`], then wait for [`Self::busy`] to
    /// be empty, and keep the hold until the exec. Without that, a launch
    /// can follow this whose process is in no state. The lines a kernel
    /// writes between this and the exec are not in them either.
    pub fn hand_off(&self) -> HandOff {
        let mut states = Vec::new();
        let mut left = Vec::new();
        let mut pipes = Vec::new();
        for kernel in self.all() {
            let process = (kernel.is_alive() && !kernel.provider.load(Ordering::SeqCst))
                .then(|| {
                    let launched = kernel.launched.lock().unwrap();
                    launched.as_ref().and_then(|l| l.hand_off())
                })
                .flatten()
                .filter(|(process, _)| {
                    let paths = [
                        kernel.cwd.as_deref(),
                        Some(&*kernel.spec.resource_dir),
                        Some(&*process.connection_file),
                    ];
                    paths.into_iter().flatten().all(|p| p.to_str().is_some())
                });
            let Some((process, kept)) = process else {
                left.push(kernel.id.clone());
                continue;
            };
            pipes.extend(kept);
            let (log, log_last_seq) = kernel.log.read(None, usize::MAX);
            states.push(KernelState {
                id: kernel.id.clone(),
                name: kernel.name.clone(),
                spec: kernel.spec.clone(),
                resource_dir: kernel.spec.resource_dir.clone(),
                gateway: kernel.spec.gateway,
                started: kernel.started.clone(),
                cwd: kernel.cwd.clone(),
                session_name: kernel.session_name.lock().unwrap().clone(),
                env: kernel.env.clone(),
                last_activity: kernel.last_activity.lock().unwrap().clone(),
                notebook: kernel.notebook(),
                log,
                log_last_seq,
                executions: kernel.executions.list_with_seq(),
                asked_to_exit: kernel.asked_to_exit.load(Ordering::SeqCst),
                process,
            });
        }
        HandOff {
            kernels: states,
            left,
            pipes,
        }
    }

    /// Ids of the kernels that are not settled: being launched (listed yet
    /// or not), being ended (no longer listed, with a process that may
    /// still run), starting or restarting, not idle, with an
    /// `execute_request` unanswered, or with an execution recorded as
    /// running (a cell the server itself sent, for a room, a run or MCP).
    /// Other requests don't count: a kernel never answers a type it
    /// doesn't know.
    pub fn busy(&self) -> Vec<String> {
        // Locked while the map is read, so no kernel moves between the two
        // unseen: a launch leaves the gate only once its kernel is listed,
        // and a kernel enters it before it leaves the map.
        let gate = self.core.gate.lock();
        let mut busy = gate.unlisted.clone();
        busy.extend(
            self.all()
                .into_iter()
                .filter(|k| {
                    k.booting.load(Ordering::SeqCst)
                        || k.execution_state.lock().unwrap().as_str() != "idle"
                        || k.unanswered
                            .lock()
                            .unwrap()
                            .iter()
                            .any(|h| h.msg_type == "execute_request")
                        || k.executions.any_running()
                })
                .map(|k| k.id.clone()),
        );
        drop(gate);
        busy.sort();
        busy.dedup();
        busy
    }

    /// Every kernel, by id.
    fn all(&self) -> Vec<Arc<RunningKernel>> {
        let mut all: Vec<_> = self
            .core
            .kernels
            .read()
            .unwrap()
            .values()
            .cloned()
            .collect();
        all.sort_by(|a, b| a.id.cmp(&b.id));
        all
    }

    /// Take over the kernels the previous image of this process handed
    /// off, under the same ids, and return those ids. One that can't be is
    /// left out, its process ended (see
    /// [`ganymede_kernel_host::handoff::adopt`]) and why logged; its log
    /// stays readable. A state whose id is a listed kernel's is skipped:
    /// that kernel stays as it is, and the state's process, pipes and
    /// connection file are not touched.
    ///
    /// Call it after [`Self::set_host`] and before anything starts a
    /// process. Each kernel is listed at once and waited for until it
    /// answers, however long it is busy; clients' messages wait until then,
    /// while interrupt, restart and shutdown work.
    pub async fn adopt(&self, states: Vec<KernelState>) -> Vec<String> {
        // Every process is taken over before any is connected: a kernel
        // that dies is restarted, and the new process would inherit the
        // pipes not yet adopted.
        let mut taken = Vec::new();
        for mut state in states {
            if self.get(&state.id).is_ok() {
                tracing::warn!(kernel = %state.id, "not adopting a kernel that is already here");
                continue;
            }
            let log = Arc::new(KernelLog::restore(
                std::mem::take(&mut state.log),
                state.log_last_seq,
            ));
            log.host("kept running while the server restarted");
            let opts = LaunchOptions {
                kernel_id: Some(state.id.clone()),
                quiet: self.core.config.quiet,
                prefix_output: true,
                output: Some(log.output()),
                ..Default::default()
            };
            match ganymede_kernel_host::handoff::adopt(state.process.clone(), opts).await {
                Ok(launched) => taken.push((state, log, launched)),
                Err(e) => self.not_adopted(&state.id, &log, e),
            }
        }
        let mut adopted = Vec::new();
        for (state, log, launched) in taken {
            // On failure the launch is dropped, which ends the kernel.
            let transport = match self.core.transports.connect(&launched).await {
                Ok(t) => t,
                Err(e) => {
                    self.not_adopted(&state.id, &log, e);
                    continue;
                }
            };
            let session = KernelSession::start(transport, Some(&launched));
            adopted.push(state.id.clone());
            self.insert_adopted(state, log, launched, session).await;
        }
        adopted
    }

    fn not_adopted(&self, id: &str, log: &Arc<KernelLog>, e: HostError) {
        tracing::warn!(kernel = %id, "could not keep the kernel across the restart: {e}");
        log.host(&format!(
            "could not keep the kernel across the restart: {e}"
        ));
        self.core.keep_ended(id, log.clone());
    }

    async fn insert_adopted(
        &self,
        state: KernelState,
        log: Arc<KernelLog>,
        launched: LaunchedKernel,
        session: KernelSession,
    ) {
        let mut spec = state.spec;
        spec.name = state.name.clone();
        spec.resource_dir = state.resource_dir;
        spec.gateway = state.gateway;
        let executions = ExecutionHistory::default();
        executions.restore(state.executions);
        let kernel = Arc::new(RunningKernel {
            id: state.id.clone(),
            name: state.name,
            spec,
            started: state.started,
            cwd: state.cwd,
            session_name: Mutex::new(state.session_name),
            env: state.env,
            session: RwLock::new(session.clone()),
            launched: Mutex::new(Some(launched)),
            host: Mutex::default(),
            clients: Mutex::default(),
            alive: watch::channel(true).0,
            booting: AtomicBool::new(true),
            abandon_boot: watch::channel(0).0,
            start_failure: Mutex::new(None),
            lifecycle: Arc::default(),
            last_activity: Mutex::new(state.last_activity),
            execution_state: Mutex::new("starting".into()),
            assumed_state: AtomicBool::new(true),
            adopted_session: OnceLock::from(session.session_id().to_string()),
            unanswered: Mutex::default(),
            crashes: Mutex::default(),
            losses: Mutex::default(),
            asked_to_exit: AtomicBool::new(state.asked_to_exit),
            log,
            notebook: Mutex::new(state.notebook),
            executions,
            provider: AtomicBool::new(false),
        });
        let guard = kernel.lifecycle.clone().lock_owned().await;
        kernel.pump(&session, Arc::downgrade(&self.core));
        self.core
            .kernels
            .write()
            .unwrap()
            .insert(state.id, kernel.clone());
        let core = self.core.clone();
        tokio::spawn(async move {
            let mut guard = guard;
            let (mut since, mut said) = (0, false);
            while core.boot_adopted(&kernel, since, &mut said).await {
                // Let go for a shutdown or restart, which is ahead in the
                // queue for the lock. Its caller may go away before its
                // turn: then nothing else would wait for this kernel.
                drop(guard);
                since = *kernel.abandon_boot.borrow();
                guard = kernel.lifecycle.clone().lock_owned().await;
                if core.ensure_listed(&kernel).is_err()
                    || kernel.session().session_id() != session.session_id()
                    || !session.is_alive()
                {
                    break;
                }
                kernel.booting.store(true, Ordering::SeqCst);
            }
            drop(guard);
        });
    }
}

impl RunningKernel {
    /// Replace the state adoption put there with another of its own, unless
    /// the kernel has reported one since.
    fn assume_state(&self, state: &str) {
        let mut current = self.execution_state.lock().unwrap();
        if self.assumed_state.load(Ordering::SeqCst) {
            *current = state.to_string();
        }
    }

    /// The kernel has answered: it is idle, unless it has said otherwise.
    fn settle_state(&self) {
        let mut current = self.execution_state.lock().unwrap();
        if self.assumed_state.swap(false, Ordering::SeqCst) {
            *current = "idle".into();
        }
    }
}

impl Core {
    /// Wait for an adopted kernel to answer, as [`Core::boot`] does for a
    /// launched one, except that a live kernel is never given up on: it may
    /// be running a long cell. Once it has not answered within the startup
    /// timeout, one `kernel_info_request` waits for it however long it
    /// takes, so that requests don't pile up in its queue, and then it is
    /// nudged again. Runs with `booting` set, under the lifecycle lock,
    /// until it answers, dies, or a shutdown or restart wants it: then,
    /// when [`RunningKernel::abandon_boot`] is no longer `since`, it
    /// returns true. `said` is whether the log says it has not answered.
    async fn boot_adopted(
        self: &Arc<Self>,
        kernel: &Arc<RunningKernel>,
        since: u64,
        said: &mut bool,
    ) -> bool {
        let mut abandon = kernel.abandon_boot.subscribe();
        let session = kernel.session();
        let mut abandoned = false;
        let answered = loop {
            let nudged = tokio::select! {
                r = session.nudge(self.config.startup_timeout) => r,
                _ = abandon.wait_for(|n| *n != since) => {
                    abandoned = true;
                    break false;
                }
            };
            match nudged {
                Ok(_) => break true,
                Err(HostError::Timeout(_) | HostError::SendTimeout) if session.is_alive() => {}
                Err(e) => {
                    tracing::warn!(kernel = %kernel.id, "adopted kernel did not answer: {e}");
                    break false;
                }
            }
            if !std::mem::replace(said, true) {
                kernel.assume_state("busy");
                kernel
                    .log
                    .host("the kernel has not answered yet; it may be busy, so it is left to run");
            }
            let request = session.message("kernel_info_request", &KernelInfoRequest::default());
            tokio::select! {
                // Only its end matters: an answer, or the kernel's death,
                // which the next nudge reports.
                _ = session.request(Channel::Shell, request, false, Duration::MAX) => {}
                _ = abandon.wait_for(|n| *n != since) => {
                    abandoned = true;
                    break false;
                }
            }
        };
        if answered {
            self.attach_host(kernel, &session);
            kernel.settle_state();
        }
        kernel.booting.store(false, Ordering::SeqCst);
        // A death while `booting` was set was not reported.
        if !session.is_alive() {
            kernel.session_died(session.session_id(), self);
        }
        abandoned
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{SessionCreate, SessionManager, SessionState};
    use async_trait::async_trait;
    use ganymede_kernel_host::handoff::ProcessHandoff;
    use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
    use ganymede_kernel_host::{
        in_process, in_process_pair, InterruptMode, KernelProcess, KernelSide, KernelTransport,
        TransportFactory,
    };
    use std::sync::atomic::AtomicUsize;
    use std::sync::Weak;
    use tokio::sync::Semaphore;

    /// A newer reader takes a state without the optional fields, and an
    /// older one a state with fields it doesn't know.
    #[test]
    fn state_tolerates_missing_and_unknown_fields() {
        let state: KernelState = serde_json::from_value(serde_json::json!({
            "id": "k", "name": "n", "spec": {"argv": []},
            "process": {"process": {"pid": 7, "later": 1}, "connection_file": "/c", "later": 1},
            "later": {"x": 1},
        }))
        .unwrap();
        assert_eq!(state.process.process.pid, 7);
        assert_eq!(state.process.process.stdout, None);
        assert!(state.log.is_empty() && state.env.is_empty() && !state.gateway);
        let session: SessionState = serde_json::from_value(
            serde_json::json!({"id": "s", "path": "p", "kernel_id": "k", "later": 1}),
        )
        .unwrap();
        assert_eq!(session.kernel_id, "k");
    }

    #[test]
    fn debug_leaves_out_environment_values() {
        let state: KernelState = serde_json::from_value(serde_json::json!({
            "id": "k", "name": "n",
            "spec": {"argv": ["run"], "env": {"SPEC_NAME": "spec-secret"}},
            "env": [["LAUNCH_NAME", "launch-secret"]],
            "process": {"process": {"pid": 7}, "connection_file": "/c"},
        }))
        .unwrap();
        let shown = format!("{state:?}");
        assert!(shown.contains("SPEC_NAME") && shown.contains("LAUNCH_NAME"));
        assert!(!shown.contains("secret"), "{shown}");
    }

    // ----- fakes ---------------------------------------------------------

    /// A process that says it can be handed off.
    struct Handable {
        provider: bool,
    }

    #[async_trait]
    impl KernelProcess for Handable {
        fn pid(&self) -> Option<u32> {
            None
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            Ok(())
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            Ok(())
        }
        async fn wait(&self) -> Option<i32> {
            std::future::pending().await
        }
        fn is_alive(&self) -> bool {
            true
        }
        fn is_provider(&self) -> bool {
            self.provider
        }
        fn hand_off(&self) -> Option<(ProcessHandoff, Vec<OwnedFd>)> {
            let process = ProcessHandoff {
                pid: 4_000_000,
                stdout: None,
                stderr: None,
            };
            Some((process, Vec::new()))
        }
    }

    fn handable(provider: bool) -> LaunchedKernel {
        LaunchedKernel {
            connection: None,
            connection_file: Some("/nonexistent/kernel.json".into()),
            process: Arc::new(Handable { provider }),
            interrupt_mode: InterruptMode::Message,
        }
    }

    /// Launches what `make` says, each launch once `open` has a permit.
    struct Launcher {
        make: fn() -> LaunchedKernel,
        open: Semaphore,
        launches: AtomicUsize,
    }

    #[async_trait]
    impl Provisioner for Launcher {
        async fn launch(
            &self,
            _: &Kernelspec,
            _: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.launches.fetch_add(1, Ordering::SeqCst);
            self.open.acquire().await.unwrap().forget();
            Ok((self.make)())
        }
    }

    /// Connects fake kernels with a host comm. The first `silent`
    /// connections never answer.
    #[derive(Default)]
    struct Transports {
        silent: AtomicUsize,
        kept: Mutex<Vec<KernelSide>>,
    }

    #[async_trait]
    impl TransportFactory for Transports {
        async fn connect(
            &self,
            _: &LaunchedKernel,
        ) -> ganymede_kernel_host::Result<KernelTransport> {
            let (host, side) = in_process_pair(256);
            // Tests connect one at a time.
            let silent = self.silent.load(Ordering::SeqCst);
            if silent > 0 {
                self.silent.store(silent - 1, Ordering::SeqCst);
                self.kept.lock().unwrap().push(side);
            } else {
                FakeKernel::spawn_with_host(side, ReplyOrder::ReplyThenIdle);
            }
            Ok(host)
        }
    }

    struct Fake {
        m: Arc<KernelManager>,
        launcher: Arc<Launcher>,
        transports: Arc<Transports>,
    }

    fn fake_with(
        make: fn() -> LaunchedKernel,
        permits: usize,
        config: KernelManagerConfig,
    ) -> Fake {
        fake_in(make, permits, config, "/spec".into())
    }

    /// [`fake_with`], with its kernelspec in `resource_dir`.
    fn fake_in(
        make: fn() -> LaunchedKernel,
        permits: usize,
        config: KernelManagerConfig,
        resource_dir: PathBuf,
    ) -> Fake {
        let launcher = Arc::new(Launcher {
            make,
            open: Semaphore::new(permits),
            launches: AtomicUsize::new(0),
        });
        let transports = Arc::new(Transports::default());
        let spec: Kernelspec =
            serde_json::from_value(serde_json::json!({"argv": ["fake"]})).unwrap();
        let spec = Kernelspec {
            name: "fake".into(),
            gateway: true,
            resource_dir,
            ..spec
        };
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![spec])),
            launcher.clone(),
            transports.clone(),
            config,
        ));
        Fake {
            m,
            launcher,
            transports,
        }
    }

    fn fake(make: fn() -> LaunchedKernel) -> Fake {
        fake_with(make, 100, KernelManagerConfig::default())
    }

    async fn started(m: &KernelManager) -> Arc<RunningKernel> {
        let id = m.start(Some("fake"), None).await.unwrap().id;
        m.wait_started(&id).await.unwrap();
        m.get(&id).unwrap()
    }

    async fn until(what: &str, mut done: impl FnMut() -> bool) {
        for _ in 0..10_000 {
            if done() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out waiting for {what}");
    }

    fn logged(kernel: &RunningKernel, text: &str) -> bool {
        let (lines, _) = kernel.log.read(None, usize::MAX);
        lines.iter().any(|l| l.text.contains(text))
    }

    /// A state as the previous image would give it, for a process that does
    /// not exist.
    fn state(id: &str) -> KernelState {
        serde_json::from_value(serde_json::json!({
            "id": id, "name": "fake", "spec": {"argv": ["fake"]},
            "process": {"process": {"pid": 4_000_000}, "connection_file": "/nonexistent/c"},
        }))
        .unwrap()
    }

    /// Put `state` in as adoption does once it has the process.
    async fn inserted(
        fake: &Fake,
        state: KernelState,
        session: KernelSession,
    ) -> Arc<RunningKernel> {
        let id = state.id.clone();
        let log = Arc::new(KernelLog::restore(state.log.clone(), state.log_last_seq));
        fake.m
            .insert_adopted(state, log, in_process(), session)
            .await;
        fake.m.get(&id).unwrap()
    }

    async fn session(fake: &Fake) -> KernelSession {
        let transport = fake.transports.connect(&in_process()).await.unwrap();
        KernelSession::start(transport, None)
    }

    // ----- holds ---------------------------------------------------------

    #[tokio::test(start_paused = true)]
    async fn a_launch_in_flight_is_busy_and_a_held_manager_launches_nothing() {
        let f = fake_with(in_process, 0, KernelManagerConfig::default());
        let m = f.m.clone();
        let start = tokio::spawn(async move { m.start(Some("fake"), None).await });
        until("the launch", || {
            f.launcher.launches.load(Ordering::SeqCst) == 1
        })
        .await;
        let hold = f.m.hold_launches();
        // Not listed yet, but past the check.
        assert!(f.m.list().is_empty());
        let busy = f.m.busy();
        assert_eq!(busy.len(), 1);
        f.launcher.open.add_permits(100);
        let id = start.await.unwrap().unwrap().id;
        assert_eq!(busy, std::slice::from_ref(&id));
        f.m.wait_started(&id).await.unwrap();
        assert!(f.m.busy().is_empty());

        let second = f.m.hold_launches();
        let e = f.m.start(Some("fake"), None).await.unwrap_err();
        assert_eq!(
            (e.status, e.message.as_str()),
            (503, "the server is restarting")
        );
        let old = f.m.get(&id).unwrap().session();
        assert_eq!(f.m.restart(&id).await.unwrap_err().status, 503);
        // The refused restart stopped nothing.
        assert!(old.is_alive());
        assert_eq!(f.m.model(&id).unwrap().execution_state, "idle");
        assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
        drop(hold);
        assert_eq!(f.m.start(Some("fake"), None).await.unwrap_err().status, 503);
        drop(second);
        f.m.restart(&id).await.unwrap();
        started(&f.m).await;
    }

    #[tokio::test(start_paused = true)]
    async fn a_crash_during_a_hold_is_not_restarted() {
        let f = fake(in_process);
        let kernel = started(&f.m).await;
        let _hold = f.m.hold_launches();
        let session = kernel.session();
        session
            .shutdown(false, Duration::from_millis(100))
            .await
            .unwrap();
        until("the kernel to be left dead", || f.m.list().is_empty()).await;
        assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
        assert!(logged(
            &kernel,
            "the kernel died; not restarted: the server is restarting"
        ));
        assert!(!logged(&kernel, "restarting it"));
    }

    /// A restart whose caller goes away (a request dropped part way) still
    /// finishes: the kernel is not left counted as starting for good, which
    /// would refuse every restart of the server.
    #[tokio::test(start_paused = true)]
    async fn a_dropped_restart_leaves_no_kernel_starting() {
        // Dropped while the launch waits.
        let f = fake_with(in_process, 1, KernelManagerConfig::default());
        let kernel = started(&f.m).await;
        let (m, id) = (f.m.clone(), kernel.id.clone());
        let restart = tokio::spawn(async move { m.restart(&id).await });
        until("the relaunch", || {
            f.launcher.launches.load(Ordering::SeqCst) == 2
        })
        .await;
        restart.abort();
        assert!(restart.await.unwrap_err().is_cancelled());
        f.launcher.open.add_permits(100);
        until("the kernel to settle", || f.m.busy().is_empty()).await;
        assert!(kernel.session().is_alive());

        // Dropped while the new process has yet to answer.
        f.transports.silent.store(1, Ordering::SeqCst);
        let (m, id) = (f.m.clone(), kernel.id.clone());
        let launches = f.launcher.launches.load(Ordering::SeqCst);
        let restart = tokio::spawn(async move { m.restart(&id).await });
        until("the silent process", || {
            f.launcher.launches.load(Ordering::SeqCst) > launches
                && f.transports.silent.load(Ordering::SeqCst) == 0
        })
        .await;
        restart.abort();
        assert!(restart.await.unwrap_err().is_cancelled());
        until("the kernel to settle", || f.m.busy().is_empty()).await;
    }

    /// A kernel that is busy starting finishes, retries included.
    #[tokio::test(start_paused = true)]
    async fn a_start_under_way_retries_during_a_hold() {
        let f = fake(in_process);
        f.transports.silent.store(1, Ordering::SeqCst);
        let id = f.m.start(Some("fake"), None).await.unwrap().id;
        let _hold = f.m.hold_launches();
        assert_eq!(f.m.busy(), std::slice::from_ref(&id));
        f.m.wait_started(&id).await.unwrap();
        assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 2);
    }

    // ----- busy, hand_off ------------------------------------------------

    #[tokio::test(start_paused = true)]
    async fn each_sign_of_work_makes_a_kernel_busy() {
        let f = fake(in_process);
        let kernel = started(&f.m).await;
        let busy = || f.m.busy() == std::slice::from_ref(&kernel.id);
        assert!(f.m.busy().is_empty());

        kernel.booting.store(true, Ordering::SeqCst);
        assert!(busy(), "booting");
        kernel.booting.store(false, Ordering::SeqCst);

        // A kernel never answers a type it doesn't know.
        let unknown = kernel
            .session()
            .message("custom_request", &serde_json::json!({}));
        kernel.sent_on_shell(&unknown.header);
        assert!(f.m.busy().is_empty(), "an unanswered custom request");

        let request = kernel
            .session()
            .message("execute_request", &serde_json::json!({}));
        kernel.sent_on_shell(&request.header);
        assert!(busy(), "an unanswered execute_request");
        kernel.unanswered.lock().unwrap().clear();

        kernel.record_execution_start("cell", None, None, None);
        assert!(busy(), "a running execution");
        kernel.finish_execution("cell", ExecutionStatus::Ok);
        assert!(f.m.busy().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn what_cannot_be_handed_off_is_left_and_named() {
        for make in [in_process as fn() -> LaunchedKernel, || handable(true)] {
            let f = fake(make);
            let id = started(&f.m).await.id.clone();
            let handed = f.m.hand_off();
            assert!(handed.kernels.is_empty());
            assert_eq!(handed.left, [id]);
        }
        let f = fake(|| handable(false));
        started(&f.m).await;
        let handed = f.m.hand_off();
        assert_eq!((handed.kernels.len(), handed.left.len()), (1, 0));
    }

    #[tokio::test(start_paused = true)]
    async fn what_a_state_carries_reaches_the_adopted_kernel() {
        let old = fake(|| handable(false));
        let kernel = started(&old.m).await;
        *kernel.last_activity.lock().unwrap() = "2001-01-01T00:00:00.000000Z".into();
        kernel.asked_to_exit();
        old.m
            .set_notebook(&kernel.id, Some("nb.ipynb".into()))
            .unwrap();
        let state = old.m.hand_off().kernels.pop().unwrap();
        // As the new image reads it: `spec` leaves some of itself out.
        let state: KernelState =
            serde_json::from_value(serde_json::to_value(&state).unwrap()).unwrap();

        let new = fake(in_process);
        // Held so that adoption doesn't finish and touch anything.
        new.transports.silent.store(1, Ordering::SeqCst);
        let session = session(&new).await;
        let adopted = inserted(&new, state, session).await;
        assert_eq!(adopted.started, kernel.started);
        assert_eq!(
            *adopted.last_activity.lock().unwrap(),
            "2001-01-01T00:00:00.000000Z"
        );
        assert!(adopted.asked_to_exit.load(Ordering::SeqCst));
        assert_eq!(adopted.notebook().as_deref(), Some("nb.ipynb"));
        assert!(adopted.spec.gateway);
        assert_eq!(adopted.spec.name, "fake");
        assert_eq!(adopted.spec.resource_dir, PathBuf::from("/spec"));
    }

    #[tokio::test]
    async fn a_kernel_already_here_is_not_adopted() {
        let f = fake(in_process);
        let id = started(&f.m).await.id.clone();
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("kernel.json");
        std::fs::write(&file, "{}").unwrap();
        let mut again = state(&id);
        again.process.connection_file = file.clone();
        assert!(f.m.adopt(vec![again]).await.is_empty());
        // `handoff::adopt` was not reached: for a process that is not a
        // child it removes the connection file.
        assert!(file.exists());
    }

    #[tokio::test(start_paused = true)]
    async fn sessions_come_with_their_notebook_and_not_over_another() {
        let f = fake(in_process);
        let sessions = SessionManager::new(f.m.clone());
        let kernel = started(&f.m).await;
        let other = started(&f.m).await;
        sessions
            .create(SessionCreate {
                path: "taken.ipynb".into(),
                kernel: crate::sessions::KernelRef {
                    id: Some(other.id.clone()),
                    name: None,
                },
                ..Default::default()
            })
            .await
            .unwrap();
        let session = |id: &str, path: &str| SessionState {
            id: id.into(),
            path: path.into(),
            name: "n".into(),
            type_: "notebook".into(),
            kernel_id: kernel.id.clone(),
        };
        assert!(sessions.adopt(vec![session("a", "taken.ipynb")]).is_empty());
        assert_eq!(kernel.notebook(), None);
        assert_eq!(sessions.adopt(vec![session("b", "free.ipynb")]), ["b"]);
        assert_eq!(kernel.notebook().as_deref(), Some("free.ipynb"));
        assert!(sessions.adopt(vec![session("b", "third.ipynb")]).is_empty());
        assert_eq!(sessions.get("b").unwrap().path, "free.ipynb");
    }

    /// Two notebooks share a kernel: the restored notebook stays, whichever
    /// session comes last.
    #[tokio::test(start_paused = true)]
    async fn sessions_sharing_a_kernel_keep_the_notebook_its_state_named() {
        for named in ["one.ipynb", "two.ipynb"] {
            let f = fake(in_process);
            let sessions = SessionManager::new(f.m.clone());
            let kernel = started(&f.m).await;
            // As `KernelManager::adopt` restores it.
            f.m.set_notebook(&kernel.id, Some(named.into())).unwrap();
            let session = |id: &str, path: &str| SessionState {
                id: id.into(),
                path: path.into(),
                name: "n".into(),
                type_: "notebook".into(),
                kernel_id: kernel.id.clone(),
            };
            let adopted =
                sessions.adopt(vec![session("a", "one.ipynb"), session("b", "two.ipynb")]);
            assert_eq!(adopted, ["a", "b"]);
            assert_eq!(kernel.notebook().as_deref(), Some(named));
        }
    }

    // ----- boot_adopted --------------------------------------------------

    struct Echo;
    #[async_trait]
    impl ganymede_host::Responder for Echo {
        async fn hello(&self, _: &ganymede_host::Caller) -> ganymede_host::Hello {
            ganymede_host::Hello {
                notebook: None,
                methods: Vec::new(),
            }
        }
        async fn call(
            &self,
            _: &ganymede_host::Caller,
            _: &str,
            params: serde_json::Value,
        ) -> std::result::Result<serde_json::Value, ganymede_host::HostError> {
            Ok(params)
        }
    }

    #[tokio::test(start_paused = true)]
    async fn an_adopted_kernel_gets_the_host_comm() {
        let f = fake(in_process);
        let echo: Arc<dyn ganymede_host::Responder> = Arc::new(Echo);
        f.m.set_host(&echo, "1");
        let session = session(&f).await;
        let kernel = inserted(&f, state("k"), session).await;
        f.m.wait_started("k").await.unwrap();
        assert!(kernel.host.lock().unwrap().is_some());
    }

    #[tokio::test(start_paused = true)]
    async fn a_death_while_an_adopted_kernel_boots_is_reported() {
        let f = fake(in_process);
        let session = session(&f).await;
        session
            .shutdown(false, Duration::from_millis(100))
            .await
            .unwrap();
        let kernel = inserted(&f, state("k"), session).await;
        until("the restart", || logged(&kernel, "restarting it (1/5)")).await;
        f.m.wait_started("k").await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_state_the_kernel_reported_outlives_adoption() {
        let f = fake(in_process);
        f.transports.silent.store(2, Ordering::SeqCst);
        let first = session(&f).await;
        let kernel = inserted(&f, state("k"), first.clone()).await;
        kernel.settle_state();
        assert_eq!(kernel.model().execution_state, "idle");

        let second = session(&f).await;
        let kernel = inserted(&f, state("l"), second.clone()).await;
        let request = second.message("execute_request", &serde_json::json!({}));
        let status = Message::new(
            "status",
            "kernel",
            "u",
            &serde_json::json!({"execution_state": "busy"}),
        )
        .with_parent(request.header.clone());
        kernel.forward_from(second.session_id(), Channel::IoPub, status);
        kernel.assume_state("starting");
        assert_eq!(kernel.model().execution_state, "busy");
        kernel.settle_state();
        assert_eq!(kernel.model().execution_state, "busy");
    }

    /// One request waits for a busy kernel, however long: more would pile
    /// up in its queue.
    #[tokio::test(start_paused = true)]
    async fn a_busy_adopted_kernel_is_not_flooded_with_requests() {
        let config = KernelManagerConfig {
            startup_timeout: Duration::from_secs(1),
            ..Default::default()
        };
        let f = fake_with(in_process, 100, config);
        let (host, side) = in_process_pair(256);
        let (_fake, asked) =
            FakeKernel::spawn_slow_shell(side, ReplyOrder::ReplyThenIdle, Duration::from_secs(600));
        let mut before = state("k");
        before.last_activity = LONG_AGO.into();
        let kernel = inserted(&f, before, KernelSession::start(host, None)).await;
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert!(logged(&kernel, "has not answered yet"));
        assert_eq!(kernel.model().execution_state, "busy");
        let early = asked.load(Ordering::SeqCst);
        tokio::time::sleep(Duration::from_secs(500)).await;
        assert_eq!(asked.load(Ordering::SeqCst), early);
        // The first nudge's, and the one left waiting.
        assert!(early <= 3, "{early} requests");
        f.m.wait_started("k").await.unwrap();
        assert_eq!(kernel.model().execution_state, "idle");
        // Its late answers to the queued requests are no activity either.
        tokio::time::sleep(Duration::from_secs(60)).await;
        assert_eq!(kernel.model().last_activity, LONG_AGO);
    }

    const LONG_AGO: &str = "2001-01-01T00:00:00.000000Z";

    #[tokio::test(start_paused = true)]
    async fn only_a_clients_traffic_is_an_adopted_kernels_activity() {
        let f = fake(in_process);
        let echo: Arc<dyn ganymede_host::Responder> = Arc::new(Echo);
        f.m.set_host(&echo, "1");
        let session = session(&f).await;
        let mut before = state("k");
        before.last_activity = LONG_AGO.into();
        let kernel = inserted(&f, before, session.clone()).await;
        f.m.wait_started("k").await.unwrap();
        tokio::time::sleep(Duration::from_secs(30)).await;
        let welcome = Message::new("iopub_welcome", "kernel", "u", &serde_json::json!({}));
        kernel.forward_from(session.session_id(), Channel::IoPub, welcome);
        assert_eq!(kernel.model().last_activity, LONG_AGO);

        let ask = |from: &str| {
            Message::new(
                "kernel_info_request",
                from,
                "u",
                &KernelInfoRequest::default(),
            )
        };
        session
            .request(Channel::Shell, ask("client"), false, Duration::from_secs(5))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_ne!(kernel.model().last_activity, LONG_AGO, "a client's request");

        // A cell the server sends itself is activity too.
        *kernel.last_activity.lock().unwrap() = LONG_AGO.into();
        let cell = ganymede_kernel_host::protocol::content::ExecuteRequest::new("x");
        session.execute(cell, Duration::from_secs(5)).await.unwrap();
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_ne!(kernel.model().last_activity, LONG_AGO, "the server's cell");
    }

    // ----- boot_adopted, abandoned ---------------------------------------

    /// An adopted kernel `k` that answers in ten minutes, once the log says
    /// it has not yet.
    async fn still_busy(f: &Fake) -> Arc<RunningKernel> {
        let (host, side) = in_process_pair(256);
        FakeKernel::spawn_slow_shell(side, ReplyOrder::ReplyThenIdle, Duration::from_secs(600));
        let kernel = inserted(f, state("k"), KernelSession::start(host, None)).await;
        until("the first nudge to time out", || {
            logged(&kernel, "has not answered yet")
        })
        .await;
        kernel
    }

    fn quick_to_say_busy() -> Fake {
        let config = KernelManagerConfig {
            startup_timeout: Duration::from_secs(1),
            ..Default::default()
        };
        fake_with(in_process, 100, config)
    }

    #[tokio::test(start_paused = true)]
    async fn a_shutdown_does_not_wait_for_the_request_left_waiting() {
        let f = quick_to_say_busy();
        still_busy(&f).await;
        let asked = tokio::time::Instant::now();
        f.m.shutdown("k").await.unwrap();
        assert!(
            asked.elapsed() < Duration::from_secs(60),
            "{:?}",
            asked.elapsed()
        );
    }

    #[tokio::test(start_paused = true)]
    async fn an_adoption_goes_on_when_whoever_cut_it_short_goes_away() {
        let f = quick_to_say_busy();
        let kernel = still_busy(&f).await;
        {
            let mut shutdown = std::pin::pin!(f.m.shutdown("k"));
            // Queued behind the boot, which it has told to let go.
            assert!(futures::poll!(shutdown.as_mut()).is_pending());
        }
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert!(kernel.booting.load(Ordering::SeqCst), "not waited for");
        tokio::time::sleep(Duration::from_secs(700)).await;
        assert_eq!(kernel.model().execution_state, "idle");
        assert!(f.m.busy().is_empty());
        assert!(f.m.get("k").is_ok());
    }

    // ----- ending --------------------------------------------------------

    /// What a [`Stubborn`] process saw.
    #[derive(Default)]
    struct Probe {
        manager: OnceLock<Weak<KernelManager>>,
        /// `busy()` at each `kill_now`, which dropping its launch calls.
        busy_at_kill: Mutex<Vec<Vec<String>>>,
    }

    impl Probe {
        fn kills(&self) -> Vec<Vec<String>> {
            self.busy_at_kill.lock().unwrap().clone()
        }
    }

    /// A process that only `kill_now` ends: it ignores `shutdown_request`
    /// and every other way of asking.
    struct Stubborn {
        probe: Arc<Probe>,
        killed: AtomicBool,
    }

    #[async_trait]
    impl KernelProcess for Stubborn {
        fn pid(&self) -> Option<u32> {
            Some(4_000_000)
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            Ok(())
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            Ok(())
        }
        async fn wait(&self) -> Option<i32> {
            std::future::pending().await
        }
        fn is_alive(&self) -> bool {
            !self.killed.load(Ordering::SeqCst)
        }
        fn kill_now(&self) {
            self.killed.store(true, Ordering::SeqCst);
            let m = self.probe.manager.get().and_then(Weak::upgrade).unwrap();
            self.probe.busy_at_kill.lock().unwrap().push(m.busy());
        }
    }

    struct Stubbornly(Arc<Probe>);

    #[async_trait]
    impl Provisioner for Stubbornly {
        async fn launch(
            &self,
            _: &Kernelspec,
            _: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            Ok(LaunchedKernel {
                connection: None,
                connection_file: None,
                process: Arc::new(Stubborn {
                    probe: self.0.clone(),
                    killed: AtomicBool::new(false),
                }),
                interrupt_mode: InterruptMode::Message,
            })
        }
    }

    /// A manager with one started kernel that ignores being asked to end.
    async fn stubborn() -> (Arc<KernelManager>, Arc<Probe>, Arc<RunningKernel>) {
        let probe = Arc::new(Probe::default());
        let spec: Kernelspec =
            serde_json::from_value(serde_json::json!({"argv": ["fake"]})).unwrap();
        let spec = Kernelspec {
            name: "fake".into(),
            ..spec
        };
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![spec])),
            Arc::new(Stubbornly(probe.clone())),
            Arc::new(Transports::default()),
            KernelManagerConfig {
                shutdown_grace: Duration::from_secs(10),
                restart_limit: 0,
                ..Default::default()
            },
        ));
        probe.manager.set(Arc::downgrade(&m)).unwrap();
        let kernel = started(&m).await;
        (m, probe, kernel)
    }

    /// Start shutting `kernel` down, and wait until it has left the map.
    async fn shutting_down(
        m: &Arc<KernelManager>,
        kernel: &RunningKernel,
    ) -> tokio::task::JoinHandle<Result<()>> {
        let (manager, id) = (m.clone(), kernel.id.clone());
        let task = tokio::spawn(async move { manager.shutdown(&id).await });
        until("the kernel to leave the map", || m.list().is_empty()).await;
        task
    }

    #[tokio::test(start_paused = true)]
    async fn a_kernel_being_shut_down_is_busy() {
        let (m, probe, kernel) = stubborn().await;
        let task = shutting_down(&m, &kernel).await;
        assert_eq!(m.busy(), std::slice::from_ref(&kernel.id));
        assert!(probe.kills().is_empty());
        task.await.unwrap().unwrap();
        assert_eq!(probe.kills().len(), 1);
        assert!(m.busy().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn a_dropped_shutdown_kills_the_kernel() {
        let (m, probe, kernel) = stubborn().await;
        let task = shutting_down(&m, &kernel).await;
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        // Killed while still busy, though `kernel` is still held here.
        assert_eq!(probe.kills(), [vec![kernel.id.clone()]]);
        assert!(m.busy().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn a_dead_kernel_is_busy_until_its_launch_is_dropped() {
        let (m, probe, kernel) = stubborn().await;
        // The fake kernel goes and its process stays.
        let die = ganymede_kernel_host::protocol::content::ExecuteRequest::new("die");
        let session = kernel.session();
        let die = session.message("execute_request", &die);
        session.send(Channel::Shell, die).await.unwrap();
        until("the kernel to be removed", || !probe.kills().is_empty()).await;
        assert_eq!(probe.kills(), [vec![kernel.id.clone()]]);
        assert!(m.list().is_empty() && m.busy().is_empty());
    }

    // ----- what can't be serialized, or is gone --------------------------

    fn not_utf8() -> PathBuf {
        use std::os::unix::ffi::OsStringExt;
        std::ffi::OsString::from_vec(b"/odd-\xff".to_vec()).into()
    }

    fn handable_odd_file() -> LaunchedKernel {
        let mut launched = handable(false);
        launched.connection_file = Some(not_utf8());
        launched
    }

    #[tokio::test(start_paused = true)]
    async fn a_kernel_with_a_path_that_is_not_utf8_is_left() {
        let config = KernelManagerConfig {
            root_dir: not_utf8(),
            ..Default::default()
        };
        let plain: fn() -> LaunchedKernel = || handable(false);
        for (what, f) in [
            ("cwd", fake_with(plain, 100, config)),
            (
                "resource_dir",
                fake_in(plain, 100, KernelManagerConfig::default(), not_utf8()),
            ),
            ("connection_file", fake(handable_odd_file)),
        ] {
            let id = started(&f.m).await.id.clone();
            let handed = f.m.hand_off();
            assert_eq!(handed.left, [id], "{what}");
            assert!(handed.kernels.is_empty() && handed.pipes.is_empty());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_kernel_that_has_ended_is_left() {
        let f = fake(|| handable(false));
        let kernel = started(&f.m).await;
        kernel.alive.send_replace(false);
        assert_eq!(f.m.hand_off().left, std::slice::from_ref(&kernel.id));
    }

    #[test]
    fn a_record_aborted_by_the_restart_has_a_finish_time() {
        let before = ExecutionHistory::default();
        before.start("k", "cell", None, None, None);
        let after = ExecutionHistory::default();
        after.restore(before.list_with_seq());
        let record = &after.list(1)[0];
        assert_eq!(record.status, ExecutionStatus::Aborted);
        assert!(record.finished_at.is_some());
    }
}
