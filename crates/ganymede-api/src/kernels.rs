//! Running kernels by id, and the models for them.

use crate::executions::{status_from_reply, ExecutionHistory, ExecutionStatus, KernelExecution};
use crate::kernel_log::{KernelLog, KernelLogModel};
use crate::{
    now_iso, ApiError, GatewayModel, KernelModel, KernelspecModel, KernelspecSpec,
    KernelspecsModel, Result,
};
use ganymede_kernel_host::protocol::{Channel, Header, Message};
use ganymede_kernel_host::{
    Error as HostError, KernelSession, Kernelspec, KernelspecSource, LaunchOptions, LaunchedKernel,
    Provisioner,
};
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock, Weak};
use std::time::Duration;
use tokio::sync::{watch, Notify};

#[cfg(all(feature = "subprocess", unix))]
mod handoff;
#[cfg(all(feature = "subprocess", unix))]
pub use handoff::{HandOff, KernelState};

/// Launches tried before a kernel that never answers counts as failed.
const START_ATTEMPTS: u32 = 3;

/// Unanswered shell requests remembered per kernel.
pub(crate) const UNANSWERED_LIMIT: usize = 1000;

/// The pump warns once its queue of kernel messages reaches this many,
/// and again after it has fallen below half and come back. The queue
/// itself is unbounded, so that no reply is lost.
const PUMP_BACKLOG_WARN: usize = 10_000;

/// A kernel that runs this long after a restart has started cleanly, and
/// its next crash counts from one again (`KernelRestarter.stable_start_time`).
const STABLE_START: Duration = Duration::from_secs(10);

/// The cell error when the platform ended the kernel and it restarts.
const LOST_TEXT: &str = "The system ended the kernel, and it is being restarted.";

/// The cell error when the platform ended the kernel and restarts are off.
const LOST_OFF_TEXT: &str =
    "The system ended the kernel; restarts are off, so it was not restarted.";

/// The cell error when the process that ran the kernel is gone for good,
/// so nothing is left to run it again (#983).
const GONE_TEXT: &str = "The process that ran the kernel went away; it was not restarted.";

/// Restarts in a row, each within a window of the last.
#[derive(Default)]
struct RestartCount {
    count: u32,
    last: Option<tokio::time::Instant>,
}

impl RestartCount {
    /// Record one at `now` and return the count: 1 when the last was
    /// `window` or more ago (or there was none).
    fn record(&mut self, now: tokio::time::Instant, window: Duration) -> u32 {
        self.count = match self.last {
            Some(last) if now.saturating_duration_since(last) < window => self.count + 1,
            _ => 1,
        };
        self.last = Some(now);
        self.count
    }
}

#[cfg(feature = "zmq")]
pub use ganymede_kernel_host::zmq::ZmqTransportFactory;
/// How a launched kernel gets its transport. ZMQ in the server; an
/// in-process pair in an app or a test.
pub use ganymede_kernel_host::TransportFactory;

/// A fixed list of kernelspecs. The iPad profile's source, and the test
/// double.
pub struct StaticKernelspecs(pub Vec<Kernelspec>);

impl KernelspecSource for StaticKernelspecs {
    fn list(&self) -> ganymede_kernel_host::Result<Vec<Kernelspec>> {
        Ok(self.0.clone())
    }
}

/// Dynamic working-directory resolver for kernels in multi-root mode.
pub trait KernelRootResolver: Send + Sync {
    /// Resolves the OS working directory for a kernel launched for `path`
    /// (`None` for pathless launches, or a virtual API path such as
    /// `"<mount>/<rel>"`). Returning `Err` (such as `400 BadRequest` when
    /// zero mounts are registered) refuses the launch.
    fn resolve_cwd(&self, path: Option<&str>) -> Result<PathBuf>;
}

#[derive(Clone)]
pub struct KernelManagerConfig {
    /// Reported as `default` in `/api/kernelspecs`. When unset, the first
    /// listed kernelspec is reported, because clients require a value.
    pub default_kernel: Option<String>,
    pub startup_timeout: Duration,
    pub shutdown_grace: Duration,
    /// Discard kernel processes' own stdout and stderr.
    pub quiet: bool,
    /// Shut down kernels idle this long with no connected clients.
    pub cull_idle: Option<Duration>,
    /// Restarts in a row after a kernel crashes before it is left dead,
    /// as `KernelRestarter.restart_limit`. A crash more than ten seconds
    /// after the last restart counts from one again. 0 never restarts.
    pub restart_limit: u32,
    /// Restarts in a row after the platform ends an app's kernel (`lost`)
    /// before it is left dead. Counted apart from crashes. 0 never
    /// restarts a kernel after `lost`.
    pub lost_restart_limit: u32,
    /// A loss within this long of the last one counts toward
    /// `lost_restart_limit`; a later one counts from one again.
    pub lost_restart_window: Duration,
    /// Working directories for kernels are resolved under this root in
    /// single-root mode (ignored when `root_resolver` is set).
    pub root_dir: PathBuf,
    /// Dynamic root resolver for multi-root mode. When `Some`, overrides
    /// `root_dir` for kernel `cwd` and `JPY_SESSION_NAME`.
    pub root_resolver: Option<Arc<dyn KernelRootResolver>>,
    /// URL prefix for kernelspec resource links, as `jupyter_server`
    /// reports them. Ends with `/`.
    pub base_url: String,
}

impl std::fmt::Debug for KernelManagerConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("KernelManagerConfig")
            .field("default_kernel", &self.default_kernel)
            .field("startup_timeout", &self.startup_timeout)
            .field("shutdown_grace", &self.shutdown_grace)
            .field("quiet", &self.quiet)
            .field("cull_idle", &self.cull_idle)
            .field("restart_limit", &self.restart_limit)
            .field("lost_restart_limit", &self.lost_restart_limit)
            .field("lost_restart_window", &self.lost_restart_window)
            .field("root_dir", &self.root_dir)
            .field("root_resolver", &self.root_resolver.is_some())
            .field("base_url", &self.base_url)
            .finish()
    }
}

impl Default for KernelManagerConfig {
    fn default() -> Self {
        KernelManagerConfig {
            default_kernel: None,
            startup_timeout: Duration::from_secs(60),
            shutdown_grace: Duration::from_secs(5),
            quiet: false,
            cull_idle: None,
            restart_limit: 5,
            lost_restart_limit: 3,
            lost_restart_window: Duration::from_secs(60),
            root_dir: std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
            root_resolver: None,
            base_url: "/".into(),
        }
    }
}

/// One kernel the manager owns. `clients` queues every message for each
/// client and outlives restarts, so a client's connection survives the
/// session being replaced.
pub struct RunningKernel {
    pub id: String,
    pub name: String,
    pub spec: Kernelspec,
    pub started: String,
    /// Working directory, kept so a restart runs where the first launch did.
    cwd: Option<PathBuf>,
    /// `JPY_SESSION_NAME` for the next launch: the notebook's OS path for
    /// a kernel started for a session, as jupyter_server sets it. `None`
    /// leaves the host's default, the kernel id.
    session_name: Mutex<Option<String>>,
    /// Variables every launch of this kernel gets, restarts included: a
    /// run's `GANYMEDE_PARAMS` (`start_with_env`).
    env: Vec<(String, String)>,
    session: RwLock<KernelSession>,
    launched: Mutex<Option<LaunchedKernel>>,
    /// The host API's comm with the current session, once it has booted
    /// (`docs/host-api.md`). Its traffic stays out of what clients get.
    host: Mutex<Option<ganymede_host::HostLink>>,
    pub(crate) clients: Mutex<crate::bridge::Clients>,
    /// False once the manager has shut the kernel down. Clients hold an
    /// `Arc` to this struct, so their queues never close; they watch this
    /// instead.
    alive: watch::Sender<bool>,
    /// Set while a start or restart replaces the session, so the death of
    /// a session being replaced is not reported as the kernel's.
    booting: AtomicBool,
    /// Bumped by a shutdown or restart as it queues for the lifecycle
    /// lock: a boot in progress that sees it change stops waiting for its
    /// kernel to answer and lets go of the lock, so a kernel that never
    /// answers doesn't hold them up for the whole start (#727).
    abandon_boot: watch::Sender<u64>,
    /// Why the last start or restart failed, for [`KernelManager::wait_started`]
    /// to say once the kernel has been removed.
    start_failure: Mutex<Option<String>>,
    /// Held across start, restart, and shutdown, so they do not interleave.
    /// In an `Arc` so the start's background boot can own its guard.
    pub(crate) lifecycle: Arc<tokio::sync::Mutex<()>>,
    last_activity: Mutex<String>,
    execution_state: Mutex<String>,
    /// `execution_state` is what an adoption put there, and the kernel has
    /// not reported one since. Written under that field's lock.
    assumed_state: AtomicBool,
    /// The session an adoption made, whose own `kernel_info_request`s are
    /// not the kernel's activity, however late it answers them.
    adopted_session: OnceLock<String>,
    /// Shell requests clients have sent that the current session has not
    /// answered, oldest first. Answered for the kernel if it crashes.
    unanswered: Mutex<VecDeque<Header>>,
    /// Restarts after crashes in a row, and when the last one was.
    crashes: Mutex<RestartCount>,
    /// Restarts after the platform ended the kernel, in a row.
    losses: Mutex<RestartCount>,
    /// A client asked the current session's kernel to exit with a
    /// `shutdown_request`, so its exit is not a crash.
    asked_to_exit: AtomicBool,
    /// Its processes' output and the host's lines about them, across
    /// restarts.
    log: Arc<KernelLog>,
    /// API path of the notebook associated with this kernel via a session,
    /// when known.
    notebook: Mutex<Option<String>>,
    /// Recent executions on this kernel, newest last inside the ring buffer.
    executions: ExecutionHistory,
    /// True when this kernel is backed by an external kernel provider
    /// (`[kernel_providers]`, #1059). Refreshed on relaunch.
    provider: AtomicBool,
}

