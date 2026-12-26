//! The state a restart in place carries across the `exec` (#1307): the old
//! image writes it ([`hand_over`]) and the new one reads it
//! ([`resume_from_env`]).
//!
//! It holds the token the server generated and the kernels' environments,
//! so it is written `0600` in the Jupyter runtime dir, never logged, and
//! removed as soon as it is read.

use super::{InPlace, Replaced, Request, Served, NONCE_ENV, STATE_FORMAT};
use crate::host::{HostApi, Owner};
use crate::server_info::ServerInfoFiles;
use anyhow::{bail, Context, Result};
use ganymede_api::{KernelManager, KernelState, SessionManager, SessionState};
use ganymede_kernel_host::handoff;
use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

/// How long a kernel that became busy after the restart was accepted is
/// waited for.
const BUSY_WAIT: Duration = Duration::from_secs(5);

/// How long the kernels have to close the host comm.
const HOST_CLOSE_WAIT: Duration = Duration::from_secs(5);

/// The file. It has no `Debug`: it holds secrets.
#[derive(Serialize, Deserialize)]
struct State {
    format: u32,
    nonce: String,
    /// The token the server made, when none was configured.
    #[serde(default)]
    token: Option<String>,
    /// `--ip` and `--port` as configured, so the listener is used again
    /// only while they are the same.
    ip: String,
    port: u16,
    /// The listening socket's fd number.
    #[serde(default)]
    listener: Option<RawFd>,
    kernels: Vec<KernelState>,
    sessions: Vec<SessionState>,
    /// The session each kernel's host calls answer for, and so whose grant
    /// it has. Required: without it a kernel two notebooks share could come
    /// out with the other's.
    owners: Vec<Owner>,
    /// What the server serves, which the sessions' and owners' paths are
    /// under.
    served: Vec<Root>,
    /// Set when the server set the kernels' crash reporting variable.
    #[serde(default)]
    kernel_env: Option<Replaced>,
}

/// One of [`Served`], its path as bytes: a path needn't be UTF-8.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Root {
    name: Option<String>,
    path: Vec<u8>,
}

fn roots(served: &Served) -> Vec<Root> {
    use std::os::unix::ffi::OsStrExt;
    served
        .iter()
        .map(|(name, path)| Root {
            name: name.clone(),
            path: path.as_os_str().as_bytes().to_vec(),
        })
        .collect()
}

/// Read first, so another format is refused for what it is.
#[derive(Deserialize)]
struct Head {
    format: u32,
    nonce: String,
}

fn file_name(pid: u32) -> String {
    format!("ganymede-restart-{pid}.json")
}

/// Write `state` for this process, replacing a file an earlier one left:
/// a new file, `0600`, following no symlink.
fn write(runtime_dir: &Path, pid: u32, state: &State) -> Result<PathBuf> {
    let mut builder = std::fs::DirBuilder::new();
    std::os::unix::fs::DirBuilderExt::mode(builder.recursive(true), 0o700);
    builder
        .create(runtime_dir)
        .with_context(|| format!("creating {}", runtime_dir.display()))?;
    let path = runtime_dir.join(file_name(pid));
    match std::fs::remove_file(&path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
            return Err(e).with_context(|| format!("removing {}", path.display()))
        }
        _ => {}
    }
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .with_context(|| format!("creating {}", path.display()))?;
    let written = (|| -> Result<()> {
        // Whatever the umask took away.
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        file.write_all(&serde_json::to_vec(state)?)?;
        Ok(())
    })();
    if let Err(e) = written {
        let _ = std::fs::remove_file(&path);
        return Err(e).with_context(|| format!("writing {}", path.display()));
    }
    Ok(path)
}

/// Whether the file is one this server wrote: a regular file of this user's
/// that no one else can read or write.
fn check_file(meta: &std::fs::Metadata, uid: u32) -> Result<()> {
    if !meta.file_type().is_file() {
        bail!("it is not a regular file");
    }
    if meta.uid() != uid {
        bail!("it belongs to another user");
    }
    if meta.mode() & 0o077 != 0 {
        bail!("others can use it");
    }
    Ok(())
}

