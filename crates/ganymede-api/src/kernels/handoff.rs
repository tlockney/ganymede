//! Kernels kept while the host replaces itself (#1306): see
//! [`ganymede_kernel_host::handoff`].

use super::*;
use crate::kernel_log::KernelLogLine;
use ganymede_kernel_host::handoff::KernelHandoff;
use serde::{Deserialize, Serialize};

/// How long each nudge of an adopted kernel lasts once it has not answered
/// within the startup timeout.
const BUSY_NUDGE: Duration = Duration::from_secs(3600);

/// A kernel, as [`KernelManager::hand_off`] gives it to a new image of the
/// host. It holds the variables the kernel was started with, so keep it as
/// private as they are.
#[derive(Debug, Clone, Serialize, Deserialize)]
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

impl KernelManager {
    /// The state of each kernel that can be carried across an exec, and the
    /// ids of those that can't: a gateway's, a kernel provider's, an
    /// in-process one, one restarting, or one that is not alive. Changes
    /// nothing, so after a failed exec every kernel is still managed here.
    ///
    /// Wait for [`Self::busy`] to be empty first: a restart between this
    /// and the exec launches a process that is not in the states, and the
    /// lines a kernel writes meanwhile are not in them either.
    pub fn hand_off(&self) -> (Vec<KernelState>, Vec<String>) {
        let mut states = Vec::new();
        let mut left = Vec::new();
        for kernel in self.all() {
            let process = (kernel.is_alive() && !kernel.provider.load(Ordering::SeqCst))
                .then(|| {
                    let launched = kernel.launched.lock().unwrap();
                    launched.as_ref().and_then(|l| l.hand_off())
                })
                .flatten();
            let Some(process) = process else {
                left.push(kernel.id.clone());
                continue;
            };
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
        (states, left)
    }

    /// Ids of the kernels that are not settled: starting or restarting, not
    /// idle, or with shell requests unanswered.
    pub fn busy(&self) -> Vec<String> {
        self.all()
            .into_iter()
            .filter(|k| {
                k.booting.load(Ordering::SeqCst)
                    || k.execution_state.lock().unwrap().as_str() != "idle"
                    || !k.unanswered.lock().unwrap().is_empty()
            })
            .map(|k| k.id.clone())
            .collect()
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
    /// logged and left out; its log stays readable.
    ///
    /// Call it after [`Self::set_host`] and before anything starts a
    /// process. Each kernel is listed at once and nudged until it answers,
    /// however long it is busy; clients' messages wait until then, while
    /// interrupt, restart and shutdown work.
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
        let mut ended = self.core.ended.lock().unwrap();
        if ended.len() == ENDED_LOGS {
            ended.pop_front();
        }
        ended.push_back((id.to_string(), log.clone()));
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
            let _guard = guard;
            core.boot_adopted(&kernel).await;
        });
    }
}

impl Core {
    /// Wait for an adopted kernel to answer, as [`Core::boot`] does for a
    /// launched one, except that a live kernel is never given up on: it may
    /// be running a long cell. Runs with `booting` set, under the lifecycle
    /// lock, until it answers, dies, or a shutdown or restart wants it.
    async fn boot_adopted(self: &Arc<Self>, kernel: &Arc<RunningKernel>) {
        let mut abandon = kernel.abandon_boot.subscribe();
        let session = kernel.session();
        let mut timeout = self.config.startup_timeout;
        let answered = loop {
            let nudged = tokio::select! {
                r = session.nudge(timeout) => r,
                _ = abandon.wait_for(|n| *n != 0) => break false,
            };
            match nudged {
                Ok(_) => break true,
                Err(HostError::Timeout(_) | HostError::SendTimeout) if session.is_alive() => {
                    if timeout != BUSY_NUDGE {
                        timeout = BUSY_NUDGE;
                        kernel.set_state("busy");
                        kernel.log.host(
                            "the kernel has not answered yet; it may be busy, so it is left to run",
                        );
                    }
                }
                Err(e) => {
                    tracing::warn!(kernel = %kernel.id, "adopted kernel did not answer: {e}");
                    break false;
                }
            }
        };
        kernel.booting.store(false, Ordering::SeqCst);
        if answered {
            self.attach_host(kernel, &session);
            kernel.set_state("idle");
        }
        // A death while `booting` was set was not reported.
        if !session.is_alive() {
            kernel.session_died(session.session_id(), self);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        assert_eq!(state.process.fds().count(), 0);
        assert!(state.log.is_empty() && state.env.is_empty() && !state.gateway);
        let session: crate::SessionState = serde_json::from_value(
            serde_json::json!({"id": "s", "path": "p", "kernel_id": "k", "later": 1}),
        )
        .unwrap();
        assert_eq!(session.kernel_id, "k");
    }
}