impl std::fmt::Debug for RunningKernel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RunningKernel")
            .field("id", &self.id)
            .field("name", &self.name)
            .finish()
    }
}

impl RunningKernel {
    /// The value of `key` among the variables the server gave this
    /// kernel at start ([`KernelManager::start_with_env`]): the server's
    /// own record, not what the process may have changed since.
    pub fn launch_var(&self, key: &str) -> Option<&str> {
        self.env
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }

    pub fn session(&self) -> KernelSession {
        self.session.read().unwrap().clone()
    }

    pub fn model(&self) -> KernelModel {
        KernelModel {
            id: self.id.clone(),
            name: self.name.clone(),
            last_activity: self.last_activity.lock().unwrap().clone(),
            execution_state: self.execution_state.lock().unwrap().clone(),
            connections: self.clients.lock().unwrap().connections(),
            provider: self.provider.load(Ordering::SeqCst).then_some(true),
        }
    }

    pub fn is_alive(&self) -> bool {
        *self.alive.borrow()
    }

    pub fn watch_alive(&self) -> watch::Receiver<bool> {
        self.alive.subscribe()
    }

    pub fn touch(&self) {
        *self.last_activity.lock().unwrap() = now_iso();
    }

    /// API path of the notebook associated with this kernel via a session,
    /// when known.
    pub fn notebook(&self) -> Option<String> {
        self.notebook.lock().unwrap().clone()
    }

    /// Record the start of an execution on this kernel. If `notebook` is
    /// `None`, the kernel's associated session notebook (when any) is used.
    pub fn record_execution_start(
        &self,
        execution_id: impl Into<String>,
        notebook: Option<String>,
        cell_id: Option<String>,
        run_by: Option<String>,
    ) {
        let notebook = notebook.or_else(|| self.notebook());
        self.executions
            .start(&self.id, execution_id, notebook, cell_id, run_by);
    }

    /// Transition a recorded execution on this kernel to a terminal status.
    pub fn finish_execution(&self, execution_id: &str, status: ExecutionStatus) {
        self.executions.finish(execution_id, status);
    }

    /// Up to `limit` recent executions for this kernel, newest first.
    pub fn executions(&self, limit: usize) -> Vec<KernelExecution> {
        self.executions.list(limit)
    }

    /// Wait out a start or restart in progress. A message sent to the
    /// kernel before the handshake sees its iopub can lose its output and
    /// its idle status, so clients' messages wait, as jupyter_server's
    /// websocket does not read them until the kernel has answered.
    pub(crate) async fn wait_booted(&self) {
        if self.booting.load(Ordering::SeqCst) {
            drop(self.lifecycle.lock().await);
        }
    }

    fn set_state(&self, state: &str) {
        let mut current = self.execution_state.lock().unwrap();
        self.assumed_state.store(false, Ordering::SeqCst);
        *current = state.to_string();
    }

    /// Pump one session's traffic to the clients, tracking activity, until
    /// the session dies. The task holds neither the kernel nor the session,
    /// so a kernel that is shut down and dropped is freed.
    fn pump(self: &Arc<Self>, session: &KernelSession, core: Weak<Core>) {
        // Lossless: a reply the pump missed would leave a client's cell
        // running for ever, and nothing could send it again.
        let mut rx = session.subscribe_lossless();
        let mut alive = session.watch_alive();
        let session_id = session.session_id().to_string();
        let me = Arc::downgrade(self);
        tokio::spawn(async move {
            let mut warned = false;
            loop {
                let got = tokio::select! {
                    biased;
                    got = rx.recv() => got,
                    _ = alive.wait_for(|a| !*a) => break,
                };
                let Some(k) = me.upgrade() else { return };
                let backlog = rx.len();
                if !warned && backlog >= PUMP_BACKLOG_WARN {
                    warned = true;
                    tracing::warn!(kernel = %k.id, backlog, "kernel messages are queuing faster than the pump forwards them");
                } else if warned && backlog < PUMP_BACKLOG_WARN / 2 {
                    warned = false;
                }
                match got {
                    Some((channel, msg)) => k.forward_from(&session_id, channel, msg),
                    None => break,
                }
            }
            // What the kernel sent before it died still goes to clients.
            while let Ok((channel, msg)) = rx.try_recv() {
                match me.upgrade() {
                    Some(k) => k.forward_from(&session_id, channel, msg),
                    None => return,
                }
            }
            if let (Some(k), Some(core)) = (me.upgrade(), core.upgrade()) {
                k.session_died(&session_id, &core);
            }
        });
    }

    /// [`Self::forward`] a message from session `session_id`, unless a
    /// restart has replaced that session: the old kernel's output and
    /// statuses must not reach clients once the new one runs.
    pub(crate) fn forward_from(&self, session_id: &str, channel: Channel, msg: Message) {
        if self.session.read().unwrap().session_id() != session_id {
            return;
        }
        self.forward(channel, msg);
    }