/// Read the state the image before this one wrote. No error repeats what
/// is in the file.
fn read(path: &Path, nonce: &str, uid: u32) -> Result<State> {
    // Not followed if it is a symlink, and the file opened is the one
    // looked at.
    let seen = std::fs::symlink_metadata(path).context("it can't be read")?;
    check_file(&seen, uid)?;
    let mut file = std::fs::File::open(path).context("it can't be opened")?;
    let opened = file.metadata().context("it can't be read")?;
    check_file(&opened, uid)?;
    if (seen.dev(), seen.ino()) != (opened.dev(), opened.ino()) {
        bail!("it was replaced while being opened");
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).context("it can't be read")?;
    // `serde_json`'s message can quote a value, so only its place is said.
    let unreadable =
        |e: serde_json::Error| anyhow::anyhow!("not a state file (column {})", e.column());
    let head: Head = serde_json::from_slice(&bytes).map_err(unreadable)?;
    if head.nonce != nonce {
        bail!("it was written for another restart");
    }
    if head.format != STATE_FORMAT {
        bail!(
            "its format is {}, and this build reads {STATE_FORMAT}",
            head.format
        );
    }
    serde_json::from_slice(&bytes).map_err(unreadable)
}

/// What the image before this one handed on. Dropped before the kernels are
/// adopted, as when startup fails, it ends them: nothing else would.
pub struct Resume {
    token: Option<String>,
    ip: String,
    port: u16,
    listener: Option<std::net::TcpListener>,
    kernels: Orphans,
    sessions: Vec<SessionState>,
    owners: Vec<Owner>,
    served: Vec<Root>,
    kernel_env: Option<Replaced>,
}

/// Kernels no manager has yet.
struct Orphans(Vec<KernelState>);

impl Drop for Orphans {
    fn drop(&mut self) {
        for kernel in &self.0 {
            tracing::warn!(kernel = %kernel.id, "ending a kernel that was not adopted");
            handoff::end_unadopted(&kernel.process);
        }
    }
}

impl Resume {
    /// The token the server before this one generated.
    pub(crate) fn token(&self) -> Option<&str> {
        self.token.as_deref()
    }

    /// The listening socket, when `ip` and `port` are configured as they
    /// were: otherwise it is closed.
    pub(crate) fn take_listener(&mut self, ip: &str, port: u16) -> Option<std::net::TcpListener> {
        self.listener
            .take()
            .filter(|_| self.ip == ip && self.port == port)
    }

    /// What the server before this one replaced in its environment.
    pub fn kernel_env(&self) -> Option<Replaced> {
        self.kernel_env.clone()
    }

    /// Hand the kernels and sessions to `kernels` and `sessions`, and to
    /// `host` whose grant each kernel has. Call it
    /// after [`KernelManager::set_host`] and before anything starts a
    /// process. Returns how many kernels were kept.
    pub(crate) async fn adopt(
        mut self,
        kernels: &KernelManager,
        sessions: &SessionManager,
        host: &HostApi,
        served: &Served,
    ) -> usize {
        // The configuration changed between the check and the `exec`: the
        // paths carried are under another root, so the kernels are kept
        // and nothing that names a notebook is.
        if self.served != roots(served) {
            tracing::warn!(
                "the root directory or mounts changed across the restart: kernels are kept, \
                 without their sessions, notebooks or host API grants"
            );
            self.sessions.clear();
            self.owners = self
                .kernels
                .0
                .iter()
                .map(|k| Owner {
                    kernel_id: k.id.clone(),
                    session_id: None,
                    path: None,
                })
                .collect();
            for kernel in &mut self.kernels.0 {
                kernel.notebook = None;
            }
        }
        // Before any kernel is told of the host.
        host.begin_adopting(std::mem::take(&mut self.owners));
        // From here the manager ends what it can't take.
        let states = std::mem::take(&mut self.kernels.0);
        let kept = kernels.adopt(states).await.len();
        sessions.adopt(std::mem::take(&mut self.sessions));
        host.adopted();
        kept
    }
}

