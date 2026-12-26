//! Jupyter "sessions": a notebook path bound to a kernel.

use crate::{ApiError, KernelManager, NotebookRef, Result, SessionModel};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use tokio::sync::Notify;

#[derive(Debug, Clone)]
struct Session {
    id: String,
    path: String,
    name: String,
    type_: String,
    kernel_id: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct KernelRef {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
}

/// `POST /api/sessions` body.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionCreate {
    pub path: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, rename = "type")]
    pub type_: Option<String>,
    #[serde(default)]
    pub kernel: KernelRef,
}

/// `PATCH /api/sessions/{id}` body.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionPatch {
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, rename = "type")]
    pub type_: Option<String>,
    #[serde(default)]
    pub kernel: Option<KernelRef>,
}

/// A session, as [`SessionManager::hand_off`] gives it to a new image of
/// the host.
#[cfg(all(feature = "subprocess", unix))]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionState {
    pub id: String,
    pub path: String,
    #[serde(default)]
    pub name: String,
    #[serde(default, rename = "type")]
    pub type_: String,
    pub kernel_id: String,
}

#[derive(Default)]
struct InFlightSessions {
    next_id: AtomicU64,
    active: Mutex<Vec<(u64, Vec<String>)>>,
    changed: Notify,
}

struct InFlightSessionGuard {
    tracker: Arc<InFlightSessions>,
    id: u64,
}

impl InFlightSessions {
    fn enter(self: &Arc<Self>, paths: Vec<String>) -> InFlightSessionGuard {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((id, paths));
        InFlightSessionGuard {
            tracker: self.clone(),
            id,
        }
    }

    async fn wait_for_mount(&self, mount_name: &str) {
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let matching = {
                let active = self.active.lock().unwrap_or_else(|e| e.into_inner());
                active.iter().any(|(_, paths)| {
                    paths.iter().any(|p| {
                        let norm = ganymede_contents::normalize_api_path(p);
                        ganymede_contents::path_under(&norm, mount_name).is_some()
                    })
                })
            };
            if !matching {
                return;
            }
            notified.await;
        }
    }
}

impl Drop for InFlightSessionGuard {
    fn drop(&mut self) {
        self.tracker
            .active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|(id, _)| *id != self.id);
        self.tracker.changed.notify_waiters();
    }
}

pub struct SessionManager {
    kernels: Arc<KernelManager>,
    sessions: RwLock<HashMap<String, Session>>,
    /// One lock per notebook path, held by `create` and `update` across
    /// their kernel starts, so two creates for one path can't both miss
    /// the other's session (#430). Per path, so a slow start (a gateway
    /// that takes its time) holds up only its own notebook.
    path_locks: PathLocks,
    in_flight: Arc<InFlightSessions>,
}

type PathLocks = std::sync::Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>;

/// A held entry of [`SessionManager::path_locks`]; dropping it unlocks the
/// path and removes the entry when no one else holds or waits on it.
struct PathGuard<'a> {
    locks: &'a PathLocks,
    path: String,
    lock: Arc<tokio::sync::Mutex<()>>,
    guard: Option<tokio::sync::OwnedMutexGuard<()>>,
}

impl<'a> PathGuard<'a> {
    async fn lock(locks: &'a PathLocks, path: &str) -> PathGuard<'a> {
        let lock = locks
            .lock()
            .unwrap()
            .entry(path.to_string())
            .or_default()
            .clone();
        let guard = Some(lock.clone().lock_owned().await);
        PathGuard {
            locks,
            path: path.to_string(),
            lock,
            guard,
        }
    }
}

impl Drop for PathGuard<'_> {
    fn drop(&mut self) {
        self.guard.take();
        let mut locks = self.locks.lock().unwrap();
        // The map's copy and ours: nobody else holds or waits on it.
        if Arc::strong_count(&self.lock) == 2 {
            locks.remove(&self.path);
        }
    }
}

impl SessionManager {
    pub fn new(kernels: Arc<KernelManager>) -> Self {
        SessionManager {
            kernels,
            sessions: RwLock::new(HashMap::new()),
            path_locks: Default::default(),
            in_flight: Arc::default(),
        }
    }

    /// Wait for any in-flight `create` or `update` targeting a path under
    /// `mount_name` to finish inserting or updating before detaching the mount.
    pub async fn wait_in_flight_for_mount(&self, mount_name: &str) {
        self.in_flight.wait_for_mount(mount_name).await;
    }

    /// Delete every session whose normalized path lies under `mount_name`,
    /// shutting down its kernel.
    pub async fn delete_for_mount(&self, mount_name: &str) {
        let ids: Vec<String> = self
            .sessions
            .read()
            .unwrap()
            .values()
            .filter(|s| {
                let norm = ganymede_contents::normalize_api_path(&s.path);
                ganymede_contents::path_under(&norm, mount_name).is_some()
            })
            .map(|s| s.id.clone())
            .collect();
        for id in ids {
            let _ = self.delete(&id).await;
        }
    }

    pub fn kernels(&self) -> &Arc<KernelManager> {
        &self.kernels
    }

    /// Every session, for [`Self::adopt`] in a new image of the host.
    /// Changes nothing.
    #[cfg(all(feature = "subprocess", unix))]
    pub fn hand_off(&self) -> Vec<SessionState> {
        let mut states: Vec<_> = self
            .sessions
            .read()
            .unwrap()
            .values()
            .map(|s| SessionState {
                id: s.id.clone(),
                path: s.path.clone(),
                name: s.name.clone(),
                type_: s.type_.clone(),
                kernel_id: s.kernel_id.clone(),
            })
            .collect();
        states.sort_by(|a, b| a.id.cmp(&b.id));
        states
    }

    /// Take over the sessions whose kernels [`KernelManager::adopt`] has
    /// adopted, under the same ids, and return those ids. A session whose
    /// id or path is taken already is left out.
    #[cfg(all(feature = "subprocess", unix))]
    pub fn adopt(&self, states: Vec<SessionState>) -> Vec<String> {
        let mut sessions = self.sessions.write().unwrap();
        let mut adopted = Vec::new();
        for s in states {
            if self.kernels.get(&s.kernel_id).is_err()
                || sessions.contains_key(&s.id)
                || sessions.values().any(|other| other.path == s.path)
            {
                continue;
            }
            // The kernel's state names its notebook, which may be another
            // session's when several share the kernel.
            let named = self
                .kernels
                .get(&s.kernel_id)
                .is_ok_and(|k| k.notebook().is_some());
            if s.type_ == "notebook" && !named {
                let _ = self
                    .kernels
                    .set_notebook(&s.kernel_id, Some(s.path.clone()));
            }
            adopted.push(s.id.clone());
            sessions.insert(
                s.id.clone(),
                Session {
                    id: s.id,
                    path: s.path,
                    name: s.name,
                    type_: s.type_,
                    kernel_id: s.kernel_id,
                },
            );
        }
        adopted
    }

    fn model(&self, s: &Session) -> Result<SessionModel> {
        let kernel = self.kernels.model(&s.kernel_id)?;
        Ok(SessionModel {
            id: s.id.clone(),
            path: s.path.clone(),
            name: s.name.clone(),
            type_: s.type_.clone(),
            kernel,
            notebook: (s.type_ == "notebook").then(|| NotebookRef {
                path: s.path.clone(),
                name: s.name.clone(),
            }),
        })
    }

    /// Sessions whose kernel died are dropped here, as `jupyter_server`
    /// does ("Kernel culled or died unexpectedly").
    pub fn list(&self) -> Vec<SessionModel> {
        let mut sessions = self.sessions.write().unwrap();
        sessions.retain(|_, s| self.kernels.get(&s.kernel_id).is_ok());
        let mut v: Vec<_> = sessions
            .values()
            .filter_map(|s| self.model(s).ok())
            .collect();
        v.sort_by(|a, b| a.id.cmp(&b.id));
        v
    }

    /// A notebook session `kernel_id` runs for, as `(session id, path)`:
    /// the first by session id when several share the kernel. Read-only:
    /// it doesn't drop dead kernels' sessions, as [`list`](Self::list)
    /// does.
    pub fn notebook_of_kernel(&self, kernel_id: &str) -> Option<(String, String)> {
        self.sessions
            .read()
            .unwrap()
            .values()
            .filter(|s| s.kernel_id == kernel_id && s.type_ == "notebook")
            .min_by(|a, b| a.id.cmp(&b.id))
            .map(|s| (s.id.clone(), s.path.clone()))
    }

    /// The path of notebook session `id`, if it still exists.
    pub fn notebook_path(&self, id: &str) -> Option<String> {
        self.sessions
            .read()
            .unwrap()
            .get(id)
            .filter(|s| s.type_ == "notebook")
            .map(|s| s.path.clone())
    }

    pub fn get(&self, id: &str) -> Result<SessionModel> {
        let s = self
            .sessions
            .read()
            .unwrap()
            .get(id)
            .cloned()
            .ok_or_else(|| ApiError::not_found(format!("session {id}")))?;
        self.model(&s)
    }

    /// Create, or return the existing session for the same path, as
    /// `jupyter_server` does. An existing session whose kernel is gone
    /// (culled, or died) is dropped and a new one made in its place.
    pub async fn create(&self, req: SessionCreate) -> Result<SessionModel> {
        self.create_reporting(req).await.map(|(m, _)| m)
    }