    fn forward(&self, channel: Channel, msg: Message) {
        if self
            .host
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|h| h.is_host_message(channel, &msg))
        {
            return;
        }
        if !self.adoption_traffic(&msg) {
            self.touch();
        }
        if channel == Channel::Shell {
            if let Some(parent) = msg.parent_id() {
                self.unanswered
                    .lock()
                    .unwrap()
                    .retain(|h| h.msg_id != parent);
                if msg.msg_type() == "execute_reply" {
                    self.finish_execution(parent, status_from_reply(&msg));
                }
            }
        }
        if channel == Channel::IoPub && msg.msg_type() == "status" && tracks_state(&msg) {
            if let Some(s) = msg.content.get("execution_state").and_then(|v| v.as_str()) {
                self.set_state(s);
            }
        }
        self.clients
            .lock()
            .unwrap()
            .dispatch(&self.id, channel, &msg);
    }

    /// Whether `msg` is only there because the server adopted the kernel:
    /// an answer to its `kernel_info_request`, or the welcome its
    /// subscription got.
    fn adoption_traffic(&self, msg: &Message) -> bool {
        let Some(adopted) = self.adopted_session.get() else {
            return false;
        };
        match &msg.parent_header {
            Some(p) => p.session == *adopted && p.msg_type == "kernel_info_request",
            None => msg.msg_type() == "iopub_welcome",
        }
    }

    /// Queue for the lifecycle lock, then tell a boot in progress to let it
    /// go ([`Self::abandon_boot`], whose new value is returned). In that
    /// order, a boot that takes the lock again is behind the caller.
    async fn lock_abandoning(&self) -> (u64, tokio::sync::OwnedMutexGuard<()>) {
        // Unconstrained, so that the first poll always queues.
        let lock = tokio::task::unconstrained(self.lifecycle.clone().lock_owned());
        let mut lock = std::pin::pin!(lock);
        let first = futures::poll!(lock.as_mut());
        let since = self.abandon_boot();
        let guard = match first {
            std::task::Poll::Ready(guard) => guard,
            std::task::Poll::Pending => lock.await,
        };
        (since, guard)
    }

    /// A client sent a `shutdown_request`: the kernel will exit, and that
    /// is not a crash. With `restart: true` too, since the client that
    /// sent it is the one starting the next kernel, as `ganymede-engine`
    /// does through a gateway.
    pub(crate) fn asked_to_exit(&self) {
        self.asked_to_exit.store(true, Ordering::SeqCst);
    }

    /// A shell request a client sent, to be answered for the kernel if it
    /// crashes first. Only `*_request` messages are kept: a `comm_msg`
    /// gets no reply, and a widget sending many during a long cell would
    /// otherwise push the running request out of the list (#532).
    pub(crate) fn sent_on_shell(&self, header: &Header) {
        if !header.msg_type.ends_with("_request") {
            return;
        }
        let mut unanswered = self.unanswered.lock().unwrap();
        // Requests a kernel never answers (an unknown type, which kernels
        // ignore) must not pile up for ever.
        if unanswered.len() == UNANSWERED_LIMIT {
            unanswered.pop_front();
        }
        unanswered.push_back(header.clone());
    }

    /// The ids of the shell requests kept for a crash's answers.
    #[cfg(test)]
    pub(crate) fn unanswered_ids(&self) -> Vec<String> {
        let unanswered = self.unanswered.lock().unwrap();
        unanswered.iter().map(|h| h.msg_id.clone()).collect()
    }

    /// The session died. Unless the manager shut it down or a start or
    /// restart is replacing it, the kernel crashed.
    fn session_died(self: &Arc<Self>, session_id: &str, core: &Arc<Core>) {
        if self.booting.load(Ordering::SeqCst) || self.session().session_id() != session_id {
            return;
        }
        if self.asked_to_exit.load(Ordering::SeqCst) {
            self.remove_dead(core, None);
            return;
        }
        tokio::spawn(core.clone().crashed(self.clone(), session_id.to_string()));
    }

    /// Answer the shell requests the crashed kernel left unanswered, so
    /// clients stop waiting for them: the one it was running gets an
    /// error (and an `error` output, for a cell), the ones queued behind
    /// it are aborted, as a kernel aborts them after an error. Each is
    /// followed by `status: idle`, which a client also waits for.
    fn answer_for_crashed_kernel(&self, why: &str) {
        let unanswered: Vec<Header> = self.unanswered.lock().unwrap().drain(..).collect();
        let mut clients = self.clients.lock().unwrap();
        // The first *request* was the one running. `sent_on_shell` keeps
        // only requests; this is a second guard.
        let mut first = true;
        for parent in unanswered {
            let reply_type = match parent.msg_type.strip_suffix("_request") {
                Some(base) => format!("{base}_reply"),
                None => continue,
            };
            let running = std::mem::replace(&mut first, false);
            let msg = |msg_type: &str, content: serde_json::Value| {
                Message::new(msg_type, "server", "server", &content).with_parent(parent.clone())
            };
            let content = if running {
                let error = serde_json::json!({
                    "ename": "KernelDied",
                    "evalue": why,
                    "traceback": [format!("KernelDied: {why}")],
                });
                if parent.msg_type == "execute_request" {
                    clients.dispatch(&self.id, Channel::IoPub, &msg("error", error.clone()));
                }
                let mut reply = error;
                reply["status"] = "error".into();
                reply
            } else {
                serde_json::json!({"status": "aborted"})
            };
            if parent.msg_type == "execute_request" {
                self.finish_execution(
                    &parent.msg_id,
                    if running {
                        ExecutionStatus::Error
                    } else {
                        ExecutionStatus::Aborted
                    },
                );
            }
            clients.dispatch(&self.id, Channel::Shell, &msg(&reply_type, content));
            clients.dispatch(
                &self.id,
                Channel::IoPub,
                &msg("status", serde_json::json!({"execution_state": "idle"})),
            );
        }
        // Any execution not tracked in `unanswered` (such as a room or MCP
        // cell run) also stops when the kernel crashes.
        self.executions
            .finish_all_running(ExecutionStatus::Error, ExecutionStatus::Aborted);
    }

    /// Tell a boot in progress to stop waiting (see [`Core::boot`]), and
    /// return the counter's new value.
    fn abandon_boot(&self) -> u64 {
        let mut now = 0;
        self.abandon_boot.send_modify(|n| {
            *n = n.wrapping_add(1);
            now = *n;
        });
        now
    }

    /// Drop a dead kernel from the map, tell clients `status: dead`, and
    /// close them, as `jupyter_server` does when a kernel dies and is not
    /// restarted. `reason` goes in the `dead` status when known
    /// (`"lost"`); clients that don't know the key ignore it.
    fn remove_dead(self: &Arc<Self>, core: &Core, reason: Option<&str>) {
        // Busy from before it leaves the map until its launch is dropped.
        let mut ending = core.gate.ending(&self.id);
        {
            let mut map = core.kernels.write().unwrap();
            match map.get(&self.id) {
                Some(k) if Arc::ptr_eq(k, self) => map.remove(&self.id),
                // Already removed by `shutdown`, which reports it.
                _ => return,
            };
        }
        core.keep_log(self);
        self.executions
            .finish_all_running(ExecutionStatus::Aborted, ExecutionStatus::Aborted);
        tracing::warn!(kernel = %self.id, "kernel died");
        self.set_state("dead");
        let mut status = serde_json::json!({"execution_state": "dead"});
        if let Some(reason) = reason {
            status["reason"] = reason.into();
        }
        self.announce("status", status);
        self.alive.send_replace(false);
        self.clients.lock().unwrap().discard_parked(&self.id);
        ending.launched = self.launched.lock().unwrap().take();
    }

    /// A message the server itself injects, such as `status: restarting`.
    fn announce(&self, msg_type: &str, content: serde_json::Value) {
        let msg = Message::new(msg_type, "server", "server", &content);
        self.clients
            .lock()
            .unwrap()
            .dispatch(&self.id, Channel::IoPub, &msg);
    }
}

type KernelMap = RwLock<HashMap<String, Arc<RunningKernel>>>;

/// What launching a kernel takes, shared with the task that pumps each
/// kernel's messages, so that task can launch it again after a crash.
struct Core {
    provisioner: Arc<dyn Provisioner>,
    transports: Arc<dyn TransportFactory>,
    kernels: KernelMap,
    config: KernelManagerConfig,
    /// The logs of the last [`ENDED_LOGS`] kernels to leave the map, newest
    /// last, so a client can still read why a kernel died.
    ended: Mutex<VecDeque<(String, Arc<KernelLog>)>>,
    /// What answers the host API, and the version `hello` reports. Unset,
    /// kernels get no host comm.
    host: OnceLock<(std::sync::Weak<dyn ganymede_host::Responder>, String)>,
    /// What `/api/kernelspecs` says about the gateway. Unset, the answer
    /// has no `gateway` key.
    gateway: OnceLock<Arc<dyn GatewayStatus>>,
    gate: Arc<LaunchGate>,
}

/// Which kernels have a process that the map may not show, and whether
/// anything may be launched (see [`KernelManager::hold_launches`]).
#[derive(Default)]
struct LaunchGate(Mutex<Gate>);

#[derive(Default)]
struct Gate {
    holds: usize,
    /// The kernel id of each launch in flight, and of each kernel that has
    /// left the map while its process may still run.
    unlisted: Vec<String>,
}

/// One launch in flight, which [`Core::launch`] takes as proof that it was
/// let through. Also what [`Ending`] is counted by.
struct Launching {
    gate: Arc<LaunchGate>,
    id: String,
}

impl LaunchGate {
    fn lock(&self) -> std::sync::MutexGuard<'_, Gate> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Let a launch of kernel `id` through, unless launches are held.
    fn begin(self: &Arc<Self>, id: &str) -> Result<Launching> {
        let mut gate = self.lock();
        if gate.holds > 0 {
            return Err(ApiError::new(503, "the server is restarting"));
        }
        Ok(self.enter(&mut gate, id))
    }

    /// Another attempt of a launch let through before, by a boot: its
    /// kernel counts as busy until the boot ends, so this can't follow a
    /// hold that found nothing busy.
    fn again(self: &Arc<Self>, id: &str) -> Launching {
        self.enter(&mut self.lock(), id)
    }

    fn enter(self: &Arc<Self>, gate: &mut Gate, id: &str) -> Launching {
        gate.unlisted.push(id.to_string());
        Launching {
            gate: self.clone(),
            id: id.to_string(),
        }
    }

    /// Count kernel `id` as busy until the returned value is dropped: for
    /// one about to leave the map.
    fn ending(self: &Arc<Self>, id: &str) -> Ending {
        Ending {
            launched: None,
            _entry: self.again(id),
        }
    }
}

impl Drop for Launching {
    fn drop(&mut self) {
        let mut gate = self.gate.lock();
        if let Some(i) = gate.unlisted.iter().position(|id| *id == self.id) {
            gate.unlisted.swap_remove(i);
        }
    }
}

/// A kernel that has left the map, with the launch whose process may still
/// run. The launch is dropped first, which kills that process if nothing
/// ended it, as when the future ending it is itself dropped.
struct Ending {
    launched: Option<LaunchedKernel>,
    _entry: Launching,
}

/// While one is held, the manager launches nothing: see
/// [`KernelManager::hold_launches`].
#[must_use = "launches are held only until this is dropped"]
pub struct LaunchHold(Arc<LaunchGate>);

impl Drop for LaunchHold {
    fn drop(&mut self) {
        self.0.lock().holds -= 1;
    }
}

/// A restart under way: [`RunningKernel::booting`] set, under the lifecycle
/// lock. A restart future dropped part way would leave the flag set, so
/// [`KernelManager::busy`] would name the kernel for good, with no kernel
/// behind it or one that was never waited for. Dropped before
/// [`Self::done`], this hands the lock to a task that boots whatever session
/// the kernel has, launching again if it is dead, as the restart would have.
/// A death while `booting` was set was not reported; the boot sees to that.
struct Booting {
    held: Option<BootingKernel>,
}

/// The kernel, its manager, [`RunningKernel::abandon_boot`] as it was, and
/// the kernel's lock.
type BootingKernel = (
    Arc<RunningKernel>,
    Arc<Core>,
    u64,
    tokio::sync::OwnedMutexGuard<()>,
);

impl Booting {
    fn new(
        kernel: Arc<RunningKernel>,
        core: Arc<Core>,
        since: u64,
        lock: tokio::sync::OwnedMutexGuard<()>,
    ) -> Self {
        kernel.booting.store(true, Ordering::SeqCst);
        Booting {
            held: Some((kernel, core, since, lock)),
        }
    }