/// The state this image was started with, if it is a restart in place. Call
/// it from `main` before any thread starts: it removes [`NONCE_ENV`], so no
/// kernel inherits it. Without the variable, a file left by an earlier
/// process with this one's pid is removed unread.
pub fn resume_from_env() -> Result<Option<Resume>> {
    let nonce = std::env::var_os(NONCE_ENV);
    std::env::remove_var(NONCE_ENV);
    if nonce.is_some() {
        // The image before this one blocked the stop signals across the
        // `exec`. Let them in before any thread starts and inherits that;
        // one that is pending is noted, for `run_with` to act on.
        handoff::catch_stop_signals().context("stop signal handlers")?;
        handoff::unblock_stop_signals().context("unblocking stop signals")?;
    }
    resume(
        nonce,
        &ganymede_kernel_host::kernelspec::jupyter_runtime_dir(),
        std::process::id(),
    )
}

fn resume(nonce: Option<OsString>, runtime_dir: &Path, pid: u32) -> Result<Option<Resume>> {
    let path = runtime_dir.join(file_name(pid));
    let Some(nonce) = nonce else {
        let _ = std::fs::remove_file(&path);
        return Ok(None);
    };
    let state = read(&path, &nonce.to_string_lossy(), handoff::user_id());
    let _ = std::fs::remove_file(&path);
    let state = state.with_context(|| {
        format!(
            "cannot take over after a restart: state file {}",
            path.display()
        )
    })?;
    let kernels = Orphans(state.kernels);
    // Never an fd that a kernel's state names as its pipe.
    let listener = state.listener.filter(|fd| {
        !kernels.0.iter().any(|k| {
            let p = &k.process.process;
            [p.stdout, p.stderr].contains(&Some(*fd))
        })
    });
    let listener = listener.and_then(|fd| match handoff::take_listener(fd) {
        Ok(listener) => Some(listener),
        Err(e) => {
            eprintln!("ganymede: not using the listening socket from before the restart: {e}");
            None
        }
    });
    Ok(Some(Resume {
        token: state.token,
        ip: state.ip,
        port: state.port,
        listener,
        kernels,
        sessions: state.sessions,
        owners: state.owners,
        served: state.served,
        kernel_env: state.kernel_env,
    }))
}

/// What [`hand_over`] takes over from `run_with`.
pub(crate) struct Handover<'a> {
    pub program: &'a InPlace,
    pub kernels: &'a KernelManager,
    pub sessions: &'a SessionManager,
    pub host: &'a HostApi,
    pub token: Option<String>,
    pub ip: &'a str,
    pub port: u16,
    /// A duplicate of the listening socket.
    pub listener: Option<OwnedFd>,
    pub info_files: Option<Arc<ServerInfoFiles>>,
    pub collab: &'a crate::collab::Collab,
    pub served: &'a Served,
}

/// A stop signal waiting, or one that comes while `work` runs.
async fn unless_stopped(
    stop: &mut mpsc::Receiver<()>,
    work: impl std::future::Future<Output = ()>,
) -> bool {
    tokio::select! {
        biased;
        Some(()) = stop.recv() => false,
        () = work => true,
    }
}

async fn end(kernels: &KernelManager, ids: &[String]) {
    futures::future::join_all(ids.iter().map(|id| async move {
        if let Err(e) = kernels.shutdown(id).await {
            tracing::warn!(kernel = %id, "could not end a kernel that can't be kept: {e}");
        }
    }))
    .await;
}

