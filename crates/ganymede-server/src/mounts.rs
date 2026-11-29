//! Runtime multi-root mount lifecycle (`docs/multi-root.md`).
//!
//! Coordinates live attach (`add_mount`) and graceful draining detach
//! (`remove_mount`) across [`MultiRootContents`], [`Collab`], sessions,
//! kernels, terminals, `jpserver-<pid>.json`, and mount-change events on
//! `/api/events/subscribe`.
//!
//! Mounts are mutated only in-process (through [`MountRegistry`] and
//! `ganymede-ffi`), never over HTTP: `GET /api/mounts` is read-only and never
//! exposes raw host filesystem paths.

use crate::collab::{Collab, CollabMount};
use crate::server_info::{MountInfo, ServerInfoFiles};
use ganymede_api::{KernelManager, SessionManager};
pub use ganymede_contents::MountSpec;
use ganymede_contents::{FileIds, MultiRootContents};
use ganymede_terminals::TerminalManager;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock, Weak};
use tokio::sync::{broadcast, Notify};

/// The schema id of a mount-change event on `/api/events/subscribe`
/// ([`MountEvent::envelope`]).
pub const MOUNTS_SCHEMA: &str = "https://ganymede-server.com/events/mounts/v1";

/// How many mount events the broadcast channel buffers for slow subscribers.
const EVENTS: usize = 64;

/// Whether a mount was added or removed at runtime.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MountAction {
    Added,
    Removed,
}

/// One runtime mount change reported on `/api/events/subscribe`. Never carries
/// raw OS filesystem paths.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MountEvent {
    pub action: MountAction,
    pub name: String,
    pub writable: bool,
    pub at: jiff::Timestamp,
}

impl MountEvent {
    /// The event in `jupyter_events`' envelope.
    pub fn envelope(&self) -> serde_json::Value {
        serde_json::json!({
            "__schema__": MOUNTS_SCHEMA,
            "__schema_version__": 1,
            "__metadata_version__": 1,
            "__timestamp__": self.at.to_string(),
            "action": match self.action {
                MountAction::Added => "added",
                MountAction::Removed => "removed",
            },
            "name": self.name,
            "writable": self.writable,
        })
    }
}

/// An active mount reported to in-process / FFI callers (includes the
/// canonical OS path).
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct MountEntry {
    pub name: String,
    pub path: PathBuf,
    pub writable: bool,
}

/// Read-only public representation returned by `GET /api/mounts` (never
/// includes raw OS paths).
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct PublicMountEntry {
    pub name: String,
    pub writable: bool,
}

/// Tracks in-flight `POST /api/notebooks/run` tasks per mount so
/// `remove_mount` waits for them to finish before dropping the draining slot.
#[derive(Default)]
struct InFlightRuns {
    counts: Mutex<HashMap<String, usize>>,
    changed: Notify,
}

impl InFlightRuns {
    fn enter(self: &Arc<Self>, mount: &str) -> RunGuard {
        let mut map = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        *map.entry(mount.to_string()).or_default() += 1;
        RunGuard {
            runs: self.clone(),
            mount: mount.to_string(),
        }
    }

    async fn wait_drained(&self, mount: &str) {
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            {
                let map = self.counts.lock().unwrap_or_else(|e| e.into_inner());
                if map.get(mount).copied().unwrap_or(0) == 0 {
                    return;
                }
            }
            notified.await;
        }
    }
}

/// RAII guard for one in-flight `run_notebook` task targeting a named mount.
pub(crate) struct RunGuard {
    runs: Arc<InFlightRuns>,
    mount: String,
}

impl Drop for RunGuard {
    fn drop(&mut self) {
        {
            let mut map = self.runs.counts.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(n) = map.get_mut(&self.mount) {
                *n -= 1;
                if *n == 0 {
                    map.remove(&self.mount);
                }
            }
        }
        self.runs.changed.notify_waiters();
    }
}

/// Factory creating per-mount [`FileIds`] when a mount is attached at runtime.
pub(crate) type FileIdsFactory = Arc<dyn Fn(&Path) -> FileIds + Send + Sync>;

/// Live multi-root server subsystems bound into [`MountRegistry`] once the
/// server starts.
pub(crate) struct LiveMounts {
    pub(crate) multi: Arc<MultiRootContents>,
    pub(crate) collab: Arc<Collab>,
    pub(crate) sessions: Arc<SessionManager>,
    pub(crate) kernels: Arc<KernelManager>,
    pub(crate) terminals: Option<Arc<TerminalManager>>,
    pub(crate) info_files: Option<Weak<ServerInfoFiles>>,
    pub(crate) file_ids: FileIdsFactory,
    pub(crate) handle: tokio::runtime::Handle,
}