    /// The restart came to its end: clear the flag and let go of the lock.
    fn done(mut self) {
        if let Some((kernel, ..)) = self.held.take() {
            kernel.booting.store(false, Ordering::SeqCst);
        }
    }
}

impl Drop for Booting {
    fn drop(&mut self) {
        let Some((kernel, core, since, lock)) = self.held.take() else {
            return;
        };
        // Outside a runtime there is nothing left to boot the kernel for.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            kernel.booting.store(false, Ordering::SeqCst);
            return;
        };
        runtime.spawn(async move {
            let _lock = lock;
            if core.ensure_listed(&kernel).is_ok() {
                let _ = core.boot(&kernel, since).await;
            }
        });
    }
}

/// Logs kept for kernels that have been shut down or left dead.
const ENDED_LOGS: usize = 32;

impl Core {
    /// Keep `kernel`'s log readable after it leaves the map. A kernel
    /// with no process of its own has no log to keep: it goes on
    /// answering `no_process` until it is forgotten (404).
    fn keep_log(&self, kernel: &RunningKernel) {
        if kernel.session().pid().is_some() {
            self.keep_ended(&kernel.id, kernel.log.clone());
        }
    }

    /// Keep `log` as that of the ended kernel `id`.
    fn keep_ended(&self, id: &str, log: Arc<KernelLog>) {
        let mut ended = self.ended.lock().unwrap();
        ended.retain(|(i, _)| i != id);
        if ended.len() == ENDED_LOGS {
            ended.pop_front();
        }
        ended.push_back((id.to_string(), log));
    }

    fn ended_log(&self, id: &str) -> Option<Arc<KernelLog>> {
        let ended = self.ended.lock().unwrap();
        ended
            .iter()
            .find(|(i, _)| i == id)
            .map(|(_, log)| log.clone())
    }
}

/// Where `/api/kernelspecs` finds the gateway's status, from the gateway's
/// last refresh. The server that runs kernels on one supplies it; without
/// one the answer has no `gateway` key.
pub trait GatewayStatus: Send + Sync {
    fn gateway_status(&self) -> GatewayModel;
}

#[derive(Default)]
struct InFlightLaunches {
    next_id: AtomicU64,
    active: Mutex<Vec<InFlightLaunch>>,
    changed: Notify,
}

struct InFlightLaunch {
    id: u64,
    path: Option<String>,
    cwd: Option<PathBuf>,
}

struct InFlightLaunchGuard {
    tracker: Arc<InFlightLaunches>,
    id: u64,
}

impl InFlightLaunches {
    fn enter(self: &Arc<Self>, path: Option<&str>) -> InFlightLaunchGuard {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(InFlightLaunch {
                id,
                path: path.map(str::to_string),
                cwd: None,
            });
        InFlightLaunchGuard {
            tracker: self.clone(),
            id,
        }
    }

    fn set_cwd(&self, id: u64, cwd: &std::path::Path) {
        let mut active = self.active.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = active.iter_mut().find(|e| e.id == id) {
            entry.cwd = Some(cwd.to_path_buf());
        }
        drop(active);
        self.changed.notify_waiters();
    }

    async fn wait_for_mount(&self, mount_name: &str, canonical_root: &std::path::Path) {
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let matching = {
                let active = self.active.lock().unwrap_or_else(|e| e.into_inner());
                active.iter().any(|entry| {
                    let cwd_match = entry.cwd.as_deref().is_some_and(|cwd| {
                        cwd == canonical_root || cwd.starts_with(canonical_root)
                    });
                    let path_match = entry.path.as_deref().is_some_and(|p| {
                        let norm = ganymede_contents::normalize_api_path(p);
                        ganymede_contents::path_under(&norm, mount_name).is_some()
                    });
                    // Any launch still inside the synchronous `resolve_cwd`
                    // call hasn't recorded its canonical `cwd` yet; wait for
                    // it so a relative or aliased path can't slip past.
                    let unresolved = entry.cwd.is_none();
                    cwd_match || path_match || unresolved
                })
            };
            if !matching {
                return;
            }
            notified.await;
        }
    }
}

impl InFlightLaunchGuard {
    fn set_cwd(&self, cwd: &std::path::Path) {
        self.tracker.set_cwd(self.id, cwd);
    }
}

impl Drop for InFlightLaunchGuard {
    fn drop(&mut self) {
        self.tracker
            .active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|e| e.id != self.id);
        self.tracker.changed.notify_waiters();
    }
}

pub struct KernelManager {
    specs: Arc<dyn KernelspecSource>,
    core: Arc<Core>,
    in_flight: Arc<InFlightLaunches>,
    pub started: String,
}

impl KernelManager {
    pub fn new(
        specs: Arc<dyn KernelspecSource>,
        provisioner: Arc<dyn Provisioner>,
        transports: Arc<dyn TransportFactory>,
        config: KernelManagerConfig,
    ) -> Self {
        KernelManager {
            specs,
            core: Arc::new(Core {
                provisioner,
                transports,
                kernels: RwLock::new(HashMap::new()),
                config,
                ended: Mutex::default(),
                host: OnceLock::new(),
                gateway: OnceLock::new(),
                gate: Arc::default(),
            }),
            in_flight: Arc::default(),
            started: now_iso(),
        }
    }

    pub fn config(&self) -> &KernelManagerConfig {
        &self.core.config
    }

    /// Launch nothing until the returned hold, and every other, is dropped.
    /// Meanwhile a start or restart fails with 503 before it touches
    /// anything, and a kernel that crashes is not restarted: it is left
    /// dead. A kernel still starting goes on starting, retries included.
    ///
    /// For a host about to hand its kernels to a new image: take the hold,
    /// then wait for `busy` to be empty. From then until the hold drops
    /// nothing is launched, so `hand_off` sees every process there is.
    pub fn hold_launches(&self) -> LaunchHold {
        self.core.gate.lock().holds += 1;
        LaunchHold(self.core.gate.clone())
    }

    /// Close every kernel's host comm and its subshell
    /// ([`ganymede_host::HostLink::close`]), all at once, waiting at most
    /// `limit`. No comm is opened again until a kernel is launched or
    /// adopted: for a host about to hand its kernels to a new image.
    pub async fn close_host_comms(&self, limit: Duration) {
        let kernels: Vec<_> = self
            .core
            .kernels
            .read()
            .unwrap()
            .values()
            .cloned()
            .collect();
        // Each link stays where it is, so the pump goes on keeping the
        // comm's traffic from clients.
        let closing: Vec<_> = kernels
            .iter()
            .filter_map(|k| k.host.lock().unwrap().as_ref().map(|h| h.close()))
            .collect();
        if tokio::time::timeout(limit, futures::future::join_all(closing))
            .await
            .is_err()
        {
            tracing::warn!("some kernels did not close the host comm within {limit:?}");
        }
    }

    /// Report `status` as the gateway's in `/api/kernelspecs`, beside the
    /// kernelspecs. Set once, by the server that runs kernels on one; a
    /// second call is ignored.
    pub fn set_gateway_status(&self, status: Arc<dyn GatewayStatus>) {
        let _ = self.core.gateway.set(status);
    }

    /// Answer the host API (`docs/host-api.md`) for kernels booted from
    /// now on, reporting `version` in `hello`. Set once; a second call is
    /// ignored. The manager keeps only a weak reference: the responder
    /// usually holds the server's state, which holds this manager, so the
    /// caller keeps it alive for as long as the server runs.
    pub fn set_host(&self, responder: &Arc<dyn ganymede_host::Responder>, version: &str) {
        let _ = self
            .core
            .host
            .set((Arc::downgrade(responder), version.to_string()));
    }

    // ----- kernelspecs -------------------------------------------------

    pub fn kernelspecs(&self) -> Result<KernelspecsModel> {
        let specs = self.specs.list()?;
        let default = self
            .core
            .config
            .default_kernel
            .clone()
            .or_else(|| specs.first().map(|s| s.name.clone()))
            .unwrap_or_default();
        Ok(KernelspecsModel {
            default,
            kernelspecs: specs
                .into_iter()
                .map(|s| (s.name.clone(), spec_model(&s, &self.core.config.base_url)))
                .collect(),
            gateway: self
                .core
                .gateway
                .get()
                .map(|status| status.gateway_status()),
        })
    }

    /// The directory a kernelspec's resource files (logos) live in.
    pub fn kernelspec_resource_dir(&self, name: &str) -> Result<PathBuf> {
        Ok(self.specs.get(name)?.resource_dir)
    }

    pub fn kernelspec(&self, name: &str) -> Result<KernelspecModel> {
        Ok(spec_model(
            &self.specs.get(name)?,
            &self.core.config.base_url,
        ))
    }

    // ----- kernels -----------------------------------------------------

    pub fn list(&self) -> Vec<KernelModel> {
        let mut v: Vec<_> = self
            .core
            .kernels
            .read()
            .unwrap()
            .values()
            .map(|k| k.model())
            .collect();
        v.sort_by(|a, b| a.id.cmp(&b.id));
        v
    }