/// Before the state is taken: end what can't be kept, wait a little for a
/// kernel that became busy, close the host comms, and save what the rooms
/// got meanwhile. `false`: a stop signal came. The rooms are saved either
/// way.
async fn settle(
    kernels: &KernelManager,
    stop: &mut mpsc::Receiver<()>,
    busy_wait: Duration,
    flush: impl std::future::Future<Output = ()>,
) -> bool {
    let left = kernels.hand_off().left;
    let idle = async {
        let deadline = tokio::time::Instant::now() + busy_wait;
        while !kernels.busy().is_empty() {
            if tokio::time::Instant::now() >= deadline {
                tracing::warn!(
                    kernels = ?kernels.busy(),
                    "restarting although kernels are busy: output they send meanwhile may be missing"
                );
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let go = unless_stopped(stop, end(kernels, &left)).await
        && unless_stopped(stop, idle).await
        && unless_stopped(stop, kernels.close_host_comms(HOST_CLOSE_WAIT)).await;
    // Not cut short by a signal: stopping saves no more than this.
    flush.await;
    go
}

/// Carry the kernels and sessions into a new image of this process, after
/// the server has stopped serving. Returns only when it doesn't: `Ok` when
/// a stop signal came first, so the caller stops as usual, and an error,
/// with every kernel shut down, when the restart failed.
pub(crate) async fn hand_over(
    over: Handover<'_>,
    request: Request,
    stop: &mut mpsc::Receiver<()>,
) -> Result<()> {
    let kernels = over.kernels;
    if !settle(kernels, stop, BUSY_WAIT, over.collab.flush_all()).await {
        return Ok(());
    }
    let handed = kernels.hand_off();
    // One that ended, or stopped being one to keep, since.
    if !unless_stopped(stop, end(kernels, &handed.left)).await {
        return Ok(());
    }
    let mut pipes = handed.pipes;
    let owners = over
        .host
        .owners(handed.kernels.iter().map(|k| k.id.as_str()));
    let listener = over.listener.as_ref().map(|fd| fd.as_raw_fd());
    pipes.extend(over.listener);
    let state = State {
        format: STATE_FORMAT,
        nonce: uuid::Uuid::new_v4().simple().to_string(),
        token: over.token,
        ip: over.ip.to_string(),
        port: over.port,
        listener,
        kernels: handed.kernels,
        sessions: over.sessions.hand_off(),
        owners,
        served: roots(over.served),
        kernel_env: over.program.kernel_env.clone(),
    };
    let runtime_dir = ganymede_kernel_host::kernelspec::jupyter_runtime_dir();
    let error = match write(&runtime_dir, std::process::id(), &state) {
        Ok(path) => {
            if stop.try_recv().is_ok() {
                let _ = std::fs::remove_file(&path);
                return Ok(());
            }
            // The new image writes its own.
            drop(over.info_files);
            let mut command = std::process::Command::new(&over.program.program);
            command
                .arg0(&over.program.program)
                .args(&over.program.args)
                .env(NONCE_ENV, &state.nonce);
            let error = handoff::exec(command, pipes).await;
            let _ = std::fs::remove_file(&path);
            // It gave up for a stop signal, or one came as well.
            if handoff::stop_signal_seen() {
                return Ok(());
            }
            anyhow::Error::from(error)
                .context(format!("running {}", over.program.program.display()))
        }
        Err(e) => e,
    };
    tracing::error!("the restart failed; shutting the kernels down: {error:#}");
    kernels.shutdown_all().await;
    // Held until here, so nothing is launched behind the shutdown.
    drop(request);
    Err(error.context("could not restart in place"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(nonce: &str) -> State {
        State {
            format: STATE_FORMAT,
            nonce: nonce.into(),
            token: Some("made".into()),
            ip: "127.0.0.1".into(),
            port: 0,
            listener: None,
            kernels: Vec::new(),
            sessions: Vec::new(),
            owners: Vec::new(),
            served: Vec::new(),
            kernel_env: None,
        }
    }

    fn mode(path: &Path) -> u32 {
        std::fs::symlink_metadata(path).unwrap().mode() & 0o7777
    }

    #[test]
    fn the_file_is_new_private_and_follows_no_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = dir.path().join("runtime");
        let path = write(&runtime, 7, &state("n")).unwrap();
        assert_eq!(path, runtime.join("ganymede-restart-7.json"));
        assert_eq!(mode(&path), 0o600);
        assert_eq!(mode(&runtime), 0o700);

        // One left behind is replaced, not written into.
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o666)).unwrap();
        write(&runtime, 7, &state("n")).unwrap();
        assert_eq!(mode(&path), 0o600);

        // A symlink in its place is removed; what it named is untouched.
        let target = dir.path().join("target");
        std::fs::write(&target, "mine").unwrap();
        std::fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink(&target, &path).unwrap();
        write(&runtime, 7, &state("n")).unwrap();
        assert!(std::fs::symlink_metadata(&path)
            .unwrap()
            .file_type()
            .is_file());
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "mine");
    }

    #[test]
    fn only_this_restarts_private_file_of_this_format_is_read() {
        let dir = tempfile::tempdir().unwrap();
        let uid = handoff::user_id();
        let path = write(dir.path(), 7, &state("n")).unwrap();
        let why = |path: &Path, nonce: &str, uid| match read(path, nonce, uid) {
            Ok(_) => panic!("read {}", path.display()),
            Err(e) => format!("{e:#}"),
        };
        assert_eq!(
            read(&path, "n", uid).unwrap().token.as_deref(),
            Some("made")
        );
        assert!(why(&path, "other", uid).contains("another restart"));
        assert!(why(&path, "n", uid + 1).contains("another user"));
        for bits in [0o640, 0o604, 0o620, 0o602] {
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(bits)).unwrap();
            assert!(
                why(&path, "n", uid).contains("others can use it"),
                "{bits:o}"
            );
        }
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();

        let link = dir.path().join("link");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(why(&link, "n", uid).contains("not a regular file"));
        assert!(why(dir.path(), "n", uid).contains("not a regular file"));
        assert!(why(&dir.path().join("none"), "n", uid).contains("can't be read"));

        let mut other = state("n");
        other.format = STATE_FORMAT + 1;
        let path = write(dir.path(), 8, &other).unwrap();
        assert!(why(&path, "n", uid).contains("its format is"));
        std::fs::write(&path, r#"{"format":1,"nonce":"n","ip":"s3cret"}"#).unwrap();
        let said = why(&path, "n", uid);
        assert!(said.contains("not a state file") && !said.contains("s3cret"));
    }

    #[test]
    fn the_file_is_removed_once_read_and_without_the_variable() {
        let dir = tempfile::tempdir().unwrap();
        let path = write(dir.path(), 7, &state("n")).unwrap();
        assert!(resume(None, dir.path(), 7).unwrap().is_none());
        assert!(!path.exists(), "a stale file is removed");

        let path = write(dir.path(), 7, &state("n")).unwrap();
        let resumed = resume(Some("n".into()), dir.path(), 7).unwrap().unwrap();
        assert_eq!(resumed.token(), Some("made"));
        assert!(!path.exists());

        // Refused, and gone all the same.
        let path = write(dir.path(), 7, &state("n")).unwrap();
        assert!(resume(Some("x".into()), dir.path(), 7).is_err());
        assert!(!path.exists());
    }

    #[test]
    fn the_listener_is_used_again_only_as_it_was_configured() {
        let resumed = || Resume {
            token: None,
            ip: "127.0.0.1".into(),
            port: 0,
            listener: Some(std::net::TcpListener::bind("127.0.0.1:0").unwrap()),
            kernels: Orphans(Vec::new()),
            sessions: Vec::new(),
            owners: Vec::new(),
            served: Vec::new(),
            kernel_env: None,
        };
        assert!(resumed().take_listener("127.0.0.1", 0).is_some());
        assert!(resumed().take_listener("127.0.0.1", 8888).is_none());
        assert!(resumed().take_listener("0.0.0.0", 0).is_none());
        // Closed, not merely left, when it isn't used.
        let mut r = resumed();
        let addr = r.listener.as_ref().unwrap().local_addr().unwrap();
        assert!(r.take_listener("::1", 0).is_none());
        std::net::TcpListener::bind(addr).unwrap();
    }

    /// A process as a kernel's state names it.
    fn kernel_state(pid: u32, connection_file: &Path) -> KernelState {
        serde_json::from_value(serde_json::json!({
            "id": "k", "name": "n", "spec": {"argv": ["run"]},
            "process": {"process": {"pid": pid}, "connection_file": connection_file},
        }))
        .unwrap()
    }

    #[test]
    fn kernels_not_adopted_are_ended() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("kernel.json");
        std::fs::write(&file, "{}").unwrap();
        let mut child = std::process::Command::new("sleep")
            .arg("60")
            .process_group(0)
            .spawn()
            .unwrap();
        let mut left = state("n");
        left.kernels = vec![kernel_state(child.id(), &file)];
        write(dir.path(), 7, &left).unwrap();
        let resumed = resume(Some("n".into()), dir.path(), 7).unwrap().unwrap();
        assert!(child.try_wait().unwrap().is_none(), "running until dropped");
        // As when startup fails.
        drop(resumed);
        assert!(!file.exists());
        // Reaped by the drop.
        assert!(child.try_wait().is_err());
    }

    use crate::restart::testing::Fake;

    /// Set in a test run again as a process of its own.
    const AS_CHILD: &str = "GANYMEDE_TEST_RESTART_CHILD";

    /// Run the test `name` of this module by itself in `command`, which
    /// runs this test program, and see it pass.
    fn run_alone(mut command: std::process::Command, name: &str) {
        let out = command
            .args(["--exact", &format!("restart::state::tests::{name}")])
            .arg("--nocapture")
            .env(AS_CHILD, "1")
            .output()
            .unwrap();
        let said = String::from_utf8_lossy(&out.stdout);
        assert!(
            out.status.success() && said.contains("1 passed"),
            "{}\n{said}\n{}",
            out.status,
            String::from_utf8_lossy(&out.stderr)
        );
    }

    /// The listener's fd number is not used when a kernel's state names it
    /// as a pipe: the fd stays the kernel's.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_kernels_pipe_is_not_taken_for_the_listener() {
        const FD: RawFd = 9;
        if std::env::var_os(AS_CHILD).is_none() {
            // The shell passes its stdin, a listening socket, on as `FD`,
            // inherited as a restart's is.
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let mut shell = std::process::Command::new("sh");
            shell
                .args(["-c", "exec 9<&0 </dev/null; exec \"$0\" \"$@\""])
                .arg(std::env::current_exe().unwrap())
                .stdin(OwnedFd::from(listener));
            run_alone(shell, "a_kernels_pipe_is_not_taken_for_the_listener");
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let resumed = |kernels| {
            let mut left = state("n");
            left.listener = Some(FD);
            left.kernels = kernels;
            write(dir.path(), 7, &left).unwrap();
            resume(Some("n".into()), dir.path(), 7).unwrap().unwrap()
        };
        let mut kernel = kernel_state(u32::MAX / 2, &dir.path().join("kernel.json"));
        kernel.process.process.stdout = Some(FD);
        assert!(resumed(vec![kernel]).listener.is_none());
        assert!(Path::new("/proc/self/fd/9").exists(), "left open");
        assert!(resumed(Vec::new()).listener.is_some(), "one to take");
    }

    /// What [`hand_over`] is given by a server on `fake`'s kernels.
    async fn hand_over_on(fake: &Fake, program: &str, stop: &mut mpsc::Receiver<()>) -> Result<()> {
        let s = &fake.state;
        let program = InPlace {
            program: program.into(),
            args: Vec::new(),
            kernel_env: None,
        };
        let host = HostApi::new(s.clone(), &crate::host::HostConfig::default());
        let request = Request {
            kept: 0,
            ended: 0,
            _hold: s.kernels.hold_launches(),
            _work: s.restart.work.hold().0,
            _flag: crate::restart::Control::default().take().unwrap(),
        };
        let over = Handover {
            program: &program,
            kernels: &s.kernels,
            sessions: &s.sessions,
            host: &host,
            token: None,
            ip: "127.0.0.1",
            port: 0,
            listener: None,
            info_files: None,
            collab: &s.collab,
            served: &Vec::new(),
        };
        hand_over(over, request, stop).await
    }

    /// What a room got after it was saved as the server stopped serving is
    /// saved again before the state is taken.
    #[tokio::test]
    async fn the_hand_over_saves_the_rooms_again() {
        let dir = tempfile::tempdir().unwrap();
        let fake = Fake::new(dir.path());
        crate::restart::testing::notebook(dir.path(), "nb.ipynb", "1");
        let s = &fake.state;
        let id = s.collab.index("nb.ipynb").await.0;
        let room = format!("json:notebook:{id}");
        // As `run_with` does, before what a kernel adds while it is busy.
        crate::collab::with_notebook(&s.collab, &s.contents, &room, |_| {
            ((), ganymede_documents::Effects::default())
        })
        .await
        .unwrap();
        s.collab.flush_all().await;
        crate::collab::with_notebook(&s.collab, &s.contents, &room, |room| {
            room.edit(|txn, roots| {
                let cell = serde_json::json!({
                    "cell_type": "markdown", "id": "late", "source": "added late",
                    "metadata": {},
                });
                ganymede_documents::schema::insert_cell(txn, &roots.cells, 0, cell);
            })
        })
        .await
        .unwrap();
        let file = dir.path().join("nb.ipynb");
        let saved = || std::fs::read_to_string(&file).unwrap();
        assert!(!saved().contains("added late"), "not saved yet");
        // A stop signal, so it returns instead of `exec`ing.
        let (tx, mut stop) = mpsc::channel(1);
        tx.send(()).await.unwrap();
        hand_over_on(&fake, "/nonexistent", &mut stop)
            .await
            .unwrap();
        assert!(saved().contains("added late"), "{}", saved());
    }

    /// An `exec` given up for a stop signal is a stop, not a failed restart.
    #[test]
    fn a_stop_signal_at_the_exec_stops_without_an_error() {
        let name = "a_stop_signal_at_the_exec_stops_without_an_error";
        if std::env::var_os(AS_CHILD).is_none() {
            let dir = tempfile::tempdir().unwrap();
            let mut child = std::process::Command::new(std::env::current_exe().unwrap());
            child.env("JUPYTER_RUNTIME_DIR", dir.path());
            run_alone(child, name);
            assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
            return;
        }
        handoff::catch_stop_signals().unwrap();
        let sent = std::process::Command::new("kill")
            .args(["-TERM", &std::process::id().to_string()])
            .status()
            .unwrap();
        assert!(sent.success());
        let runtime = tokio::runtime::Runtime::new().unwrap();
        runtime.block_on(async {
            crate::restart::testing::until(handoff::stop_signal_seen).await;
            let dir = tempfile::tempdir().unwrap();
            let fake = Fake::new(dir.path());
            // None is waiting on the channel: only the `exec` sees it.
            let (_keep, mut stop) = mpsc::channel(1);
            // Should it run, this process fails with its status.
            hand_over_on(&fake, "/bin/false", &mut stop).await.unwrap();
        });
    }

    /// A kernel busy when the restart starts is waited for, and the rooms
    /// are saved after that.
    #[tokio::test]
    async fn the_rooms_are_saved_after_a_busy_kernel_is_waited_for() {
        let dir = tempfile::tempdir().unwrap();
        let fake = Fake::new(dir.path());
        let kernels = &fake.state.kernels;
        fake.kernels.open.forget_permits(100);
        // A launch in flight is busy, and nothing `end`s it.
        let m = kernels.clone();
        let start = tokio::spawn(async move { m.start(Some("fake"), None).await });
        crate::restart::testing::until(|| !kernels.busy().is_empty()).await;
        let launcher = fake.kernels.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            launcher.open.add_permits(100);
        });
        let (_keep, mut stop) = mpsc::channel(1);
        let saved = std::sync::Mutex::new(Vec::new());
        let flush = async { saved.lock().unwrap().push(kernels.busy().is_empty()) };
        let go = settle(kernels, &mut stop, Duration::from_secs(30), flush).await;
        assert!(go);
        assert_eq!(*saved.lock().unwrap(), [true], "saved once, after the wait");
        start.await.unwrap().unwrap();
    }

    /// A stop signal cuts short the ending of a kernel that can't be kept;
    /// the rooms are saved all the same.
    #[tokio::test]
    async fn a_stop_signal_cuts_short_the_ending_of_kernels() {
        let dir = tempfile::tempdir().unwrap();
        let fake = Fake::new(dir.path());
        let kernels = &fake.state.kernels;
        let id = kernels.start(Some("fake"), None).await.unwrap().id;
        kernels.wait_started(&id).await.unwrap();
        // A restart of it that waits for its launch holds its lock, so
        // ending it waits too.
        fake.kernels.open.forget_permits(100);
        let m = kernels.clone();
        tokio::spawn(async move { m.restart(&id).await });
        let launched = &fake.kernels.launched;
        crate::restart::testing::until(|| launched.load(std::sync::atomic::Ordering::SeqCst) == 2)
            .await;
        let (tx, mut stop) = mpsc::channel(1);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            tx.send(()).await.unwrap();
            std::future::pending::<()>().await;
        });
        let mut saved = false;
        let flush = async { saved = true };
        let settled = settle(kernels, &mut stop, Duration::from_secs(30), flush);
        let go = tokio::time::timeout(Duration::from_secs(10), settled)
            .await
            .expect("the stop signal was not waited on");
        assert!(!go && saved);
    }
}