enum RegistryState {
    /// Server has not bound its runtime yet, or has already stopped.
    Unbound,
    /// Server is running in single-root mode (runtime mount mutations refused).
    SingleRoot,
    /// Server is running in multi-root mode.
    Multi(Arc<LiveMounts>),
}

/// Thread-safe handle for inspecting and mutating named mounts on a running
/// multi-root server. Passed through [`crate::serve::Startup::mounts`] by
/// embedding apps (`ganymede-ffi`) and stored on [`crate::AppState`].
pub struct MountRegistry {
    state: RwLock<RegistryState>,
    events: broadcast::Sender<MountEvent>,
    runs: Arc<InFlightRuns>,
    /// Serializes `add_mount` and `remove_mount` so `ServerInfo` rewrites and
    /// mount events stay strictly ordered.
    ops: tokio::sync::Mutex<()>,
}

impl Default for MountRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl MountRegistry {
    pub fn new() -> Self {
        let (events, _) = broadcast::channel(EVENTS);
        Self {
            state: RwLock::new(RegistryState::Unbound),
            events,
            runs: Arc::default(),
            ops: tokio::sync::Mutex::new(()),
        }
    }

    pub(crate) fn bind_single_root(&self) {
        *self.state.write().unwrap_or_else(|e| e.into_inner()) = RegistryState::SingleRoot;
    }

    pub(crate) fn bind_multi_root(&self, live: LiveMounts) {
        *self.state.write().unwrap_or_else(|e| e.into_inner()) =
            RegistryState::Multi(Arc::new(live));
    }

    pub(crate) fn unbind(&self) {
        *self.state.write().unwrap_or_else(|e| e.into_inner()) = RegistryState::Unbound;
    }

    fn live(&self) -> Result<Arc<LiveMounts>, String> {
        match &*self.state.read().unwrap_or_else(|e| e.into_inner()) {
            RegistryState::Multi(live) => Ok(live.clone()),
            RegistryState::SingleRoot => Err("server is not in multi-root mode".into()),
            RegistryState::Unbound => Err("server is not running".into()),
        }
    }

    /// Whether this registry is bound to a multi-root server.
    pub fn is_multi_root(&self) -> bool {
        matches!(
            &*self.state.read().unwrap_or_else(|e| e.into_inner()),
            RegistryState::Multi(_)
        )
    }

    /// Active mounts sorted by name, with canonical OS paths (for in-process
    /// and FFI callers). Empty in single-root mode or when unbound.
    pub fn list(&self) -> Vec<MountEntry> {
        let Ok(live) = self.live() else {
            return Vec::new();
        };
        live.multi
            .mounts()
            .into_iter()
            .map(|m| MountEntry {
                name: m.name().to_string(),
                path: m.root().to_path_buf(),
                writable: !m.read_only(),
            })
            .collect()
    }

    /// Read-only public listing for `GET /api/mounts` (no raw OS paths).
    pub fn list_public(&self) -> Vec<PublicMountEntry> {
        self.list()
            .into_iter()
            .map(|m| PublicMountEntry {
                name: m.name,
                writable: m.writable,
            })
            .collect()
    }

    /// Subscribe to runtime mount add/remove events (dedicated channel so
    /// mount listeners never inflate `WriteObserver::is_set`).
    pub fn subscribe(&self) -> broadcast::Receiver<MountEvent> {
        self.events.subscribe()
    }

    /// Track one in-flight `run_notebook` task targeting `mount` until the
    /// returned guard drops.
    pub(crate) fn track_run(&self, mount: &str) -> RunGuard {
        self.runs.enter(mount)
    }

    /// Validate and attach a new mount at runtime, rewriting `jpserver-<pid>.json`
    /// (when present) and broadcasting a [`MountEvent`] on `/api/events/subscribe`.
    ///
    /// Opens `FileIds` and registers the mount in [`Collab`] *before* publishing
    /// it into [`MultiRootContents`] so no incoming request can observe the mount
    /// on `/api/contents` while `Collab` still returns `None` (which would skip
    /// `Stamping`/`WriteObserver` or fail `/api/collaboration/session`).
    pub async fn add_mount(&self, spec: MountSpec) -> Result<MountEntry, String> {
        let _op = self.ops.lock().await;
        let live = self.live()?;
        let configured_path = spec.path.clone();
        let validated = live
            .multi
            .validate_new_mount(&spec)
            .map_err(|e| e.to_string())?;
        let canonical = validated.root;
        let file_ids = live.file_ids.clone();
        let canonical_for_ids = canonical.clone();
        let ids = tokio::task::spawn_blocking(move || file_ids(&canonical_for_ids))
            .await
            .map_err(|e| format!("opening file ids for {:?}: {e}", spec.name))?;
        live.collab.add_mount(CollabMount {
            name: validated.name.clone(),
            ids,
            root: Some(canonical.clone()),
            configured_root: Some(configured_path),
        })?;
        let mounted = match live.multi.add_mount(&spec) {
            Ok(mounted) => mounted,
            Err(e) => {
                live.collab.rollback_mount(&validated.name);
                return Err(e.to_string());
            }
        };
        rewrite_server_info(&live);
        let entry = MountEntry {
            name: mounted.name().to_string(),
            path: mounted.root().to_path_buf(),
            writable: !mounted.read_only(),
        };
        let _ = self.events.send(MountEvent {
            action: MountAction::Added,
            name: entry.name.clone(),
            writable: entry.writable,
            at: jiff::Timestamp::now(),
        });
        Ok(entry)
    }