    pub fn get(&self, id: &str) -> Result<Arc<RunningKernel>> {
        self.core
            .kernels
            .read()
            .unwrap()
            .get(id)
            .cloned()
            .ok_or_else(|| ApiError::not_found(format!("kernel {id}")))
    }

    pub fn model(&self, id: &str) -> Result<KernelModel> {
        Ok(self.get(id)?.model())
    }

    /// Launch a kernel. `path` is the API path of the directory to run it
    /// in, as `POST /api/kernels` takes it; a session passes its notebook's
    /// directory.
    pub async fn start(&self, name: Option<&str>, path: Option<&str>) -> Result<KernelModel> {
        self.start_for_session(name, path, None).await
    }

    /// [`Self::start`], with `JPY_SESSION_NAME` set to `session_name`
    /// (see [`Self::session_name`]).
    pub async fn start_for_session(
        &self,
        name: Option<&str>,
        path: Option<&str>,
        session_name: Option<String>,
    ) -> Result<KernelModel> {
        self.start_with_env(name, path, session_name, Vec::new())
            .await
    }

    /// [`Self::start_for_session`], with `env` set in every launch of the
    /// kernel, restarts included, over the kernelspec's own.
    pub async fn start_with_env(
        &self,
        name: Option<&str>,
        path: Option<&str>,
        session_name: Option<String>,
        env: Vec<(String, String)>,
    ) -> Result<KernelModel> {
        let name = match name {
            Some(n) => n.to_string(),
            None => self.kernelspecs()?.default,
        };
        if name.is_empty() {
            return Err(ApiError::bad_request(
                "no kernel name given and no kernelspecs installed",
            ));
        }
        let spec = self.specs.get(&name)?;
        let id = uuid::Uuid::new_v4().to_string();
        // Held until the kernel is listed, so `busy` can't miss it.
        let launching = self.core.gate.begin(&id)?;
        // Register the launch before resolving `cwd` so a concurrent
        // `shutdown_for_mount` waits until this kernel is inserted (or fails
        // to resolve) before detaching the mount (#1013).
        let in_flight = self.in_flight.enter(path);
        // The kernel runs in the notebook's directory, or the nearest
        // existing directory above it, or the contents root (or mount root),
        // as it does under jupyter_server. A path that would leave its root
        // is confined to that root.
        let resolved_cwd = self.resolve_cwd(path)?;
        in_flight.set_cwd(&resolved_cwd);
        let cwd = Some(resolved_cwd);
        let log = Arc::new(KernelLog::default());
        let (session, launched) = self
            .core
            .launch(
                &spec,
                cwd.clone(),
                session_name.clone(),
                &env,
                &log,
                &launching,
            )
            .await?;
        let provider = launched.process.is_provider();
        let kernel = Arc::new(RunningKernel {
            id: id.clone(),
            name: spec.name.clone(),
            spec,
            started: now_iso(),
            cwd,
            session_name: Mutex::new(session_name),
            env,
            session: RwLock::new(session.clone()),
            launched: Mutex::new(Some(launched)),
            host: Mutex::default(),
            clients: Mutex::default(),
            alive: watch::channel(true).0,
            booting: AtomicBool::new(true),
            abandon_boot: watch::channel(0).0,
            start_failure: Mutex::new(None),
            lifecycle: Arc::default(),
            last_activity: Mutex::new(now_iso()),
            execution_state: Mutex::new("starting".into()),
            assumed_state: AtomicBool::new(false),
            adopted_session: OnceLock::new(),
            unanswered: Mutex::default(),
            crashes: Mutex::default(),
            losses: Mutex::default(),
            asked_to_exit: AtomicBool::new(false),
            log,
            notebook: Mutex::new(None),
            executions: ExecutionHistory::default(),
            provider: AtomicBool::new(provider),
        });
        let guard = kernel.lifecycle.clone().lock_owned().await;
        kernel.pump(&session, Arc::downgrade(&self.core));
        self.core
            .kernels
            .write()
            .unwrap()
            .insert(id.clone(), kernel.clone());
        drop(in_flight);
        // Answer once the process is running, as jupyter_server does: its
        // start returns before the kernel's first reply. The handshake runs
        // in the background, holding the lifecycle lock so a shutdown or
        // restart waits for it, and clients can connect meanwhile. A kernel
        // that never answers is reported dead and removed, as one that
        // dies later is.
        let (core, booting) = (self.core.clone(), kernel.clone());
        tokio::spawn(async move {
            let _guard = guard;
            let _ = core.boot(&booting, 0).await;
        });
        Ok(kernel.model())
    }

    /// Resolves the OS working directory for a kernel started for `path`.
    pub fn resolve_cwd(&self, path: Option<&str>) -> Result<PathBuf> {
        if let Some(resolver) = &self.core.config.root_resolver {
            return resolver.resolve_cwd(path);
        }
        Ok(match path {
            Some(p) => ganymede_contents::kernel_cwd(&self.core.config.root_dir, p),
            None => self.core.config.root_dir.clone(),
        })
    }

    /// The `JPY_SESSION_NAME` jupyter_server gives a session's kernel: the
    /// directory the kernel runs in for the session's API `path`, joined
    /// with the session's `name` (`SessionManager.get_kernel_env`).
    pub fn session_name(&self, path: &str, name: &str) -> String {
        self.resolve_cwd(Some(path))
            .unwrap_or_else(|_| self.core.config.root_dir.clone())
            .join(name)
            .to_string_lossy()
            .into_owned()
    }

    /// Change the `JPY_SESSION_NAME` of `id`'s next launch, as
    /// jupyter_server does when a session's path or name changes. The
    /// running process keeps the value it started with.
    pub fn set_session_name(&self, id: &str, session_name: String) -> Result<()> {
        *self.get(id)?.session_name.lock().unwrap() = Some(session_name);
        Ok(())
    }

    /// Record or clear the notebook API path associated with kernel `id`
    /// through a Jupyter session.
    pub fn set_notebook(&self, id: &str, notebook: Option<String>) -> Result<()> {
        *self.get(id)?.notebook.lock().unwrap() = notebook;
        Ok(())
    }

    /// Recent executions for kernel `id`, newest first, up to `limit`.
    /// Returns 404 when `id` is unknown or has been shut down.
    pub fn kernel_executions(&self, id: &str, limit: usize) -> Result<Vec<KernelExecution>> {
        Ok(self.get(id)?.executions(limit))
    }

    /// Recent executions across all running kernels, newest first, up to
    /// `limit`.
    pub fn executions(&self, limit: usize) -> Vec<KernelExecution> {
        if limit == 0 {
            return Vec::new();
        }
        let kernels: Vec<Arc<RunningKernel>> = self
            .core
            .kernels
            .read()
            .unwrap()
            .values()
            .cloned()
            .collect();
        let mut all: Vec<(u64, KernelExecution)> = kernels
            .iter()
            .flat_map(|k| k.executions.list_with_seq())
            .collect();
        all.sort_by_key(|a| std::cmp::Reverse(a.0));
        all.truncate(limit);
        all.into_iter().map(|(_, record)| record).collect()
    }

    /// Wait for a start or restart of `id` in progress, and its model once
    /// the kernel has answered. 404 when the kernel did not come up: it was
    /// reported dead and removed, saying why when the boot failed.
    pub async fn wait_started(&self, id: &str) -> Result<KernelModel> {
        let kernel = self.get(id)?;
        let _guard = kernel.lifecycle.lock().await;
        if let Err(e) = self.core.ensure_listed(&kernel) {
            return match kernel.start_failure.lock().unwrap().clone() {
                Some(why) => Err(ApiError::new(
                    e.status,
                    format!("kernel {id} did not start: {why}"),
                )),
                None => Err(e),
            };
        }
        // A boot that a shutdown or restart cut short, or a crash not yet
        // handled, leaves the kernel listed with no running session.
        if !kernel.session().is_alive() {
            return Err(ApiError::new(
                409,
                format!(
                    "kernel {id} has no running session (shutting down, restarting or crashed)"
                ),
            ));
        }
        Ok(kernel.model())
    }

    /// Shut `id` down and forget it. Dropping this future once the kernel
    /// is shutting down kills it.
    pub async fn shutdown(&self, id: &str) -> Result<()> {
        self.shutdown_because(id, "at a client's request").await
    }

    /// [`Self::shutdown`], saying why in the kernel's log. A start or
    /// restart still waiting for the kernel to answer stops waiting.
    async fn shutdown_because(&self, id: &str, why: &str) -> Result<()> {
        self.shutdown_if(id, why, true, |_| true).await.map(|_| ())
    }