    /// [`Self::create`], and whether this call made the session (false
    /// when one for the path existed, including one another caller made
    /// while this one waited for the path).
    pub async fn create_reporting(&self, req: SessionCreate) -> Result<(SessionModel, bool)> {
        let _in_flight = self.in_flight.enter(vec![req.path.clone()]);
        let find = || {
            self.sessions
                .read()
                .unwrap()
                .values()
                .find(|s| s.path == req.path)
                .cloned()
        };
        if let Some(existing) = find() {
            if self.kernels.get(&existing.kernel_id).is_ok() {
                return Ok((self.model(&existing)?, false));
            }
        }
        let _path = PathGuard::lock(&self.path_locks, &req.path).await;
        if let Some(existing) = find() {
            if self.kernels.get(&existing.kernel_id).is_ok() {
                return Ok((self.model(&existing)?, false));
            }
            self.sessions.write().unwrap().remove(&existing.id);
        }
        let name = req.name.unwrap_or_else(|| basename(&req.path));
        let kernel_id = match req.kernel.id {
            Some(id) => {
                self.kernels.get(&id)?;
                id
            }
            None => {
                self.kernels
                    .start_for_session(
                        req.kernel.name.as_deref(),
                        Some(kernel_path(&req.path)),
                        Some(self.kernels.session_name(&req.path, &name)),
                    )
                    .await?
                    .id
            }
        };
        let s = Session {
            id: uuid::Uuid::new_v4().to_string(),
            name,
            type_: req.type_.unwrap_or_else(|| "notebook".into()),
            path: req.path,
            kernel_id,
        };
        self.sessions
            .write()
            .unwrap()
            .insert(s.id.clone(), s.clone());
        if s.type_ == "notebook" {
            let _ = self
                .kernels
                .set_notebook(&s.kernel_id, Some(s.path.clone()));
        }
        Ok((self.model(&s)?, true))
    }

    /// Change a session's path, name, type or kernel. A session deleted
    /// while its new kernel starts stays deleted, and that kernel is shut
    /// down; the old kernel is shut down once the change is in.
    pub async fn update(&self, id: &str, patch: SessionPatch) -> Result<SessionModel> {
        let current = || {
            self.sessions
                .read()
                .unwrap()
                .get(id)
                .cloned()
                .ok_or_else(|| ApiError::not_found(format!("session {id}")))
        };
        let path = current()?.path;
        let mut tracked_paths = vec![path.clone()];
        if let Some(ref next_path) = patch.path {
            tracked_paths.push(next_path.clone());
        }
        let _in_flight = self.in_flight.enter(tracked_paths);
        let changing = PathGuard::lock(&self.path_locks, &path).await;
        let mut s = current()?;
        let renamed = patch.path.is_some() || patch.name.is_some();
        if let Some(p) = patch.path {
            s.path = p;
        }
        if let Some(n) = patch.name {
            s.name = n;
        }
        if let Some(t) = patch.type_ {
            s.type_ = t;
        }
        let mut started = false;
        let mut replaced = None;
        if let Some(k) = patch.kernel {
            let new_id = match (k.id, k.name) {
                (Some(id), _) => {
                    self.kernels.get(&id)?;
                    id
                }
                (None, Some(name)) => {
                    started = true;
                    self.kernels
                        .start_for_session(
                            Some(&name),
                            Some(kernel_path(&s.path)),
                            Some(self.kernels.session_name(&s.path, &s.name)),
                        )
                        .await?
                        .id
                }
                (None, None) => s.kernel_id.clone(),
            };
            if new_id != s.kernel_id {
                replaced = Some(std::mem::replace(&mut s.kernel_id, new_id));
            }
        }
        // `delete` doesn't take the path lock: it may have run while the
        // kernel started, and then shut down the session's old kernel.
        let kept = match self.sessions.write().unwrap().get_mut(id) {
            Some(slot) => {
                *slot = s.clone();
                true
            }
            None => false,
        };
        if kept {
            let notebook = (s.type_ == "notebook")
                .then(|| s.path.clone())
                .or_else(|| self.notebook_of_kernel(&s.kernel_id).map(|(_, p)| p));
            let _ = self.kernels.set_notebook(&s.kernel_id, notebook);
        }
        if kept && renamed && !started {
            // Takes effect on the kernel's next restart, as in jupyter_server.
            let _ = self
                .kernels
                .set_session_name(&s.kernel_id, self.kernels.session_name(&s.path, &s.name));
        }
        drop(changing);
        if !kept {
            if started {
                let _ = self.kernels.shutdown(&s.kernel_id).await;
            }
            return Err(ApiError::not_found(format!("session {id}")));
        }
        if let Some(old) = replaced {
            let _ = self.kernels.shutdown(&old).await;
        }
        self.model(&s)
    }

    /// Delete the session and shut down its kernel.
    pub async fn delete(&self, id: &str) -> Result<()> {
        let s = self
            .sessions
            .write()
            .unwrap()
            .remove(id)
            .ok_or_else(|| ApiError::not_found(format!("session {id}")))?;
        let _ = self.kernels.shutdown(&s.kernel_id).await;
        Ok(())
    }
}

fn basename(path: &str) -> String {
    path.rsplit('/').next().unwrap_or(path).to_string()
}