    /// Gracefully detach `name` without disturbing other mounts:
    /// 1. Hide `name` from public contents/collab dispatch (`404`) while
    ///    keeping an internal draining handle.
    /// 2. Flush dirty rooms (falling back to recovery copies on save error),
    ///    close their websockets, and drop file watchers and room locks.
    /// 3. Delete sessions and shut down kernels (including transient
    ///    `run_notebook` kernels) and terminals rooted under `name`, waiting
    ///    for process exit.
    /// 4. Wait for in-flight `run_notebook` tasks and `Stamping` writes on
    ///    `name` to drain, then drop the internal draining handle.
    /// 5. Rewrite `jpserver-<pid>.json` (when present) and broadcast a
    ///    [`MountEvent`] on `/api/events/subscribe`.
    pub async fn remove_mount(&self, name: &str) -> Result<(), String> {
        let _op = self.ops.lock().await;
        let live = self.live()?;

        // 1. Transition to draining: hide publicly, retain internal handles.
        let mounted = live
            .multi
            .begin_remove_mount(name)
            .map_err(|e| e.to_string())?;
        let collab_mount = live.collab.begin_remove_mount(name);
        if let Some(ref cm) = collab_mount {
            // Barrier: wait for any in-flight `send_to_room` holding
            // `move_lock.read()` to finish before we drain open rooms. Any
            // task acquiring `move_lock.read()` afterwards sees `unmounting`.
            let _barrier = cm.move_lock.write().await;
        }

        // 2. Flush dirty rooms, close WS clients, drop file watches & locks.
        if let Some(draining_raw) = live.multi.draining_contents(name) {
            let draining_stamped = live.collab.stamping_draining(draining_raw);
            live.collab.drain_mount_rooms(name, draining_stamped).await;
        }

        // 3. Stop sessions, kernels, and terminals belonging to this mount and
        //    wait for child processes to exit so no OS directory FDs remain.
        let sessions_to_delete: Vec<String> = live
            .sessions
            .list()
            .into_iter()
            .filter(|s| ganymede_contents::path_under(&s.path, name).is_some())
            .map(|s| s.id)
            .collect();
        for sid in sessions_to_delete {
            let _ = live.sessions.delete(&sid).await;
        }
        live.kernels.shutdown_for_mount(name, mounted.root()).await;
        if let Some(terminals) = &live.terminals {
            terminals.shutdown_under_root(mounted.root()).await;
        }

        // 4. Drain in-flight `run_notebook` tasks and `Stamping` writes, shut
        //    down any kernel a racing task may have spawned during drain, then
        //    release the draining handles.
        self.runs.wait_drained(name).await;
        live.kernels.shutdown_for_mount(name, mounted.root()).await;
        if let Some(ref cm) = collab_mount {
            let _drained = cm.stamps.drain().await;
        }
        live.collab.finish_remove_mount(name);
        live.multi.finish_remove_mount(name);

        // 5. Update `jpserver-<pid>.json` and notify subscribers.
        rewrite_server_info(&live);
        let _ = self.events.send(MountEvent {
            action: MountAction::Removed,
            name: mounted.name().to_string(),
            writable: !mounted.read_only(),
            at: jiff::Timestamp::now(),
        });
        Ok(())
    }

    /// Blocking wrapper around [`Self::add_mount`] for C FFI callers on
    /// non-Tokio threads.
    pub fn add_mount_blocking(&self, spec: MountSpec) -> Result<MountEntry, String> {
        let live = self.live()?;
        live.handle.block_on(self.add_mount(spec))
    }

    /// Blocking wrapper around [`Self::remove_mount`] for C FFI callers on
    /// non-Tokio threads.
    pub fn remove_mount_blocking(&self, name: &str) -> Result<(), String> {
        let live = self.live()?;
        live.handle.block_on(self.remove_mount(name))
    }
}

fn rewrite_server_info(live: &LiveMounts) {
    let Some(info) = live.info_files.as_ref().and_then(Weak::upgrade) else {
        return;
    };
    let active = live.multi.mounts();
    let infos: Vec<MountInfo<'_>> = active
        .iter()
        .map(|m| MountInfo {
            name: m.name(),
            path: m.root(),
        })
        .collect();
    info.rewrite_mounts(&infos);
}