    /// Shut `id` down if `still` holds once its lifecycle lock is held, so
    /// a check made earlier can't act on a kernel that changed since.
    /// `Ok(false)`: left running. With `abandon`, a boot holding the lock
    /// is told to let it go.
    ///
    /// Dropping this future while the kernel is shutting down kills it.
    async fn shutdown_if(
        &self,
        id: &str,
        why: &str,
        abandon: bool,
        still: impl FnOnce(&RunningKernel) -> bool,
    ) -> Result<bool> {
        let kernel = self.get(id)?;
        let _guard = if abandon {
            kernel.lock_abandoning().await.1
        } else {
            kernel.lifecycle.clone().lock_owned().await
        };
        self.core.ensure_listed(&kernel)?;
        if !still(&kernel) {
            return Ok(false);
        }
        kernel.log.host(&format!("shutting down {why}"));
        let mut ending = self.core.gate.ending(id);
        self.core.kernels.write().unwrap().remove(id);
        self.core.keep_log(&kernel);
        kernel
            .executions
            .finish_all_running(ExecutionStatus::Aborted, ExecutionStatus::Aborted);
        ending.launched = kernel.launched.lock().unwrap().take();
        let result = kernel
            .session()
            .shutdown(false, self.core.config.shutdown_grace)
            .await;
        kernel.set_state("dead");
        kernel.alive.send_replace(false);
        kernel.clients.lock().unwrap().discard_parked(&kernel.id);
        drop(ending);
        // The kernel is gone from the map and marked dead whatever the
        // escalation reported, so the delete succeeded, as jupyter_server
        // answers it (#171).
        if let Err(e) = result {
            tracing::warn!(kernel = %id, "kernel removed, but shutdown reported: {e}");
        }
        Ok(true)
    }

    /// Up to `limit` lines of `id`'s log: the newest without `after`,
    /// otherwise the oldest with `seq` above `after` (see
    /// [`KernelLog::read`]). A kernel with no process of its own
    /// (in-process, or on a gateway) has none, and says why. The logs of
    /// the last kernels shut down or left dead stay readable.
    pub fn log(&self, id: &str, after: Option<u64>, limit: usize) -> Result<KernelLogModel> {
        let kernel = match self.get(id) {
            Ok(kernel) => kernel,
            // A kernel shut down or left dead keeps its log for a while:
            // the reason it died is what a client wants to read.
            Err(e) => {
                let log = self.core.ended_log(id).ok_or(e)?;
                let (lines, last_seq) = log.read(after, limit);
                return Ok(KernelLogModel {
                    kernel_id: id.to_string(),
                    lines,
                    last_seq,
                    reason: None,
                });
            }
        };
        if kernel.session().pid().is_none() {
            return Ok(KernelLogModel {
                kernel_id: kernel.id.clone(),
                lines: vec![],
                last_seq: 0,
                reason: Some("no_process".into()),
            });
        }
        let (lines, last_seq) = kernel.log.read(after, limit);
        Ok(KernelLogModel {
            kernel_id: kernel.id.clone(),
            lines,
            last_seq,
            reason: None,
        })
    }

    pub async fn interrupt(&self, id: &str) -> Result<()> {
        let kernel = self.get(id)?;
        kernel.session().interrupt().await?;
        kernel.touch();
        Ok(())
    }

    /// Same id, same client queues, new process. Clients see `status: restarting`
    /// as they do from `jupyter_server`.
    /// On failure the kernel is reported dead and removed.
    pub async fn restart(&self, id: &str) -> Result<KernelModel> {
        let kernel = self.get(id)?;
        // Before anything is stopped: a restart refused now changes nothing.
        let launching = self.core.gate.begin(id)?;
        // A start still waiting for its kernel to answer stops: this
        // restart replaces that kernel anyway. The value is taken as this
        // queues, not once the lock is held, so a shutdown or restart that
        // queues behind this one still stops this one's boot.
        let (since, guard) = kernel.lock_abandoning().await;
        self.core.ensure_listed(&kernel)?;
        // A shutdown or restart queued meanwhile replaces this one: don't
        // launch a kernel only for its boot to stop at once.
        if *kernel.abandon_boot.borrow() != since {
            return Err(ApiError::new(
                409,
                format!("kernel {id} was shut down or restarted while restarting"),
            ));
        }
        // Cleared by the boot below. Dropped before then, as when the
        // client goes away, it is finished by a task of its own.
        let booting = Booting::new(kernel.clone(), self.core.clone(), since, guard);
        kernel.log.host("restarting at a client's request");
        kernel.announce(
            "status",
            serde_json::json!({"execution_state": "restarting"}),
        );
        kernel.set_state("restarting");
        let old = kernel.session();
        let _ = old.shutdown(true, self.core.config.shutdown_grace).await;
        // The new kernel reuses the id, so its connection file has the same
        // path. Dropping the old launch removes that file; do it before the
        // new kernel can read it, not after.
        kernel.launched.lock().unwrap().take();
        if let Err(e) = self.core.relaunch(&kernel, &launching).await {
            tracing::warn!(kernel = %id, "kernel failed to restart: {e}");
            kernel.remove_dead(&self.core, None);
            booting.done();
            return Err(e);
        }
        let booted = self.core.boot(&kernel, since).await;
        booting.done();
        booted?;
        kernel.touch();
        Ok(kernel.model())
    }

    /// Shut down kernels idle longer than the configured limit with no
    /// clients connected. Returns the ids culled.
    pub async fn cull_idle(&self) -> Vec<String> {
        self.cull_idle_unless(|| false).await
    }

    /// [`Self::cull_idle`], which starts no further cull once `stop` says
    /// so. One under way runs to its end, and counts in [`Self::busy`].
    pub async fn cull_idle_unless(&self, stop: impl Fn() -> bool) -> Vec<String> {
        let Some(limit) = self.core.config.cull_idle else {
            return vec![];
        };
        // Checked again under each kernel's lifecycle lock: a client can
        // connect, or a cell start, while earlier candidates shut down.
        let cullable = |k: &RunningKernel| {
            k.clients.lock().unwrap().connections() == 0
                && k.execution_state.lock().unwrap().as_str() == "idle"
                && idle_longer_than(
                    &k.last_activity.lock().unwrap(),
                    jiff::Timestamp::now(),
                    limit,
                )
        };
        let candidates: Vec<String> = self
            .core
            .kernels
            .read()
            .unwrap()
            .values()
            .filter(|k| cullable(k))
            .map(|k| k.id.clone())
            .collect();
        let mut culled = vec![];
        for id in candidates {
            if let Ok(true) = self
                .shutdown_if(&id, "after being idle", false, |k| {
                    let idle = !stop() && cullable(k);
                    if idle {
                        tracing::info!(kernel = %id, "culling idle kernel");
                    }
                    idle
                })
                .await
            {
                culled.push(id);
            }
        }
        culled
    }

    /// Shut every kernel down at once, so N hung kernels take one grace
    /// period, not N, against a service manager's stop timeout.
    pub async fn shutdown_all(&self) {
        let ids: Vec<String> = self.core.kernels.read().unwrap().keys().cloned().collect();
        futures::future::join_all(
            ids.iter()
                .map(|id| self.shutdown_because(id, "as the server stops")),
        )
        .await;
    }

    /// Shut down every running kernel rooted inside `canonical_root` (matching
    /// its working directory) or associated with a notebook session under
    /// `mount_name`, waiting for every matching kernel to exit before
    /// returning. Kernels belonging to other mounts stay untouched.
    pub async fn shutdown_for_mount(&self, mount_name: &str, canonical_root: &std::path::Path) {
        self.in_flight
            .wait_for_mount(mount_name, canonical_root)
            .await;
        let ids: Vec<String> =
            self.core
                .kernels
                .read()
                .unwrap()
                .values()
                .filter(|k| {
                    let cwd_match = k.cwd.as_deref().is_some_and(|cwd| {
                        cwd == canonical_root || cwd.starts_with(canonical_root)
                    });
                    let nb_match = k.notebook().is_some_and(|nb| {
                        let norm = ganymede_contents::normalize_api_path(&nb);
                        ganymede_contents::path_under(&norm, mount_name).is_some()
                    });
                    cwd_match || nb_match
                })
                .map(|k| k.id.clone())
                .collect();
        let why = format!("because mount {mount_name:?} was removed");
        futures::future::join_all(ids.iter().map(|id| self.shutdown_because(id, &why))).await;
    }

    pub fn connections(&self) -> usize {
        self.core
            .kernels
            .read()
            .unwrap()
            .values()
            .map(|k| k.clients.lock().unwrap().connections())
            .sum()
    }

    pub fn last_activity(&self) -> String {
        self.core
            .kernels
            .read()
            .unwrap()
            .values()
            .map(|k| k.last_activity.lock().unwrap().clone())
            .max()
            .unwrap_or_else(|| self.started.clone())
    }
}