/// The directory a session's kernel starts in: the notebook's parent
/// (`jupyter_server`'s `get_kernel_path`).
fn kernel_path(path: &str) -> &str {
    path.trim_end_matches('/')
        .rsplit_once('/')
        .map_or("", |(dir, _)| dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kernels::{KernelManagerConfig, StaticKernelspecs, TransportFactory};
    use async_trait::async_trait;
    use ganymede_kernel_host::protocol::{content::ExecuteRequest, Channel, Message};
    use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
    use ganymede_kernel_host::{
        in_process, in_process_pair, KernelTransport, Kernelspec, LaunchOptions, LaunchedKernel,
        Provisioner,
    };
    use std::collections::VecDeque;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Mutex;
    use std::time::Duration;

    /// Start a kernel and wait for it to answer, as a client does by
    /// watching its status.
    async fn started(
        m: &KernelManager,
        name: Option<&str>,
        path: Option<&str>,
    ) -> Result<crate::KernelModel> {
        let k = m.start(name, path).await?;
        m.wait_started(&k.id).await
    }

    struct FakeProvisioner;
    #[async_trait]
    impl Provisioner for FakeProvisioner {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            _opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            Ok(in_process())
        }
    }

    /// What the next launches do. Once the script runs out, kernels start.
    #[derive(Clone, Copy)]
    enum Launch {
        /// The transport fails to connect.
        Fail,
        /// The kernel exits before it answers, as the loser of a port
        /// collision does.
        Die,
        /// The kernel stays connected and never answers, as an app's
        /// kernel whose page never loaded (#727).
        Silent,
    }

    #[derive(Default)]
    struct FakeTransports {
        script: Mutex<VecDeque<Launch>>,
        /// The kernel ends of [`Launch::Silent`] kernels, kept open.
        silent: Mutex<Vec<ganymede_kernel_host::KernelSide>>,
        /// Kernels with subshells and a host API client.
        host: std::sync::atomic::AtomicBool,
    }

    #[async_trait]
    impl TransportFactory for FakeTransports {
        async fn connect(
            &self,
            _launched: &LaunchedKernel,
        ) -> ganymede_kernel_host::Result<KernelTransport> {
            let (host, side) = in_process_pair(256);
            match self.script.lock().unwrap().pop_front() {
                None if self.host.load(std::sync::atomic::Ordering::SeqCst) => {
                    FakeKernel::spawn_with_host(side, ReplyOrder::ReplyThenIdle);
                }
                None => {
                    FakeKernel::spawn(side, ReplyOrder::ReplyThenIdle);
                }
                Some(Launch::Die) => drop(side),
                Some(Launch::Silent) => self.silent.lock().unwrap().push(side),
                Some(Launch::Fail) => return Err(ganymede_kernel_host::Error::TransportClosed),
            }
            Ok(host)
        }
    }

    fn fake_spec(name: &str) -> Kernelspec {
        Kernelspec {
            name: name.into(),
            resource_dir: "/nonexistent".into(),
            gateway: false,
            argv: vec!["fake".into()],
            display_name: format!("Fake {name}"),
            language: "fake".into(),
            interrupt_mode: ganymede_kernel_host::InterruptMode::Message,
            env: Default::default(),
            metadata: serde_json::json!({"capabilities": {"jit": false}})
                .as_object()
                .unwrap()
                .clone(),
            extra: Default::default(),
        }
    }

    /// Records the working directory each launch asks for.
    #[derive(Default)]
    struct CwdProvisioner(Mutex<Vec<Option<std::path::PathBuf>>>);
    #[async_trait]
    impl Provisioner for CwdProvisioner {
        async fn launch(
            &self,
            spec: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.0.lock().unwrap().push(opts.cwd.clone());
            FakeProvisioner.launch(spec, opts).await
        }
    }

    #[tokio::test]
    async fn kernel_cwd_is_confined_to_the_root() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("nb")).unwrap();
        let provisioner = Arc::new(CwdProvisioner::default());
        let m = KernelManager::new(
            Arc::new(StaticKernelspecs(vec![fake_spec("fake")])),
            provisioner.clone(),
            Arc::new(FakeTransports::default()),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                root_dir: root.clone(),
                ..Default::default()
            },
        );
        for path in [
            None,
            Some("nb"),
            Some("/nb/"),
            Some("../../etc"),
            Some("no/such/dir"),
        ] {
            started(&m, None, path).await.unwrap();
        }
        let r = root.clone();
        let nb = root.join("nb");
        assert_eq!(
            *provisioner.0.lock().unwrap(),
            [
                Some(r.clone()),
                Some(nb.clone()),
                Some(nb),
                Some(r.clone()),
                Some(r),
            ]
        );
    }

    /// Records the `JPY_SESSION_NAME` each launch passes, if any.
    #[derive(Default)]
    struct EnvProvisioner(Mutex<Vec<Option<String>>>);
    #[async_trait]
    impl Provisioner for EnvProvisioner {
        async fn launch(
            &self,
            spec: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            let name = opts
                .env
                .iter()
                .find(|(k, _)| k == "JPY_SESSION_NAME")
                .map(|(_, v)| v.clone());
            self.0.lock().unwrap().push(name);
            FakeProvisioner.launch(spec, opts).await
        }
    }

    /// A session's kernel gets the notebook's OS path in
    /// `JPY_SESSION_NAME`, as under jupyter_server; a rename applies on the
    /// next restart; a kernel without a session keeps the host's default.
    #[tokio::test]
    async fn session_kernels_get_the_notebook_path() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("nb")).unwrap();
        std::fs::write(root.join("nb/x.ipynb"), "{}").unwrap();
        let provisioner = Arc::new(EnvProvisioner::default());
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![
                fake_spec("fake"),
                fake_spec("other"),
            ])),
            provisioner.clone(),
            Arc::new(FakeTransports::default()),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                root_dir: root.clone(),
                ..Default::default()
            },
        ));
        let sm = SessionManager::new(m.clone());
        let s = sm
            .create(SessionCreate {
                path: "nb/x.ipynb".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        m.wait_started(&s.kernel.id).await.unwrap();
        sm.update(
            &s.id,
            SessionPatch {
                path: Some("y.ipynb".into()),
                name: Some("y.ipynb".into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
        m.restart(&s.kernel.id).await.unwrap();
        sm.update(
            &s.id,
            SessionPatch {
                kernel: Some(KernelRef {
                    name: Some("other".into()),
                    id: None,
                }),
                ..Default::default()
            },
        )
        .await
        .unwrap();
        started(&m, None, None).await.unwrap();
        let path = |p: &str| Some(root.join(p).to_string_lossy().into_owned());
        assert_eq!(
            *provisioner.0.lock().unwrap(),
            [path("nb/x.ipynb"), path("y.ipynb"), path("y.ipynb"), None]
        );
    }

    #[test]
    fn session_kernel_path_is_the_notebook_directory() {
        assert_eq!(kernel_path("nb/x.ipynb"), "nb");
        assert_eq!(kernel_path("a/b/x.ipynb"), "a/b");
        assert_eq!(kernel_path("x.ipynb"), "");
        assert_eq!(kernel_path("../../etc/x.ipynb"), "../../etc");
    }

    pub(crate) fn manager(cull: Option<Duration>) -> Arc<KernelManager> {
        scripted(cull).0
    }

    fn scripted(cull: Option<Duration>) -> (Arc<KernelManager>, Arc<FakeTransports>) {
        with_config(KernelManagerConfig {
            cull_idle: cull,
            ..Default::default()
        })
    }

    fn with_config(config: KernelManagerConfig) -> (Arc<KernelManager>, Arc<FakeTransports>) {
        with_provisioner(config, Arc::new(FakeProvisioner))
    }

    fn with_provisioner(
        config: KernelManagerConfig,
        provisioner: Arc<dyn Provisioner>,
    ) -> (Arc<KernelManager>, Arc<FakeTransports>) {
        let transports = Arc::new(FakeTransports::default());
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![
                fake_spec("fake"),
                fake_spec("other"),
            ])),
            provisioner,
            transports.clone(),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                ..config
            },
        ));
        (m, transports)
    }

    /// `create_reporting` says whether the call made the session: of two
    /// creates for the path started together, one made it and the other
    /// found it; a later one finds it too. (The server's http tests cover
    /// the race through `notebook_open`.)
    #[tokio::test]
    async fn create_reporting_says_who_made_the_session() {
        let sm = Arc::new(SessionManager::new(manager(None)));
        let req = || SessionCreate {
            path: "a.ipynb".into(),
            name: None,
            type_: None,
            kernel: KernelRef {
                id: None,
                name: Some("fake".into()),
            },
        };
        let (a, b) = tokio::join!(sm.create_reporting(req()), sm.create_reporting(req()));
        let (a, b) = (a.unwrap(), b.unwrap());
        assert_eq!(a.0.id, b.0.id);
        assert_eq!([a.1, b.1].iter().filter(|m| **m).count(), 1, "one made it");
        let (c, made) = sm.create_reporting(req()).await.unwrap();
        assert_eq!(c.id, a.0.id);
        assert!(!made);
    }

    #[tokio::test]
    async fn kernelspecs_model_has_default_and_metadata() {
        let m = manager(None);
        let specs = m.kernelspecs().unwrap();
        assert_eq!(specs.default, "fake");
        assert_eq!(
            specs.kernelspecs["other"].spec.metadata["capabilities"]["jit"],
            serde_json::Value::Bool(false)
        );
        assert_eq!(specs.kernelspecs["fake"].spec.interrupt_mode, "message");
    }

    #[tokio::test]
    async fn kernel_lifecycle_and_models() {
        let m = manager(None);
        let k = started(&m, None, Some("nb/notebook.ipynb")).await.unwrap();
        assert_eq!(
            (k.name.as_str(), k.execution_state.as_str(), k.connections),
            ("fake", "idle", 0)
        );
        assert_eq!(m.list().len(), 1);
        m.interrupt(&k.id).await.unwrap();
        let r = m.restart(&k.id).await.unwrap();
        assert_eq!(
            (r.id.as_str(), r.execution_state.as_str()),
            (k.id.as_str(), "idle")
        );
        m.shutdown(&k.id).await.unwrap();
        assert!(m.list().is_empty());
        assert_eq!(m.get(&k.id).unwrap_err().status, 404);
        assert_eq!(m.start(Some("nope"), None).await.unwrap_err().status, 404);
    }

    struct Echo;
    #[async_trait]
    impl ganymede_host::Responder for Echo {
        async fn hello(&self, caller: &ganymede_host::Caller) -> ganymede_host::Hello {
            ganymede_host::Hello {
                notebook: Some(caller.kernel_id.clone()),
                methods: vec!["echo".into()],
            }
        }
        async fn call(
            &self,
            _caller: &ganymede_host::Caller,
            _method: &str,
            params: serde_json::Value,
        ) -> std::result::Result<serde_json::Value, ganymede_host::HostError> {
            Ok(params)
        }
    }

    /// The host answers a kernel's calls, and clients see none of the
    /// comm: not its open, the calls, the replies' statuses, or the
    /// subshell request. They do see what the cell prints.
    #[tokio::test]
    async fn host_calls_stay_out_of_what_clients_see() {
        let (m, transports) = scripted(None);
        transports
            .host
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let echo: Arc<dyn ganymede_host::Responder> = Arc::new(Echo);
        m.set_host(&echo, "1.2.3");
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let mut seen = Vec::new();
        let mut run = async |c: &mut crate::ClientConnection, code: &str| -> String {
            let req = Message::new("execute_request", "sess-c", "u", &ExecuteRequest::new(code));
            c.send(Channel::Shell, req).await.unwrap();
            let mut out = String::new();
            loop {
                let (channel, msg) = tokio::time::timeout(Duration::from_secs(5), c.recv())
                    .await
                    .unwrap()
                    .unwrap();
                if msg.msg_type() == "stream" {
                    out.push_str(msg.content["text"].as_str().unwrap());
                }
                let done = channel == Channel::Shell && msg.msg_type() == "execute_reply";
                seen.push(msg);
                if done {
                    return out;
                }
            }
        };
        let mut hello = String::new();
        for _ in 0..200 {
            hello = run(&mut c, "host-hello").await;
            if hello != "no host\n" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let hello: serde_json::Value = serde_json::from_str(hello.trim()).unwrap();
        assert_eq!(hello["notebook"], k.id.as_str());
        assert_eq!(hello["server"], "1.2.3");
        run(&mut c, r#"host echo {"x":1}"#).await;
        let mut answer = String::new();
        while answer.is_empty() {
            let (_, msg) = tokio::time::timeout(Duration::from_secs(5), c.recv())
                .await
                .unwrap()
                .unwrap();
            if msg.msg_type() == "stream" {
                answer = msg.content["text"].as_str().unwrap().to_string();
            }
            seen.push(msg);
        }
        assert_eq!(answer, "host 0: {\"id\":0,\"result\":{\"x\":1}}\n");
        // Anything late from the host's side would arrive by now.
        while let Ok(Some((_, msg))) =
            tokio::time::timeout(Duration::from_millis(300), c.recv()).await
        {
            seen.push(msg);
        }
        for msg in &seen {
            assert!(
                !msg.msg_type().starts_with("comm_")
                    && !msg.msg_type().contains("subshell")
                    && msg
                        .parent_header
                        .as_ref()
                        .is_none_or(|p| !p.session.starts_with("ganymede-host-")),
                "a client saw host traffic: {msg:?}"
            );
        }
    }

    #[tokio::test]
    async fn clients_see_iopub_and_only_their_own_replies() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut a = m.connect_client(&k.id).unwrap();
        let mut b = m.connect_client(&k.id).unwrap();
        assert_eq!(m.model(&k.id).unwrap().connections, 2);

        // Each client announces itself with a kernel_info_request so the
        // bridge learns its session id.
        for (c, sess) in [(&mut a, "sess-a"), (&mut b, "sess-b")] {
            c.send(
                Channel::Shell,
                Message::new("kernel_info_request", sess, "u", &serde_json::json!({})),
            )
            .await
            .unwrap();
        }
        a.send(
            Channel::Shell,
            Message::new("execute_request", "sess-a", "u", &ExecuteRequest::new("hi")),
        )
        .await
        .unwrap();

        let mut a_shell = 0;
        let mut a_iopub = 0;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline && a_shell < 2 {
            match tokio::time::timeout(Duration::from_millis(200), a.recv()).await {
                Ok(Some((Channel::Shell, _))) => a_shell += 1,
                Ok(Some((Channel::IoPub, _))) => a_iopub += 1,
                _ => {}
            }
        }
        assert_eq!(a_shell, 2, "a gets its kernel_info_reply and execute_reply");
        assert!(a_iopub >= 5);

        let mut b_shell_types = vec![];
        let mut b_iopub = 0;
        while let Ok(Some((ch, msg))) =
            tokio::time::timeout(Duration::from_millis(300), b.recv()).await
        {
            match ch {
                Channel::Shell => b_shell_types.push(msg.msg_type().to_string()),
                Channel::IoPub => b_iopub += 1,
                _ => {}
            }
        }
        assert_eq!(
            b_shell_types,
            vec!["kernel_info_reply"],
            "b never sees a's execute_reply"
        );
        assert!(b_iopub >= 5, "b sees a's iopub output");

        drop(a);
        assert_eq!(m.model(&k.id).unwrap().connections, 1);
        m.shutdown(&k.id).await.unwrap();
        assert!(
            b.recv().await.is_none(),
            "hub closes when the kernel is gone"
        );
    }

    /// Messages for `c` until none arrives for 300 ms.
    async fn drain(c: &mut crate::ClientConnection) -> Vec<(Channel, Message)> {
        let mut got = vec![];
        while let Ok(Some(m)) = tokio::time::timeout(Duration::from_millis(300), c.recv()).await {
            got.push(m);
        }
        got
    }

    #[tokio::test]
    async fn a_dropped_session_gets_its_buffered_output_on_reconnect() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut a = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        let exec = Message::new(
            "execute_request",
            "tab-1",
            "u",
            &ExecuteRequest::new("sleep 200"),
        );
        a.send(Channel::Shell, exec.clone()).await.unwrap();
        // The socket drops while the cell runs.
        drop(a);
        assert_eq!(m.model(&k.id).unwrap().connections, 0);
        tokio::time::sleep(Duration::from_millis(400)).await;

        let mut b = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        let got = drain(&mut b).await;
        let types: Vec<_> = got
            .iter()
            .filter(|(_, msg)| msg.parent_id() == Some(exec.msg_id()))
            .map(|(ch, msg)| (*ch, msg.msg_type().to_string()))
            .collect();
        assert!(
            types.contains(&(Channel::Shell, "execute_reply".into())),
            "{types:?}"
        );
        assert!(
            types.contains(&(Channel::IoPub, "execute_input".into())),
            "{types:?}"
        );
        // Replayed once: a second reconnect has nothing new.
        drop(b);
        let mut c = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        assert!(drain(&mut c).await.is_empty());
    }

    #[tokio::test]
    async fn another_session_discards_the_buffer() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut a = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        a.send(
            Channel::Shell,
            Message::new("execute_request", "tab-1", "u", &ExecuteRequest::new("hi")),
        )
        .await
        .unwrap();
        drop(a);
        tokio::time::sleep(Duration::from_millis(100)).await;
        let mut other = m.connect_client_as(&k.id, Some("tab-2")).unwrap();
        assert!(drain(&mut other).await.is_empty());
        drop(other);
        let mut back = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        assert!(
            drain(&mut back).await.is_empty(),
            "the buffer was discarded"
        );
    }

    #[tokio::test]
    async fn a_replaced_sessions_messages_do_not_reach_clients() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let kernel = m.get(&k.id).unwrap();
        let old = kernel.session().session_id().to_string();
        m.restart(&k.id).await.unwrap();
        let new = kernel.session().session_id().to_string();
        assert_ne!(old, new);
        let mut c = m.connect_client(&k.id).unwrap();
        drain(&mut c).await;

        let busy = |from: &str| {
            Message::new(
                "status",
                from,
                "kernel",
                &serde_json::json!({"execution_state": "busy"}),
            )
        };
        kernel.forward_from(&old, Channel::IoPub, busy(&old));
        assert!(drain(&mut c).await.is_empty(), "the old session's status");
        assert_eq!(m.model(&k.id).unwrap().execution_state, "idle");

        kernel.forward_from(&new, Channel::IoPub, busy(&new));
        let got = drain(&mut c).await;
        assert_eq!(got.len(), 1);
        assert_eq!(m.model(&k.id).unwrap().execution_state, "busy");
    }

    #[tokio::test]
    async fn a_new_connection_replaces_a_stale_one_with_its_session() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut old = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        let _other = m.connect_client_as(&k.id, Some("tab-2")).unwrap();
        let _new = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        let r = tokio::time::timeout(Duration::from_secs(1), old.recv()).await;
        assert!(matches!(r, Ok(None)));
        assert!(old.replaced());
        drop(old);
        assert_eq!(m.model(&k.id).unwrap().connections, 2);
    }

    #[tokio::test]
    async fn no_buffer_without_a_session_id_or_after_shutdown() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let a = m.connect_client(&k.id).unwrap();
        drop(a);
        m.restart(&k.id).await.unwrap();
        let mut b = m.connect_client(&k.id).unwrap();
        assert!(drain(&mut b).await.is_empty());
        drop(b);

        let a = m.connect_client_as(&k.id, Some("tab-1")).unwrap();
        drop(a);
        m.shutdown(&k.id).await.unwrap();
        assert!(m.connect_client_as(&k.id, Some("tab-1")).is_err());
    }

    #[tokio::test]
    async fn restart_announces_restarting_to_connected_clients() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        m.restart(&k.id).await.unwrap();
        let mut states = vec![];
        while let Ok(Some((ch, msg))) =
            tokio::time::timeout(Duration::from_millis(300), c.recv()).await
        {
            if ch == Channel::IoPub && msg.msg_type() == "status" {
                states.push(msg.content["execution_state"].as_str().unwrap().to_string());
            }
        }
        assert!(states.contains(&"restarting".to_string()), "{states:?}");
        assert_eq!(states.last().map(String::as_str), Some("idle"));
    }

    #[tokio::test]
    async fn cull_spares_a_kernel_connected_while_it_waited() {
        let m = manager(Some(Duration::from_millis(50)));
        let k = started(&m, Some("fake"), None).await.unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        // Hold the kernel's lifecycle, as a shutdown of an earlier
        // candidate holds its own, so the cull waits after choosing it.
        let kernel = m.get(&k.id).unwrap();
        let held = kernel.lifecycle.lock().await;
        let cull = tokio::spawn({
            let m = m.clone();
            async move { m.cull_idle().await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        let _c = m.connect_client(&k.id).unwrap();
        drop(held);
        assert!(cull.await.unwrap().is_empty());
        assert_eq!(m.list().len(), 1);
    }

    #[tokio::test]
    async fn cull_shuts_down_idle_unconnected_kernels() {
        let m = manager(Some(Duration::from_millis(50)));
        let k = started(&m, Some("fake"), None).await.unwrap();
        let busy = started(&m, Some("fake"), None).await.unwrap();
        let _c = m.connect_client(&busy.id).unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        // Told to stop, it starts no cull.
        assert!(m.cull_idle_unless(|| true).await.is_empty());
        assert_eq!(m.cull_idle().await, vec![k.id.clone()]);
        assert_eq!(m.list().len(), 1);
    }

    #[tokio::test]
    async fn sessions_create_reuse_patch_delete() {
        let m = manager(None);
        let sm = SessionManager::new(m.clone());
        let s = sm
            .create(SessionCreate {
                path: "a/b.ipynb".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        assert_eq!(
            (s.name.as_str(), s.type_.as_str(), s.kernel.name.as_str()),
            ("b.ipynb", "notebook", "fake")
        );
        assert_eq!(s.notebook.as_ref().unwrap().path, "a/b.ipynb");
        let again = sm
            .create(SessionCreate {
                path: "a/b.ipynb".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        assert_eq!(again.id, s.id);
        assert_eq!(m.list().len(), 1);

        let p = sm
            .update(
                &s.id,
                SessionPatch {
                    path: Some("c.ipynb".into()),
                    kernel: Some(KernelRef {
                        name: Some("other".into()),
                        id: None,
                    }),
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        assert_eq!(
            (p.path.as_str(), p.kernel.name.as_str()),
            ("c.ipynb", "other")
        );
        assert_eq!(m.list().len(), 1, "old kernel shut down on kernel change");

        sm.delete(&s.id).await.unwrap();
        assert!(m.list().is_empty());
        assert_eq!(sm.get(&s.id).unwrap_err().status, 404);
    }

    /// Two creates for one path at once make one session and one kernel;
    /// a create for a path whose kernel is gone starts a new one (#430).
    #[tokio::test]
    async fn concurrent_creates_share_a_session_and_a_dead_one_is_replaced() {
        let m = manager(None);
        let sm = SessionManager::new(m.clone());
        let req = || SessionCreate {
            path: "a.ipynb".into(),
            ..Default::default()
        };
        let (a, b) = tokio::join!(sm.create(req()), sm.create(req()));
        let (a, b) = (a.unwrap(), b.unwrap());
        assert_eq!(a.id, b.id);
        assert_eq!(a.kernel.id, b.kernel.id);
        assert_eq!(m.list().len(), 1);

        m.shutdown(&a.kernel.id).await.unwrap();
        let c = sm.create(req()).await.unwrap();
        assert_ne!(c.id, a.id);
        assert_ne!(c.kernel.id, a.kernel.id);
        assert_eq!(sm.get(&a.id).unwrap_err().status, 404);
        assert_eq!(sm.list().len(), 1);
    }

    /// Holds launches of the `other` kernelspec until notified.
    struct GatedProvisioner(Arc<tokio::sync::Notify>);
    #[async_trait]
    impl Provisioner for GatedProvisioner {
        async fn launch(
            &self,
            spec: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            if spec.name == "other" {
                self.0.notified().await;
            }
            FakeProvisioner.launch(spec, opts).await
        }
    }

    /// A slow kernel start holds up only its own path: other paths' creates
    /// and a create for a path that has a session go ahead (#444 review).
    #[tokio::test]
    async fn a_slow_kernel_start_holds_up_only_its_own_path() {
        let gate = Arc::new(tokio::sync::Notify::new());
        let m = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![
                fake_spec("fake"),
                fake_spec("other"),
            ])),
            Arc::new(GatedProvisioner(gate.clone())),
            Arc::new(FakeTransports::default()),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                ..Default::default()
            },
        ));
        let sm = SessionManager::new(m.clone());
        let req = |path: &str, kernel: &str| SessionCreate {
            path: path.into(),
            kernel: KernelRef {
                name: Some(kernel.into()),
                id: None,
            },
            ..Default::default()
        };
        let open = sm.create(req("a.ipynb", "fake")).await.unwrap();
        let slow = sm.create(req("slow.ipynb", "other"));
        let rest = async {
            let b = sm.create(req("b.ipynb", "fake")).await.unwrap();
            let again = sm.create(req("a.ipynb", "fake")).await.unwrap();
            gate.notify_one();
            (b, again)
        };
        let (slow, (b, again)) =
            tokio::time::timeout(Duration::from_secs(10), async { tokio::join!(slow, rest) })
                .await
                .expect("creates for other paths waited on the slow start");
        assert_eq!(again.id, open.id);
        assert_ne!(b.id, open.id);
        assert_eq!(slow.unwrap().kernel.name, "other");
        assert_eq!(sm.list().len(), 3);
        assert!(sm.path_locks.lock().unwrap().is_empty(), "path locks freed");
    }

    /// A delete that lands while a PATCH starts the new kernel wins: the
    /// session stays deleted and neither kernel is left running (#430).
    #[tokio::test]
    async fn a_session_deleted_during_a_kernel_change_stays_deleted() {
        let m = manager(None);
        let sm = SessionManager::new(m.clone());
        let s = sm
            .create(SessionCreate {
                path: "a.ipynb".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        let patch = SessionPatch {
            kernel: Some(KernelRef {
                name: Some("other".into()),
                id: None,
            }),
            ..Default::default()
        };
        let (patched, deleted) = tokio::join!(sm.update(&s.id, patch), sm.delete(&s.id));
        deleted.unwrap();
        assert_eq!(patched.unwrap_err().status, 404);
        assert_eq!(sm.get(&s.id).unwrap_err().status, 404);
        assert!(sm.list().is_empty());
        assert!(m.list().is_empty(), "{:?}", m.list());
    }

    async fn until_none(c: &mut crate::bridge::ClientConnection) -> Vec<(Channel, Message)> {
        let mut got = vec![];
        while let Some(m) = tokio::time::timeout(Duration::from_secs(2), c.recv())
            .await
            .expect("client closes")
        {
            got.push(m);
        }
        got
    }

    #[tokio::test]
    async fn shut_down_kernels_are_freed() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let weak = Arc::downgrade(&m.get(&k.id).unwrap());
        m.restart(&k.id).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        m.shutdown(&k.id).await.unwrap();
        until_none(&mut c).await;
        drop(c);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(weak.upgrade().is_none(), "RunningKernel leaked");
    }

    #[tokio::test]
    async fn kernel_that_dies_is_reported_dead_and_removed() {
        let (m, _) = with_config(KernelManagerConfig {
            restart_limit: 0,
            ..Default::default()
        });
        let sm = SessionManager::new(m.clone());
        let s = sm
            .create(SessionCreate {
                path: "nb.ipynb".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        let id = s.kernel.id;
        m.wait_started(&id).await.unwrap();
        let weak = Arc::downgrade(&m.get(&id).unwrap());
        let mut c = m.connect_client(&id).unwrap();
        c.send(
            Channel::Shell,
            Message::new("execute_request", "sess", "u", &ExecuteRequest::new("die")),
        )
        .await
        .unwrap();
        let got = until_none(&mut c).await;
        let last = got.last().expect("status: dead").1.clone();
        assert_eq!(
            (last.msg_type(), last.content["execution_state"].as_str()),
            ("status", Some("dead"))
        );
        assert!(m.list().is_empty());
        assert_eq!(m.get(&id).unwrap_err().status, 404);
        assert!(sm.list().is_empty(), "its session goes too");
        drop(c);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(weak.upgrade().is_none(), "RunningKernel leaked");
    }

    /// Send `code` as an execute_request; its message id.
    async fn run(c: &mut crate::ClientConnection, code: &str) -> String {
        let m = Message::new("execute_request", "sess", "u", &ExecuteRequest::new(code));
        let id = m.header.msg_id.clone();
        c.send(Channel::Shell, m).await.unwrap();
        id
    }

    /// Messages to `c` until the kernel reports `state` with no parent:
    /// a status the server announced, not one the kernel sent.
    async fn until_announced(
        c: &mut crate::ClientConnection,
        state: &str,
    ) -> Vec<(Channel, Message)> {
        let mut got = vec![];
        loop {
            let m = tokio::time::timeout(Duration::from_secs(5), c.recv())
                .await
                .expect("announced status")
                .expect("client open");
            let done = m.0 == Channel::IoPub
                && m.1.msg_type() == "status"
                && m.1.parent_header.is_none()
                && m.1.content["execution_state"] == state;
            got.push(m);
            if done {
                return got;
            }
        }
    }

    #[tokio::test]
    async fn a_crashed_kernel_is_restarted_and_its_requests_answered() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        run(&mut c, "x = 1").await;
        // A comm message ahead of the cell gets no reply, and doesn't take
        // the running cell's place: the cell still gets the error (#532).
        let comm = Message::new(
            "comm_msg",
            "sess",
            "u",
            &serde_json::json!({"comm_id": "c", "data": {}}),
        );
        c.send(Channel::Shell, comm).await.unwrap();
        let crash = run(&mut c, "die").await;
        let queued = run(&mut c, "after").await;
        let got = until_announced(&mut c, "restarting").await;
        let for_parent = |id: &str| -> Vec<(Channel, String, serde_json::Value)> {
            got.iter()
                .filter(|(_, m)| m.parent_id() == Some(id))
                .map(|(ch, m)| (*ch, m.msg_type().to_string(), m.content.clone()))
                .collect()
        };
        let crashed = for_parent(&crash);
        let types: Vec<_> = crashed.iter().map(|(ch, t, _)| (*ch, t.as_str())).collect();
        assert_eq!(
            types,
            [
                // The fake's `die` vanishes before it publishes anything.
                (Channel::IoPub, "error"),
                (Channel::Shell, "execute_reply"),
                (Channel::IoPub, "status"),
            ]
        );
        assert_eq!(crashed[0].2["ename"], "KernelDied");
        assert_eq!(crashed[1].2["status"], "error");
        assert_eq!(crashed[2].2["execution_state"], "idle");
        let aborted = for_parent(&queued);
        assert_eq!(aborted.len(), 2, "{aborted:?}");
        assert_eq!(
            (aborted[0].1.as_str(), aborted[0].2["status"].as_str()),
            ("execute_reply", Some("aborted"))
        );

        // The same kernel id runs again, with a fresh process.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while m.model(&k.id).unwrap().execution_state != "idle" {
            assert!(tokio::time::Instant::now() < deadline, "never idle again");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let again = run(&mut c, "hello").await;
        loop {
            let (ch, msg) = c.recv().await.unwrap();
            if ch == Channel::Shell && msg.parent_id() == Some(again.as_str()) {
                assert_eq!(msg.content["status"], "ok");
                assert_eq!(msg.content["execution_count"], 1, "a new kernel");
                break;
            }
        }
        assert_eq!(m.list().len(), 1);
        m.shutdown(&k.id).await.unwrap();
    }

    /// Messages a kernel never replies to (`comm_msg`) aren't kept for a
    /// crash's answers, so a widget's updates during a long cell can't
    /// push the running request out of the list (#532).
    #[tokio::test]
    async fn only_requests_wait_for_a_crash_answer() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let kernel = m.get(&k.id).unwrap();
        let cell = Message::new("execute_request", "sess", "u", &ExecuteRequest::new("x"));
        let comm = Message::new(
            "comm_msg",
            "sess",
            "u",
            &serde_json::json!({"comm_id": "c", "data": {}}),
        );
        kernel.sent_on_shell(&cell.header);
        for _ in 0..crate::kernels::UNANSWERED_LIMIT {
            kernel.sent_on_shell(&comm.header);
        }
        assert_eq!(
            kernel.unanswered_ids(),
            std::slice::from_ref(&cell.header.msg_id)
        );
        m.shutdown(&k.id).await.unwrap();
    }

    #[tokio::test]
    async fn a_kernel_that_keeps_crashing_is_left_dead() {
        let (m, _) = with_config(KernelManagerConfig {
            restart_limit: 2,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        for _ in 0..2 {
            run(&mut c, "die").await;
            until_announced(&mut c, "restarting").await;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
            while m.model(&k.id).unwrap().execution_state != "idle" {
                assert!(tokio::time::Instant::now() < deadline, "never idle again");
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }
        let crash = run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(crash.as_str()))
            .expect("the cell is answered");
        assert_eq!(reply.1.content["status"], "error");
        assert_eq!(
            statuses(&got).last().map(String::as_str),
            Some("dead"),
            "{:?}",
            statuses(&got)
        );
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn a_kernel_a_client_asked_to_exit_is_not_restarted() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        c.send(
            Channel::Control,
            Message::new(
                "shutdown_request",
                "sess",
                "u",
                &serde_json::json!({"restart": false}),
            ),
        )
        .await
        .unwrap();
        let got = until_none(&mut c).await;
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        assert_eq!(statuses(&got).last().map(String::as_str), Some("dead"));
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn a_shutdown_is_not_a_crash() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        m.shutdown(&k.id).await.unwrap();
        let got = until_none(&mut c).await;
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn control_and_kernel_info_statuses_do_not_change_execution_state() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        c.send(
            Channel::Shell,
            Message::new(
                "execute_request",
                "sess",
                "u",
                &ExecuteRequest::new("sleep 2000"),
            ),
        )
        .await
        .unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while m.model(&k.id).unwrap().execution_state != "busy" {
            assert!(tokio::time::Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // The fake answers kernel_info on control while a cell runs, with
        // busy and idle statuses of its own.
        let info = Message::new("kernel_info_request", "sess", "u", &serde_json::json!({}));
        let info_id = info.header.msg_id.clone();
        c.send(Channel::Control, info).await.unwrap();
        loop {
            let (ch, msg) = c.recv().await.unwrap();
            if ch == Channel::IoPub
                && msg.msg_type() == "status"
                && msg.parent_id() == Some(info_id.as_str())
                && msg.content["execution_state"] == "idle"
            {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(m.model(&k.id).unwrap().execution_state, "busy");
        m.shutdown(&k.id).await.unwrap();
    }

    /// A process that says the platform ended it while `lost` is set.
    struct LostProcess(
        Arc<dyn ganymede_kernel_host::KernelProcess>,
        Arc<AtomicBool>,
    );
    #[async_trait]
    impl ganymede_kernel_host::KernelProcess for LostProcess {
        // A pid, so the kernel's log is kept once it is left dead.
        fn pid(&self) -> Option<u32> {
            Some(1)
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            self.0.interrupt().await
        }
        async fn terminate(&self) -> ganymede_kernel_host::Result<()> {
            self.0.terminate().await
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            self.0.kill().await
        }
        async fn wait(&self) -> Option<i32> {
            self.0.wait().await
        }
        fn is_alive(&self) -> bool {
            self.0.is_alive()
        }
        fn kill_now(&self) {
            self.0.kill_now()
        }
        fn exit_reason(&self) -> Option<&'static str> {
            self.1.load(Ordering::SeqCst).then_some("lost")
        }
    }

    struct LostProvisioner(Arc<AtomicBool>);
    #[async_trait]
    impl Provisioner for LostProvisioner {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            _opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            let mut launched = in_process();
            launched.process = Arc::new(LostProcess(launched.process.clone(), self.0.clone()));
            Ok(launched)
        }
    }

    /// A manager whose kernels read as lost while the flag is set.
    fn losing(config: KernelManagerConfig) -> (Arc<KernelManager>, Arc<AtomicBool>) {
        let lost = Arc::new(AtomicBool::new(true));
        let (m, _) = with_provisioner(config, Arc::new(LostProvisioner(lost.clone())));
        (m, lost)
    }

    /// A process that says nothing is left to run it again: the provider
    /// that ran it went away (#983).
    struct GoneProcess(Arc<dyn ganymede_kernel_host::KernelProcess>);
    #[async_trait]
    impl ganymede_kernel_host::KernelProcess for GoneProcess {
        // A pid, so the kernel's log is kept once it is left dead.
        fn pid(&self) -> Option<u32> {
            Some(1)
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            self.0.interrupt().await
        }
        async fn terminate(&self) -> ganymede_kernel_host::Result<()> {
            self.0.terminate().await
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            self.0.kill().await
        }
        async fn wait(&self) -> Option<i32> {
            self.0.wait().await
        }
        fn is_alive(&self) -> bool {
            self.0.is_alive()
        }
        fn kill_now(&self) {
            self.0.kill_now()
        }
        fn exit_reason(&self) -> Option<&'static str> {
            Some("lost")
        }
        fn restartable(&self) -> bool {
            false
        }
    }

    struct GoneProvisioner;
    #[async_trait]
    impl Provisioner for GoneProvisioner {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            _opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            let mut launched = in_process();
            launched.process = Arc::new(GoneProcess(launched.process.clone()));
            Ok(launched)
        }
    }

    /// A kernel whose process went away is dead with reason `lost` at
    /// once, whatever the restart limits say: nothing is left to run it.
    #[tokio::test]
    async fn a_kernel_whose_process_is_gone_is_dead_with_no_restart() {
        let (m, _) = with_provisioner(KernelManagerConfig::default(), Arc::new(GoneProvisioner));
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let cell = run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        assert!(
            !statuses(&got).contains(&"restarting".to_string()),
            "{:?}",
            statuses(&got)
        );
        let last = got
            .iter()
            .rev()
            .find(|(ch, m)| *ch == Channel::IoPub && m.msg_type() == "status")
            .unwrap();
        assert_eq!(last.1.content["execution_state"], "dead");
        assert_eq!(last.1.content["reason"], "lost");
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(cell.as_str()))
            .expect("the cell is answered");
        assert!(reply.1.content["evalue"]
            .as_str()
            .unwrap()
            .contains("went away"));
        assert!(m.list().is_empty());
        let log = m.log(&k.id, None, 100).unwrap();
        assert!(
            log.lines.iter().any(|l| l.text.contains("went away")),
            "{:?}",
            log.lines
        );
    }

    /// A provisioner that keeps the startup timeout each launch was given.
    struct SeesTimeout(Arc<Mutex<Vec<Option<Duration>>>>);
    #[async_trait]
    impl Provisioner for SeesTimeout {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.0.lock().unwrap().push(opts.startup_timeout);
            Ok(in_process())
        }
    }

    /// A launch carries the configured startup timeout, so a registered
    /// kernel's start acknowledgement waits as long as any other start.
    #[tokio::test]
    async fn a_launch_carries_the_configured_startup_timeout() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        // `with_provisioner` configures 5 s, not the 60 s default.
        let (m, _) = with_provisioner(
            KernelManagerConfig::default(),
            Arc::new(SeesTimeout(seen.clone())),
        );
        started(&m, Some("fake"), None).await.unwrap();
        assert_eq!(*seen.lock().unwrap(), [Some(Duration::from_secs(5))]);
    }

    /// A provisioner whose kernels' process is gone, counting its launches.
    struct GoneOnce(Arc<AtomicUsize>);
    #[async_trait]
    impl Provisioner for GoneOnce {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            _opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            self.0.fetch_add(1, Ordering::SeqCst);
            let mut launched = in_process();
            launched.process = Arc::new(GoneProcess(launched.process.clone()));
            Ok(launched)
        }
    }

    /// A kernel whose process is gone, dead before it ever answered: the
    /// start fails and is not launched again, as nothing could run it.
    #[tokio::test]
    async fn a_gone_kernel_that_dies_before_it_answers_is_not_launched_again() {
        let launches = Arc::new(AtomicUsize::new(0));
        let (m, t) = with_provisioner(
            KernelManagerConfig::default(),
            Arc::new(GoneOnce(launches.clone())),
        );
        t.script.lock().unwrap().push_back(Launch::Die);
        let e = started(&m, Some("fake"), None).await.unwrap_err();
        assert_eq!(e.status, 404);
        assert!(
            e.message.contains("did not start: kernel died"),
            "{}",
            e.message
        );
        assert_eq!(
            launches.load(Ordering::SeqCst),
            1,
            "nothing is left to retry it with"
        );
        assert!(m.list().is_empty());
    }

    async fn until_idle(m: &KernelManager, id: &str) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while m.model(id).unwrap().execution_state != "idle" {
            assert!(tokio::time::Instant::now() < deadline, "never idle again");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Kill the kernel with a cell and wait for the announced status.
    async fn die_and_wait(
        c: &mut crate::ClientConnection,
        state: &str,
    ) -> (String, Vec<(Channel, Message)>) {
        let id = run(c, "die").await;
        (id, until_announced(c, state).await)
    }

    fn announced(got: &[(Channel, Message)], state: &str) -> Message {
        got.iter()
            .find(|(ch, m)| {
                *ch == Channel::IoPub
                    && m.msg_type() == "status"
                    && m.parent_header.is_none()
                    && m.content["execution_state"] == state
            })
            .unwrap_or_else(|| panic!("no announced {state}"))
            .1
            .clone()
    }

    #[tokio::test]
    async fn a_lost_kernel_restarts_with_a_reason() {
        let (m, _) = losing(KernelManagerConfig::default());
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let (cell, got) = die_and_wait(&mut c, "restarting").await;
        assert_eq!(announced(&got, "restarting").content["reason"], "lost");
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(cell.as_str()))
            .expect("the cell is answered");
        let text = reply.1.content["evalue"].as_str().unwrap();
        assert!(text.contains("system ended the kernel"), "{text}");
        assert!(text.contains("being restarted"), "{text}");
        until_idle(&m, &k.id).await;
        m.shutdown(&k.id).await.unwrap();
    }

    #[tokio::test]
    async fn a_kernel_lost_before_it_answers_is_dead_with_a_reason() {
        let lost = Arc::new(AtomicBool::new(true));
        let (m, t) = with_provisioner(
            KernelManagerConfig::default(),
            Arc::new(LostProvisioner(lost)),
        );
        t.script.lock().unwrap().extend([Launch::Die; 3]);
        let k = m.start(Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let got = until_none(&mut c).await;
        assert_eq!(announced(&got, "dead").content["reason"], "lost");
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn a_kernel_that_dies_before_it_answers_has_no_reason() {
        let (m, t) = scripted(None);
        t.script.lock().unwrap().extend([Launch::Die; 3]);
        let k = m.start(Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let got = until_none(&mut c).await;
        assert!(announced(&got, "dead").content.get("reason").is_none());
    }

    #[tokio::test]
    async fn a_lost_kernel_with_no_loss_restarts_is_left_dead() {
        let (m, _) = losing(KernelManagerConfig {
            lost_restart_limit: 0,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let cell = run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        assert_eq!(announced(&got, "dead").content["reason"], "lost");
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(cell.as_str()))
            .expect("the cell is answered");
        let text = reply.1.content["evalue"].as_str().unwrap();
        assert!(text.contains("restarts are off"), "{text}");
        let log = m.log(&k.id, None, 100).unwrap();
        assert!(log
            .lines
            .iter()
            .any(|l| l.text.contains("restarts are off")));
    }

    #[tokio::test]
    async fn a_crash_restart_has_no_reason() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let (_, got) = die_and_wait(&mut c, "restarting").await;
        assert!(announced(&got, "restarting")
            .content
            .get("reason")
            .is_none());
        until_idle(&m, &k.id).await;
        m.shutdown(&k.id).await.unwrap();
    }

    #[tokio::test]
    async fn a_kernel_lost_too_often_is_left_dead_with_a_reason() {
        let (m, _) = losing(KernelManagerConfig {
            restart_limit: 1,
            lost_restart_limit: 2,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        for _ in 0..2 {
            let (_, got) = die_and_wait(&mut c, "restarting").await;
            assert_eq!(announced(&got, "restarting").content["reason"], "lost");
            until_idle(&m, &k.id).await;
        }
        let cell = run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        let last = got
            .iter()
            .rev()
            .find(|(ch, m)| *ch == Channel::IoPub && m.msg_type() == "status")
            .unwrap();
        assert_eq!(last.1.content["execution_state"], "dead");
        assert_eq!(last.1.content["reason"], "lost");
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(cell.as_str()))
            .expect("the cell is answered");
        assert_eq!(reply.1.content["status"], "error");
        assert!(reply.1.content["evalue"]
            .as_str()
            .unwrap()
            .contains("too often"));
        assert!(m.list().is_empty());
        let log = m.log(&k.id, None, 100).unwrap();
        assert!(
            log.lines.iter().any(|l| l.text.contains("leaving it dead")),
            "{:?}",
            log.lines
        );
    }

    #[tokio::test]
    async fn losses_outside_the_window_never_reach_the_limit() {
        let (m, _) = losing(KernelManagerConfig {
            lost_restart_limit: 1,
            lost_restart_window: Duration::ZERO,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        for _ in 0..3 {
            die_and_wait(&mut c, "restarting").await;
            until_idle(&m, &k.id).await;
        }
        m.shutdown(&k.id).await.unwrap();
    }

    #[tokio::test]
    async fn losses_and_crashes_are_counted_apart() {
        let (m, lost) = losing(KernelManagerConfig {
            restart_limit: 1,
            lost_restart_limit: 5,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        // A loss does not use up the crash restart.
        die_and_wait(&mut c, "restarting").await;
        until_idle(&m, &k.id).await;
        lost.store(false, Ordering::SeqCst);
        die_and_wait(&mut c, "restarting").await;
        until_idle(&m, &k.id).await;
        run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        let last = got
            .iter()
            .rev()
            .find(|(ch, m)| *ch == Channel::IoPub && m.msg_type() == "status")
            .unwrap();
        assert_eq!(last.1.content["execution_state"], "dead");
        assert!(last.1.content.get("reason").is_none());
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn no_restarts_leaves_a_lost_kernel_dead_with_a_reason() {
        let (m, _) = losing(KernelManagerConfig {
            restart_limit: 0,
            ..Default::default()
        });
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        let cell = run(&mut c, "die").await;
        let got = until_none(&mut c).await;
        assert!(!statuses(&got).contains(&"restarting".to_string()));
        assert_eq!(announced(&got, "dead").content["reason"], "lost");
        let reply = got
            .iter()
            .find(|(ch, m)| *ch == Channel::Shell && m.parent_id() == Some(cell.as_str()))
            .expect("the cell is answered");
        let text = reply.1.content["evalue"].as_str().unwrap();
        assert!(text.contains("restarts are off"), "{text}");
        assert!(!text.contains("being restarted"), "{text}");
        assert!(m.list().is_empty());
    }

    fn statuses(got: &[(Channel, Message)]) -> Vec<String> {
        got.iter()
            .filter(|(ch, m)| *ch == Channel::IoPub && m.msg_type() == "status")
            .map(|(_, m)| m.content["execution_state"].as_str().unwrap().to_string())
            .collect()
    }

    #[tokio::test]
    async fn start_launches_again_when_a_kernel_dies_while_starting() {
        let (m, t) = scripted(None);
        t.script.lock().unwrap().extend([Launch::Die, Launch::Die]);
        let k = started(&m, Some("fake"), None).await.unwrap();
        assert_eq!(k.execution_state, "idle");
        assert_eq!(m.list().len(), 1);
    }

    #[tokio::test]
    async fn start_gives_up_after_three_launches() {
        let (m, t) = scripted(None);
        t.script.lock().unwrap().extend([Launch::Die; 3]);
        let e = started(&m, Some("fake"), None).await.unwrap_err();
        // Says why, not only that the kernel is gone.
        assert_eq!(e.status, 404);
        assert!(
            e.message.contains("did not start: kernel died"),
            "{}",
            e.message
        );
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn failed_restart_reports_dead_and_removes_the_kernel() {
        let (m, t) = scripted(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let weak = Arc::downgrade(&m.get(&k.id).unwrap());
        let mut c = m.connect_client(&k.id).unwrap();
        t.script.lock().unwrap().push_back(Launch::Fail);
        assert!(m.restart(&k.id).await.is_err());
        let states = statuses(&until_none(&mut c).await);
        assert_eq!(
            states.first().map(String::as_str),
            Some("restarting"),
            "{states:?}"
        );
        assert_eq!(
            states.last().map(String::as_str),
            Some("dead"),
            "{states:?}"
        );
        assert!(m.list().is_empty());
        drop(c);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(weak.upgrade().is_none(), "RunningKernel leaked");
    }

    #[tokio::test]
    async fn restart_that_never_answers_reports_dead() {
        let (m, t) = scripted(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let mut c = m.connect_client(&k.id).unwrap();
        t.script.lock().unwrap().extend([Launch::Die; 3]);
        assert!(m.restart(&k.id).await.is_err());
        let states = statuses(&until_none(&mut c).await);
        assert_eq!(
            states.last().map(String::as_str),
            Some("dead"),
            "{states:?}"
        );
        assert!(m.list().is_empty());
    }

    /// A kernel that never answers holds its start for the whole startup
    /// timeout (60 s by default, three attempts). A shutdown, a restart,
    /// a session's kernel change and the server's stop don't wait for that
    /// (#727).
    #[tokio::test]
    async fn a_kernel_that_never_answers_does_not_hold_up_shutdown_or_restart() {
        let quick = Duration::from_secs(5);

        // Shutdown, as a client's DELETE.
        let (m, t) = scripted(None);
        t.script.lock().unwrap().push_back(Launch::Silent);
        let k = m.start(Some("fake"), None).await.unwrap();
        tokio::time::timeout(quick, m.shutdown(&k.id))
            .await
            .expect("shutdown waits for the start")
            .unwrap();
        assert!(m.list().is_empty());
        assert_eq!(m.wait_started(&k.id).await.unwrap_err().status, 404);

        // Restart: the new launch answers.
        t.script.lock().unwrap().push_back(Launch::Silent);
        let k = m.start(Some("fake"), None).await.unwrap();
        let restarted = tokio::time::timeout(quick, m.restart(&k.id))
            .await
            .expect("restart waits for the start")
            .unwrap();
        assert_eq!(restarted.execution_state, "idle");
        m.shutdown(&k.id).await.unwrap();

        // A session's kernel change shuts the silent kernel down.
        let sessions = SessionManager::new(m.clone());
        t.script.lock().unwrap().push_back(Launch::Silent);
        let s = sessions
            .create(SessionCreate {
                path: "a.ipynb".into(),
                kernel: KernelRef {
                    id: None,
                    name: Some("fake".into()),
                },
                ..Default::default()
            })
            .await
            .unwrap();
        let old = s.kernel.id.clone();
        let changed = tokio::time::timeout(
            quick,
            sessions.update(
                &s.id,
                SessionPatch {
                    kernel: Some(KernelRef {
                        id: None,
                        name: Some("other".into()),
                    }),
                    ..Default::default()
                },
            ),
        )
        .await
        .expect("kernel change waits for the old kernel's start")
        .unwrap();
        assert_ne!(changed.kernel.id, old);
        assert!(m.get(&old).is_err());
        sessions.delete(&s.id).await.unwrap();

        // The server's stop.
        t.script.lock().unwrap().push_back(Launch::Silent);
        m.start(Some("fake"), None).await.unwrap();
        tokio::time::timeout(quick, m.shutdown_all())
            .await
            .expect("stop waits for the start");
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn a_shutdown_queued_behind_two_restarts_stops_the_second_ones_start() {
        // Restart twice, then quit, on a kernel that never answers: each
        // call stops the start of the one before, so the quit doesn't wait
        // for the second restart's kernel (#727).
        let (m, t) = scripted(None);
        for _ in 0..3 {
            t.script.lock().unwrap().push_back(Launch::Silent);
        }
        let k = m.start(Some("fake"), None).await.unwrap();
        let first = tokio::spawn({
            let (m, id) = (m.clone(), k.id.clone());
            async move { m.restart(&id).await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        let second = tokio::spawn({
            let (m, id) = (m.clone(), k.id.clone());
            async move { m.restart(&id).await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        tokio::time::timeout(Duration::from_secs(5), m.shutdown_all())
            .await
            .expect("stop waits for neither restart's start");
        assert!(m.list().is_empty());
        let first = first.await.unwrap().unwrap_err();
        assert_eq!(first.status, 409, "{}", first.message);
        let second = second.await.unwrap().unwrap_err();
        assert!(matches!(second.status, 404 | 409), "{}", second.message);
    }

    #[tokio::test]
    async fn a_dropped_restart_leaves_the_kernel_running() {
        // A restart whose caller goes away while it waits for the lock
        // still stops the stuck start; the dead session is then restarted
        // as a crash, and the next launch answers.
        let (m, t) = scripted(None);
        t.script.lock().unwrap().push_back(Launch::Silent);
        let k = m.start(Some("fake"), None).await.unwrap();
        let dropped = tokio::time::timeout(Duration::from_millis(20), m.restart(&k.id)).await;
        assert!(dropped.is_err(), "the restart waits for the start's lock");
        let model = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let Ok(model) = m.wait_started(&k.id).await {
                    break model;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the kernel comes back");
        assert_eq!(model.execution_state, "idle");
        m.shutdown(&k.id).await.unwrap();
    }

    #[tokio::test]
    async fn waiting_for_a_start_that_a_shutdown_cuts_short_answers_409() {
        let (m, t) = scripted(None);
        t.script.lock().unwrap().push_back(Launch::Silent);
        let k = m.start(Some("fake"), None).await.unwrap();
        let waiting = tokio::spawn({
            let (m, id) = (m.clone(), k.id.clone());
            async move { m.wait_started(&id).await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        tokio::time::timeout(Duration::from_secs(5), m.shutdown(&k.id))
            .await
            .expect("shutdown waits for the start")
            .unwrap();
        let e = waiting.await.unwrap().unwrap_err();
        assert_eq!(e.status, 409, "{}", e.message);
        assert!(m.list().is_empty());
    }

    #[tokio::test]
    async fn restart_racing_shutdown_leaves_nothing_running() {
        let m = manager(None);
        let k = started(&m, Some("fake"), None).await.unwrap();
        let weak = Arc::downgrade(&m.get(&k.id).unwrap());
        // The shutdown doesn't wait for the restart's new kernel to answer
        // (#727): `join!` polls the restart first, so it holds the lock,
        // sees the shutdown's bump, and stops waiting.
        let (restart, shutdown) = tokio::join!(m.restart(&k.id), m.shutdown(&k.id));
        assert!(shutdown.is_ok());
        let e = restart.unwrap_err();
        assert_eq!(e.status, 409, "{}", e.message);
        assert!(m.list().is_empty());

        // A restart that waited for a shutdown finds the kernel gone.
        let k = started(&m, Some("fake"), None).await.unwrap();
        let weak2 = Arc::downgrade(&m.get(&k.id).unwrap());
        let (shutdown, restart) = tokio::join!(m.shutdown(&k.id), m.restart(&k.id));
        assert!(shutdown.is_ok());
        assert_eq!(restart.unwrap_err().status, 404);
        assert!(m.list().is_empty());

        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(weak.upgrade().is_none() && weak2.upgrade().is_none());
    }

    /// A process that ignores the shutdown request and cannot be signalled.
    struct UnkillableProcess;
    #[async_trait]
    impl ganymede_kernel_host::KernelProcess for UnkillableProcess {
        fn pid(&self) -> Option<u32> {
            Some(1)
        }
        async fn interrupt(&self) -> ganymede_kernel_host::Result<()> {
            Ok(())
        }
        async fn terminate(&self) -> ganymede_kernel_host::Result<()> {
            Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied).into())
        }
        async fn kill(&self) -> ganymede_kernel_host::Result<()> {
            Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied).into())
        }
        async fn wait(&self) -> Option<i32> {
            std::future::pending().await
        }
        fn is_alive(&self) -> bool {
            true
        }
    }

    struct UnkillableProvisioner;
    #[async_trait]
    impl Provisioner for UnkillableProvisioner {
        async fn launch(
            &self,
            _spec: &Kernelspec,
            _opts: LaunchOptions,
        ) -> ganymede_kernel_host::Result<LaunchedKernel> {
            let mut launched = in_process();
            launched.process = Arc::new(UnkillableProcess);
            Ok(launched)
        }
    }

    #[tokio::test]
    async fn shutdown_succeeds_once_the_kernel_is_removed() {
        let m = KernelManager::new(
            Arc::new(StaticKernelspecs(vec![fake_spec("fake")])),
            Arc::new(UnkillableProvisioner),
            Arc::new(FakeTransports::default()),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                shutdown_grace: Duration::from_millis(20),
                ..Default::default()
            },
        );
        let k = started(&m, None, None).await.unwrap();
        // Signalling fails, but the kernel is removed and marked dead, so
        // the delete answers success, not a 5xx that a retry turns to 404.
        m.shutdown(&k.id).await.unwrap();
        assert!(m.list().is_empty());
        assert_eq!(m.get(&k.id).unwrap_err().status, 404);
    }

    #[tokio::test]
    async fn wait_in_flight_for_mount_blocks_on_create_and_update_only_for_matching_mount() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        use tokio::sync::Notify;

        struct Gate {
            entered: AtomicUsize,
            on_enter: Notify,
            released: AtomicBool,
            on_release: Notify,
        }
        impl Gate {
            fn new() -> Arc<Self> {
                Arc::new(Self {
                    entered: AtomicUsize::new(0),
                    on_enter: Notify::new(),
                    released: AtomicBool::new(false),
                    on_release: Notify::new(),
                })
            }
            async fn wait_entered(&self, n: usize) {
                loop {
                    let fut = self.on_enter.notified();
                    tokio::pin!(fut);
                    fut.as_mut().enable();
                    if self.entered.load(Ordering::SeqCst) >= n {
                        return;
                    }
                    fut.await;
                }
            }
            fn release(&self) {
                self.released.store(true, Ordering::SeqCst);
                self.on_release.notify_waiters();
            }
            fn reset(&self) {
                self.entered.store(0, Ordering::SeqCst);
                self.released.store(false, Ordering::SeqCst);
            }
        }

        struct GatedProvisioner(Arc<Gate>);
        #[async_trait]
        impl Provisioner for GatedProvisioner {
            async fn launch(
                &self,
                _spec: &Kernelspec,
                _opts: LaunchOptions,
            ) -> ganymede_kernel_host::Result<LaunchedKernel> {
                self.0.entered.fetch_add(1, Ordering::SeqCst);
                self.0.on_enter.notify_waiters();
                loop {
                    let fut = self.0.on_release.notified();
                    tokio::pin!(fut);
                    fut.as_mut().enable();
                    if self.0.released.load(Ordering::SeqCst) {
                        break;
                    }
                    fut.await;
                }
                Ok(in_process())
            }
        }

        let gate = Gate::new();
        let km = Arc::new(KernelManager::new(
            Arc::new(StaticKernelspecs(vec![fake_spec("fake")])),
            Arc::new(GatedProvisioner(gate.clone())),
            Arc::new(FakeTransports::default()),
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(5),
                ..Default::default()
            },
        ));
        let sm = Arc::new(SessionManager::new(km));

        // 1. In-flight `create` on `/MountB/nb.ipynb` blocks wait_in_flight("MountB")
        //    but NOT wait_in_flight("MountA").
        let sm_create = sm.clone();
        let create_task = tokio::spawn(async move {
            sm_create
                .create(SessionCreate {
                    path: "/MountB/nb.ipynb".into(),
                    name: None,
                    type_: Some("notebook".into()),
                    kernel: KernelRef {
                        id: None,
                        name: Some("fake".into()),
                    },
                })
                .await
        });
        gate.wait_entered(1).await;

        tokio::time::timeout(
            Duration::from_secs(1),
            sm.wait_in_flight_for_mount("MountA"),
        )
        .await
        .expect("MountA must not be blocked by MountB session create");

        let sm_wait = sm.clone();
        let mut wait_b =
            tokio::spawn(async move { sm_wait.wait_in_flight_for_mount("MountB").await });
        assert!(
            tokio::time::timeout(Duration::from_millis(80), &mut wait_b)
                .await
                .is_err(),
            "wait_in_flight_for_mount(MountB) must block while create is in flight"
        );
        gate.release();
        tokio::time::timeout(Duration::from_secs(5), wait_b)
            .await
            .unwrap()
            .unwrap();
        let created = create_task.await.unwrap().unwrap();

        // 2. In-flight `update` moving `/MountB/nb.ipynb` -> `MountC/nb.ipynb`
        //    blocks BOTH MountB and MountC, but NOT MountA.
        gate.reset();
        let sm_update = sm.clone();
        let sid = created.id.clone();
        let update_task = tokio::spawn(async move {
            sm_update
                .update(
                    &sid,
                    SessionPatch {
                        path: Some("MountC/nb.ipynb".into()),
                        name: None,
                        type_: None,
                        kernel: Some(KernelRef {
                            id: None,
                            name: Some("fake".into()),
                        }),
                    },
                )
                .await
        });
        gate.wait_entered(1).await;

        tokio::time::timeout(
            Duration::from_secs(1),
            sm.wait_in_flight_for_mount("MountA"),
        )
        .await
        .expect("MountA must not be blocked by MountB->MountC update");
        let sm_wait_b = sm.clone();
        let mut wait_b2 =
            tokio::spawn(async move { sm_wait_b.wait_in_flight_for_mount("MountB").await });
        let sm_wait_c = sm.clone();
        let mut wait_c =
            tokio::spawn(async move { sm_wait_c.wait_in_flight_for_mount("MountC").await });
        assert!(
            tokio::time::timeout(Duration::from_millis(80), &mut wait_b2)
                .await
                .is_err(),
            "update must block wait_in_flight for source mount"
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(80), &mut wait_c)
                .await
                .is_err(),
            "update must block wait_in_flight for destination mount"
        );
        gate.release();
        tokio::time::timeout(Duration::from_secs(5), wait_b2)
            .await
            .unwrap()
            .unwrap();
        tokio::time::timeout(Duration::from_secs(5), wait_c)
            .await
            .unwrap()
            .unwrap();
        update_task.await.unwrap().unwrap();
        sm.delete_for_mount("MountC").await;
        assert!(sm.list().is_empty());
    }
}