impl Core {
    /// `kernel`'s session `session_id` died with nothing asking it to.
    /// Restart the kernel under the same id, as `jupyter_client`'s
    /// `KernelRestarter` does: clients see `status: restarting`, then the
    /// new kernel's own statuses. After `restart_limit` crashes in a row,
    /// each within [`STABLE_START`] of the last restart, it is left dead.
    /// An app's kernel that the platform ended (`lost`) has its own count:
    /// after `lost_restart_limit` losses in a row, each within
    /// `lost_restart_window` of the last, it is left dead with
    /// `reason: lost`. `restart_limit` 0 leaves it dead after either.
    async fn crashed(self: Arc<Self>, kernel: Arc<RunningKernel>, session_id: String) {
        // Read before the lock, so a shutdown or restart that queues
        // behind this handler still stops its boot.
        let since = *kernel.abandon_boot.borrow();
        let _guard = kernel.lifecycle.lock().await;
        // A shutdown or restart that held the lock first has already
        // dealt with this session.
        if self.ensure_listed(&kernel).is_err() || kernel.session().session_id() != session_id {
            return;
        }
        // An app's kernel that the platform ended, as iOS ends a suspended
        // app's web content (docs/in-app-kernel.md).
        let (lost, restartable) =
            kernel
                .launched
                .lock()
                .unwrap()
                .as_ref()
                .map_or((false, true), |l| {
                    (
                        l.process.exit_reason() == Some("lost"),
                        l.process.restartable(),
                    )
                });
        let reason = lost.then_some("lost");
        let now = tokio::time::Instant::now();
        let limit = self.config.restart_limit;
        if !restartable {
            // A provider that went away leaves nothing to run it again
            // (#983), so it is dead at once, whatever the limits say.
            kernel
                .log
                .host("the process that ran the kernel went away; it is not restarted");
            kernel.answer_for_crashed_kernel(GONE_TEXT);
            kernel.remove_dead(&self, reason);
            return;
        }
        if limit == 0 {
            kernel.log.host("the kernel died; restarts are off");
            kernel.answer_for_crashed_kernel(if lost {
                LOST_OFF_TEXT
            } else {
                "The kernel died."
            });
            kernel.remove_dead(&self, reason);
            return;
        }
        // Before anything says it restarts.
        let launching = match self.gate.begin(&kernel.id) {
            Ok(launching) => launching,
            Err(e) => {
                kernel
                    .log
                    .host(&format!("the kernel died; not restarted: {}", e.message));
                kernel.answer_for_crashed_kernel(if lost {
                    "The system ended the kernel; it was not restarted."
                } else {
                    "The kernel died."
                });
                kernel.remove_dead(&self, reason);
                return;
            }
        };
        let mut status = serde_json::json!({"execution_state": "restarting"});
        let why = if lost {
            let n = kernel
                .losses
                .lock()
                .unwrap()
                .record(now, self.config.lost_restart_window);
            let lost_limit = self.config.lost_restart_limit;
            if n > lost_limit {
                // Kernel failures log at `warn`, never `error` (#431).
                let window = self.config.lost_restart_window.as_secs();
                if lost_limit == 0 {
                    kernel
                        .log
                        .host("the platform ended the kernel; restarts are off");
                    kernel.answer_for_crashed_kernel(LOST_OFF_TEXT);
                } else {
                    tracing::warn!(kernel = %kernel.id, "the platform ended the kernel {n} times in a row; leaving it dead");
                    kernel.log.host(&format!(
                        "the platform ended the kernel {n} times, each within {window}s of the last; leaving it dead"
                    ));
                    kernel.answer_for_crashed_kernel(
                        "The system ended the kernel too often; it was not restarted.",
                    );
                }
                kernel.remove_dead(&self, reason);
                return;
            }
            tracing::info!(kernel = %kernel.id, "the app's kernel was lost; restarting it ({n}/{lost_limit})");
            kernel.log.host(&format!(
                "the platform ended the kernel; restarting it ({n}/{lost_limit})"
            ));
            // Clients that don't know the key ignore it.
            status["reason"] = "lost".into();
            LOST_TEXT
        } else {
            let count = kernel.crashes.lock().unwrap().record(now, STABLE_START);
            if count > limit {
                // Kernel failures log at `warn`, never `error`: crash
                // reporting sends Ganymede's `error` events, and a kernel
                // that dies or won't start is the user's code or
                // environment, not a crash (docs/privacy.md, #431).
                tracing::warn!(kernel = %kernel.id, "kernel crashed {count} times in a row; leaving it dead");
                kernel.log.host(&format!(
                    "the kernel died {count} times in a row; leaving it dead"
                ));
                kernel.answer_for_crashed_kernel("The kernel died.");
                kernel.remove_dead(&self, None);
                return;
            }
            tracing::warn!(kernel = %kernel.id, "kernel died; restarting it ({count}/{limit})");
            kernel
                .log
                .host(&format!("the kernel died; restarting it ({count}/{limit})"));
            "The kernel died, and is being restarted."
        };
        kernel.booting.store(true, Ordering::SeqCst);
        kernel.answer_for_crashed_kernel(why);
        kernel.announce("status", status);
        kernel.set_state("restarting");
        kernel.launched.lock().unwrap().take();
        let relaunched = self.relaunch(&kernel, &launching).await;
        drop(launching);
        if let Err(e) = relaunched {
            tracing::warn!(kernel = %kernel.id, "kernel failed to restart: {e}");
            kernel.booting.store(false, Ordering::SeqCst);
            kernel.remove_dead(&self, None);
            return;
        }
        // On failure `boot` reports the kernel dead and removes it.
        if self.boot(&kernel, since).await.is_ok() {
            kernel.touch();
        }
    }

    /// Wait for the kernel's new session to answer, and launch it again on
    /// fresh ports when it dies or never answers: ports are free when
    /// picked but belong to whichever process binds them first, so two
    /// kernels launched at once can be given the same one. The engine's
    /// `Relaunch::start` does the same. Runs with `booting` set, under the
    /// lifecycle lock. On failure the kernel is reported dead and removed.
    ///
    /// `since` is [`RunningKernel::abandon_boot`] as it was when the
    /// caller queued for the lock. When a shutdown or restart changes it,
    /// the boot stops waiting, ends the session, and returns an error, leaving the kernel
    /// listed for the shutdown or restart to deal with (#727).
    async fn boot(self: &Arc<Self>, kernel: &Arc<RunningKernel>, since: u64) -> Result<()> {
        let mut abandon = kernel.abandon_boot.subscribe();
        let mut attempt = 1;
        let mut abandoned = false;
        // The platform ended the kernel's last failed attempt.
        let mut lost = false;
        let result = loop {
            let session = kernel.session();
            let answered = tokio::select! {
                r = session.nudge(self.config.startup_timeout) => Some(r),
                _ = abandon.wait_for(|n| *n != since) => None,
            };
            let e = match answered {
                Some(Ok(_)) => break Ok(()),
                Some(Err(e)) => e,
                None => {
                    abandoned = true;
                    let _ = session.shutdown(false, Duration::from_millis(200)).await;
                    kernel.launched.lock().unwrap().take();
                    break Err(ApiError::new(
                        409,
                        format!(
                            "kernel {} was shut down or restarted while starting",
                            kernel.id
                        ),
                    ));
                }
            };
            let _ = session.shutdown(false, Duration::from_millis(200)).await;
            // Kept if the next relaunch fails to start: the last attempt
            // that ran was ended by the platform, so the death is `lost`.
            let (was_lost, can_restart) =
                kernel
                    .launched
                    .lock()
                    .unwrap()
                    .take()
                    .map_or((false, true), |l| {
                        (
                            l.process.exit_reason() == Some("lost"),
                            l.process.restartable(),
                        )
                    });
            lost = was_lost;
            let retry = can_restart
                && matches!(
                    e,
                    HostError::KernelDied | HostError::Timeout(_) | HostError::SendTimeout
                );
            if !retry || attempt == START_ATTEMPTS {
                break Err(e.into());
            }
            tracing::warn!(kernel = %kernel.id, "kernel failed to start ({e}); launching again");
            kernel.log.host(&format!(
                "the kernel failed to start ({e}); launching it again"
            ));
            attempt += 1;
            let launching = self.gate.again(&kernel.id);
            if let Err(e) = self.relaunch(kernel, &launching).await {
                break Err(e);
            }
        };
        kernel.booting.store(false, Ordering::SeqCst);
        match result {
            Ok(()) => {
                let session = kernel.session();
                self.attach_host(kernel, &session);
                // The kernel answered, so it is idle unless a client's
                // request has made it busy since: the statuses for the
                // startup `kernel_info_request` are not tracked.
                {
                    let mut state = kernel.execution_state.lock().unwrap();
                    if matches!(state.as_str(), "starting" | "restarting") {
                        *state = "idle".into();
                    }
                }
                // A death while `booting` was set was not reported. Clients
                // can run cells before the boot ends (`start` answers
                // early), so one of them may have crashed it: restart it
                // as any other crash.
                if !session.is_alive() {
                    kernel.session_died(session.session_id(), self);
                }
                Ok(())
            }
            Err(e) if abandoned => {
                tracing::info!(kernel = %kernel.id, "stopped waiting for the kernel to start");
                kernel.log.host(
                    "stopped waiting for the kernel to answer: it is being shut down or restarted",
                );
                // The shutdown or restart that cut the boot short normally
                // holds the lock next. If its caller went away before
                // taking it, the dead session is handled as any death: a
                // crash handler queued behind a shutdown or restart finds
                // the kernel removed or its session replaced.
                let session = kernel.session();
                if !session.is_alive() {
                    kernel.session_died(session.session_id(), self);
                }
                Err(e)
            }
            Err(e) => {
                tracing::warn!(kernel = %kernel.id, "kernel failed to start: {e}");
                kernel.log.host(&format!("the kernel failed to start: {e}"));
                *kernel.start_failure.lock().unwrap() = Some(e.message.clone());
                // A kernel the platform keeps ending before it answers is
                // dead for that reason, as one capped after it started.
                kernel.remove_dead(self, lost.then_some("lost"));
                Err(e)
            }
        }
    }

    /// Open the host API's comm with `kernel`'s session, when something
    /// answers it.
    fn attach_host(&self, kernel: &RunningKernel, session: &KernelSession) {
        let responder = self.host.get().and_then(|(r, v)| Some((r.upgrade()?, v)));
        if let Some((responder, version)) = responder {
            // Stored under the lock the pump checks, so none of the comm's
            // traffic reaches clients before the link is in.
            let mut host = kernel.host.lock().unwrap();
            let caller = ganymede_host::Caller {
                kernel_id: kernel.id.clone(),
            };
            *host = Some(ganymede_host::attach(session, caller, responder, version));
        }
    }

    /// Launch a new session for `kernel` and pump it to the clients.
    async fn relaunch(
        self: &Arc<Self>,
        kernel: &Arc<RunningKernel>,
        launching: &Launching,
    ) -> Result<()> {
        let session_name = kernel.session_name.lock().unwrap().clone();
        let (session, launched) = self
            .launch(
                &kernel.spec,
                kernel.cwd.clone(),
                session_name,
                &kernel.env,
                &kernel.log,
                launching,
            )
            .await?;
        let is_provider = launched.process.is_provider();
        *kernel.session.write().unwrap() = session.clone();
        *kernel.launched.lock().unwrap() = Some(launched);
        kernel.provider.store(is_provider, Ordering::SeqCst);
        // Requests to the old session will never be answered by this one.
        kernel.unanswered.lock().unwrap().clear();
        kernel
            .executions
            .finish_all_running(ExecutionStatus::Aborted, ExecutionStatus::Aborted);
        kernel.asked_to_exit.store(false, Ordering::SeqCst);
        kernel.pump(&session, Arc::downgrade(self));
        Ok(())
    }

    /// 404 when `kernel` has left the map, as it can while a caller waits
    /// for its lifecycle lock.
    fn ensure_listed(&self, kernel: &Arc<RunningKernel>) -> Result<()> {
        match self.kernels.read().unwrap().get(&kernel.id) {
            Some(k) if Arc::ptr_eq(k, kernel) => Ok(()),
            _ => Err(ApiError::not_found(format!("kernel {}", kernel.id))),
        }
    }

    /// The only launch there is: `launching` shows the [`LaunchGate`] let
    /// it through.
    async fn launch(
        &self,
        spec: &Kernelspec,
        cwd: Option<PathBuf>,
        session_name: Option<String>,
        env: &[(String, String)],
        log: &Arc<KernelLog>,
        launching: &Launching,
    ) -> Result<(KernelSession, LaunchedKernel)> {
        let mut vars = env.to_vec();
        if let Some(n) = session_name {
            vars.push(("JPY_SESSION_NAME".to_string(), n));
        }
        let launched = self
            .provisioner
            .launch(
                spec,
                LaunchOptions {
                    cwd,
                    env: vars,
                    kernel_id: Some(launching.id.clone()),
                    quiet: self.config.quiet,
                    // A server runs many kernels on one stderr.
                    prefix_output: true,
                    output: Some(log.output()),
                    // A registered kernel's start waits as long as any
                    // other: the configured startup timeout (docs/in-app-kernel.md).
                    startup_timeout: Some(self.config.startup_timeout),
                },
            )
            .await?;
        let transport = self.transports.connect(&launched).await?;
        let session = KernelSession::start(transport, Some(&launched));
        Ok((session, launched))
    }
}

fn spec_model(s: &Kernelspec, base_url: &str) -> KernelspecModel {
    KernelspecModel {
        name: s.name.clone(),
        spec: KernelspecSpec {
            argv: s.argv.clone(),
            display_name: s.display_name.clone(),
            language: s.language.clone(),
            interrupt_mode: match s.interrupt_mode {
                ganymede_kernel_host::InterruptMode::Signal => "signal".into(),
                ganymede_kernel_host::InterruptMode::Message => "message".into(),
            },
            env: s.env.clone(),
            metadata: s.metadata.clone(),
            kernel_protocol_version: s
                .extra
                .get("kernel_protocol_version")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string(),
        },
        resources: spec_resources(s, base_url),
        resource_dir: (!s.resource_dir.as_os_str().is_empty())
            .then(|| s.resource_dir.to_string_lossy().into_owned()),
        gateway: s.gateway,
    }
}

/// Links to the files `jupyter_server` advertises from a kernelspec's
/// directory: `logo-*` keyed by file stem, plus `kernel.js` and
/// `kernel.css`. Served at `kernelspecs/{name}/{file}`.
fn spec_resources(s: &Kernelspec, base_url: &str) -> serde_json::Map<String, serde_json::Value> {
    let mut out = serde_json::Map::new();
    let Ok(entries) = std::fs::read_dir(&s.resource_dir) else {
        return out;
    };
    let mut files: Vec<String> = entries
        .flatten()
        .filter(|e| e.file_type().map(|t| t.is_file()).unwrap_or(false))
        .filter_map(|e| e.file_name().into_string().ok())
        .collect();
    files.sort();
    for f in files {
        let key = if f.starts_with("logo-") {
            f.rsplit_once('.').map(|(stem, _)| stem).unwrap_or(&f)
        } else if f == "kernel.js" || f == "kernel.css" {
            &f
        } else {
            continue;
        };
        out.insert(
            key.to_string(),
            format!("{base_url}kernelspecs/{}/{f}", s.name).into(),
        );
    }
    out
}

/// Whether an iopub `status` should change the kernel's
/// `execution_state`. Statuses for these requests do not, so an interrupt
/// or a client's `kernel_info_request` mid-cell does not show the kernel
/// as idle. The list is `jupyter_server`'s `untracked_message_types`.
fn tracks_state(status: &Message) -> bool {
    const UNTRACKED: &[&str] = &[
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
        "history_request",
        "history_reply",
        "usage_request",
        "usage_reply",
    ];
    let parent_type = status
        .parent_header
        .as_ref()
        .map(|h| h.msg_type.as_str())
        .unwrap_or_default();
    !UNTRACKED.contains(&parent_type)
}

/// Whether `last_activity` (RFC 3339) is more than `limit` before `now`.
/// A time in the future counts as no time elapsed, and one that does not
/// parse is not idle.
fn idle_longer_than(last_activity: &str, now: jiff::Timestamp, limit: std::time::Duration) -> bool {
    last_activity
        .parse::<jiff::Timestamp>()
        .map(|t| std::time::Duration::try_from(now.duration_since(t)).unwrap_or_default() > limit)
        .unwrap_or(false)
}

#[cfg(test)]
mod restart_count_tests {
    use super::{idle_longer_than, RestartCount};
    use std::time::Duration;
    use tokio::time::Instant;

    const WINDOW: Duration = Duration::from_secs(60);

    #[test]
    fn the_first_counts_one() {
        assert_eq!(RestartCount::default().record(Instant::now(), WINDOW), 1);
    }

    #[test]
    fn each_within_the_window_of_the_last_adds_one() {
        let mut c = RestartCount::default();
        let t0 = Instant::now();
        let at = |s| t0 + Duration::from_secs(s);
        assert_eq!(c.record(t0, WINDOW), 1);
        assert_eq!(c.record(at(59), WINDOW), 2);
        assert_eq!(c.record(at(118), WINDOW), 3);
    }

    #[test]
    fn exactly_the_window_starts_over() {
        let t0 = Instant::now();
        let mut c = RestartCount::default();
        c.record(t0, WINDOW);
        assert_eq!(c.record(t0 + WINDOW, WINDOW), 1);
        let mut c = RestartCount::default();
        c.record(t0, WINDOW);
        assert_eq!(c.record(t0 + Duration::from_secs(61), WINDOW), 1);
    }

    #[test]
    fn a_gap_resets_the_count() {
        let t0 = Instant::now();
        let mut c = RestartCount::default();
        for s in 0..3 {
            c.record(t0 + Duration::from_secs(s), WINDOW);
        }
        assert_eq!(c.record(t0 + Duration::from_secs(200), WINDOW), 1);
    }

    #[test]
    fn a_zero_window_always_counts_one() {
        let t0 = Instant::now();
        let mut c = RestartCount::default();
        for _ in 0..3 {
            assert_eq!(c.record(t0, Duration::ZERO), 1);
        }
    }

    #[test]
    fn idleness_is_measured_from_last_activity() {
        let now: jiff::Timestamp = "2026-01-02T03:04:05Z".parse().unwrap();
        let limit = Duration::from_secs(60);
        // Exactly at the limit is not past it; a microsecond more is.
        assert!(!idle_longer_than("2026-01-02T03:03:05.000000Z", now, limit));
        assert!(idle_longer_than("2026-01-02T03:03:04.999999Z", now, limit));
        // An offset is honoured.
        assert!(idle_longer_than("2026-01-02T04:00:00+02:00", now, limit));
        // The future is no time elapsed, and garbage is not idle.
        assert!(!idle_longer_than(
            "2026-01-02T03:04:06Z",
            now,
            Duration::ZERO
        ));
        assert!(!idle_longer_than("not a time", now, Duration::ZERO));
    }
}
