//! Keeping launched kernels while the host replaces itself (#1306).
//!
//! The host takes a [`KernelHandoff`] from each kernel
//! ([`LaunchedKernel::hand_off`]), writes them somewhere the new image can
//! read, and calls [`exec`], which keeps the process id, the children and
//! the kernels' pipes. The new image gives each back to [`adopt`].
//!
//! On Linux a kernel asks for `SIGKILL` when the *thread* that forked it
//! ends (`PR_SET_PDEATHSIG`), and an `exec` ends every thread but the one
//! calling it. So [`exec`] runs on the thread that forks kernels, which
//! becomes the new image's main thread and the parent of the adopted
//! kernels. A host that may `exec` again after adopting must fork its
//! kernels from that main thread: run it under
//! [`host_kernels_on_this_thread`].

use crate::kernelspec::InterruptMode;
use crate::process::{self, ChildProcess, KeptPipes, Pipe, Readers};
use crate::{Error, LaunchOptions, LaunchedKernel, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::os::fd::{AsFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use tokio::sync::{oneshot, watch};

/// A kernel process: its id and the read ends of the pipes on its stdout
/// and stderr, which must stay open or its next write ends it (`SIGPIPE`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessHandoff {
    pub pid: u32,
    #[serde(default)]
    pub stdout: Option<RawFd>,
    #[serde(default)]
    pub stderr: Option<RawFd>,
}

/// What [`adopt`] needs to take over a launched kernel. It holds no key:
/// the adopter reads the connection file, which only the owner can.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KernelHandoff {
    pub process: ProcessHandoff,
    pub connection_file: PathBuf,
    #[serde(default)]
    pub interrupt_mode: InterruptMode,
}

impl KernelHandoff {
    /// The fds [`exec`] must keep open for this kernel.
    pub fn fds(&self) -> impl Iterator<Item = RawFd> {
        [self.process.stdout, self.process.stderr]
            .into_iter()
            .flatten()
    }
}

impl LaunchedKernel {
    /// What a new image needs to take this kernel over, or `None` when it
    /// can't be: no process of the host's own, no connection file, or the
    /// process has exited. Changes nothing.
    pub fn hand_off(&self) -> Option<KernelHandoff> {
        Some(KernelHandoff {
            process: self.process.hand_off()?,
            connection_file: self.connection_file.clone()?,
            interrupt_mode: self.interrupt_mode,
        })
    }
}

/// The adopted kernels not yet reaped. Also serializes [`adopt`], so two
/// calls can't both take one process or fd.
static ADOPTED: Mutex<BTreeSet<u32>> = Mutex::new(BTreeSet::new());

fn adopted() -> MutexGuard<'static, BTreeSet<u32>> {
    ADOPTED.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(target_os = "linux")]
pub(crate) fn has_adopted() -> bool {
    !adopted().is_empty()
}

fn refused(why: String) -> Error {
    Error::Io(std::io::Error::new(std::io::ErrorKind::InvalidInput, why))
}

/// Take over a kernel that the image before this one's [`exec`] launched
/// (or adopted). Of `opts`, only `kernel_id`, `quiet`, `prefix_output` and
/// `output` apply, as at launch.
///
/// Call it for every handoff before starting any process: the kept pipes
/// are inherited by children until they are adopted.
///
/// The pid must be a child of this process, and each fd a pipe or socket
/// that was inherited across an `exec` and not adopted yet; otherwise this
/// fails and neither signals the process nor closes an fd. For a child
/// that has already exited it returns [`Error::KernelDied`], having ended
/// what was left in its process group and removed its connection file.
pub async fn adopt(handoff: KernelHandoff, opts: LaunchOptions) -> Result<LaunchedKernel> {
    let KernelHandoff {
        process: ProcessHandoff {
            pid,
            stdout,
            stderr,
        },
        connection_file,
        interrupt_mode,
    } = handoff;
    // 0 and 1 name process groups or `init` to `kill` and `waitpid`.
    if pid <= 1 || i32::try_from(pid).is_err() {
        return Err(refused(format!("{pid} is not a kernel's process id")));
    }
    let mut running = adopted();
    if running.contains(&pid) {
        return Err(refused(format!("process {pid} is already adopted")));
    }
    let exited = match try_wait(pid) {
        Ok(status) => status.is_some(),
        Err(e) => {
            return Err(refused(format!(
                "process {pid} is not a child of this process: {e}"
            )))
        }
    };
    if exited {
        process::kill_group(pid);
        for fd in [stdout, stderr].into_iter().flatten() {
            if inherited_pipe(fd).is_ok() {
                // Owned so as to be closed.
                drop(take(fd));
            }
        }
        let _ = std::fs::remove_file(&connection_file);
        return Err(Error::KernelDied);
    }
    let connection = process::read_connection_file(&connection_file)?;
    // Both are checked before either is taken.
    for fd in [stdout, stderr].into_iter().flatten() {
        inherited_pipe(fd).map_err(|why| refused(format!("fd {fd} of process {pid} {why}")))?;
    }
    if stdout.is_some() && stdout == stderr {
        return Err(refused(format!(
            "process {pid} names one fd for both its pipes"
        )));
    }
    let stdout = stdout.map(take).transpose()?;
    let stderr = stderr.map(take).transpose()?;
    let pipes = KeptPipes::keep(
        stdout.as_ref().map(|fd| fd.as_fd()),
        stderr.as_ref().map(|fd| fd.as_fd()),
    );
    let stdout = stdout
        .map(|fd| tokio::process::ChildStdout::from_std(fd.into()))
        .transpose()?
        .map(|p| Box::pin(p) as Pipe);
    let stderr = stderr
        .map(|fd| tokio::process::ChildStderr::from_std(fd.into()))
        .transpose()?
        .map(|p| Box::pin(p) as Pipe);
    let readers = Readers::start(
        stdout,
        stderr,
        opts.kernel_id.as_deref().unwrap_or_default(),
        opts.prefix_output,
        opts.quiet,
        opts.output,
    );

    let (exit_tx, exit_rx) = watch::channel(None);
    let (status_tx, status_rx) = oneshot::channel();
    let reaped = Arc::new(AtomicBool::new(false));
    let reaped_tx = reaped.clone();
    // tokio can't wait on a child it didn't spawn.
    std::thread::Builder::new()
        .name("ganymede-kernel-wait".into())
        .spawn(move || {
            let status = wait(pid);
            // First, so nothing signals the pid once it can be reused.
            reaped_tx.store(true, Ordering::SeqCst);
            adopted().remove(&pid);
            let _ = status_tx.send(status);
        })?;
    running.insert(pid);
    drop(running);
    tokio::spawn(async move {
        let status = status_rx.await.ok().flatten();
        process::after_reap(pid, status, readers, exit_tx).await;
    });
    tracing::info!(pid, "adopted kernel");

    Ok(LaunchedKernel {
        connection: Some(connection),
        connection_file: Some(connection_file),
        process: Arc::new(ChildProcess::adopted(pid, exit_rx, reaped, pipes)),
        interrupt_mode,
    })
}

/// `waitpid` without blocking: the status of an exited child, reaping it,
/// `None` for one still running, or an error (`ECHILD`) for a process that
/// is not this one's child.
fn try_wait(pid: u32) -> std::io::Result<Option<std::process::ExitStatus>> {
    waitpid(pid, libc::WNOHANG)
}

/// Block until the child exits and reap it. `None` if something else did.
fn wait(pid: u32) -> Option<std::process::ExitStatus> {
    waitpid(pid, 0).ok().flatten()
}

fn waitpid(pid: u32, flags: libc::c_int) -> std::io::Result<Option<std::process::ExitStatus>> {
    loop {
        let mut status = 0;
        // SAFETY: `status` is a valid place for the result, and `pid` is
        // above 1, so one process is waited for.
        let rc = unsafe { libc::waitpid(pid as libc::pid_t, &mut status, flags) };
        if rc > 0 {
            return Ok(Some(std::process::ExitStatus::from_raw(status)));
        }
        if rc == 0 {
            return Ok(None);
        }
        let e = std::io::Error::last_os_error();
        if e.kind() != std::io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

/// Check that `fd` is a pipe or socket this process inherited and owns
/// nowhere else: not a standard stream, and not close-on-exec, which every
/// fd Rust opens is, as is one [`take`] has taken.
fn inherited_pipe(fd: RawFd) -> std::result::Result<(), &'static str> {
    if fd <= 2 {
        return Err("is not a kernel's pipe");
    }
    // SAFETY: an all-zero `stat` is a valid place for `fstat` to write.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: `stat` is valid for writes; `fstat` checks `fd` itself.
    if unsafe { libc::fstat(fd, &mut stat) } != 0 {
        return Err("is not open");
    }
    let kind = stat.st_mode & libc::S_IFMT;
    if kind != libc::S_IFIFO && kind != libc::S_IFSOCK {
        return Err("is not a pipe");
    }
    // SAFETY: F_GETFD takes no argument and only reads the fd's flags.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 || flags & libc::FD_CLOEXEC != 0 {
        return Err("was not inherited, or is already adopted");
    }
    Ok(())
}

/// Own `fd`, which [`inherited_pipe`] has passed, close-on-exec again.
fn take(fd: RawFd) -> std::io::Result<OwnedFd> {
    set_cloexec(fd, true)?;
    // SAFETY: `inherited_pipe` found `fd` open and owned by nothing in
    // this process, and the lock on `ADOPTED`, held by the caller, keeps a
    // second call from passing that check before the flag above is set.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Set or clear close-on-exec. Async-signal-safe and allocates nothing.
fn set_cloexec(fd: RawFd, on: bool) -> std::io::Result<()> {
    // SAFETY: F_GETFD and F_SETFD take no pointers and check `fd`
    // themselves.
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let flags = if on {
            flags | libc::FD_CLOEXEC
        } else {
            flags & !libc::FD_CLOEXEC
        };
        if libc::fcntl(fd, libc::F_SETFD, flags) < 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Replace this process's program with `cmd`, same process id, keeping the
/// fds in `keep` open: pass [`KernelHandoff::fds`] of every handoff. One
/// closed since, its kernel having ended, is passed over. It returns only
/// on failure, with every kernel still owned by this image.
///
/// Nothing is dropped or flushed. `cmd` should not redirect stdio, which
/// would be replaced even if the `exec` then failed.
///
/// On Linux it fails, leaving everything running, when an adopted kernel
/// would not survive it: see [`host_kernels_on_this_thread`].
pub async fn exec(cmd: std::process::Command, keep: Vec<RawFd>) -> std::io::Error {
    #[cfg(target_os = "linux")]
    {
        process::spawner::exec(cmd, keep).await
    }
    #[cfg(not(target_os = "linux"))]
    {
        // Held so no kernel spawned meanwhile inherits the kept fds.
        let _guard = process::SPAWN_FD_LOCK
            .write()
            .unwrap_or_else(|e| e.into_inner());
        exec_here(cmd, keep)
    }
}

/// [`exec`], on the calling thread.
pub(crate) fn exec_here(mut cmd: std::process::Command, keep: Vec<RawFd>) -> std::io::Error {
    let inherit = keep.clone();
    // SAFETY: the closure calls only `fcntl`, which is async-signal-safe,
    // and allocates nothing. (`exec` runs it in this process, unforked.)
    unsafe {
        cmd.pre_exec(move || {
            for &fd in &inherit {
                match set_cloexec(fd, false) {
                    // A kernel that ended since its handoff was taken: its
                    // pipes are closed, and `adopt` will leave it out.
                    Err(e) if e.raw_os_error() == Some(libc::EBADF) => {}
                    other => other?,
                }
            }
            Ok(())
        });
    }
    // `exec` resets SIGPIPE and changes directory before it can fail.
    // SAFETY: an all-zero `sigaction` is a valid place to write one.
    let mut sigpipe: libc::sigaction = unsafe { std::mem::zeroed() };
    // SAFETY: a null new action only reads the current one into `sigpipe`.
    let saved = unsafe { libc::sigaction(libc::SIGPIPE, std::ptr::null(), &mut sigpipe) } == 0;
    let cwd = cmd
        .get_current_dir()
        .and_then(|_| std::env::current_dir().ok());

    let error = cmd.exec();

    if saved {
        // SAFETY: `sigpipe` is the action read above.
        unsafe {
            libc::sigaction(libc::SIGPIPE, &sigpipe, std::ptr::null_mut());
        }
    }
    if let Some(cwd) = cwd {
        if let Err(e) = std::env::set_current_dir(&cwd) {
            tracing::warn!("could not return to {}: {e}", cwd.display());
        }
    }
    for &fd in &keep {
        match set_cloexec(fd, true) {
            Err(e) if e.raw_os_error() != Some(libc::EBADF) => {
                tracing::warn!("could not set close-on-exec on fd {fd}: {e}");
            }
            _ => {}
        }
    }
    error
}

/// Run `f` on a new thread, forking kernels from the calling one until it
/// returns. Call it from `main`, before anything launches a kernel, in a
/// host that may [`exec`] after it has [`adopt`]ed: adopted kernels are
/// children of the main thread, and on Linux they die with any `exec` from
/// another. Elsewhere it just runs `f`.
///
/// Fails, without running `f`, if a kernel was already launched or `exec`
/// tried.
pub fn host_kernels_on_this_thread<T: Send>(f: impl FnOnce() -> T + Send) -> std::io::Result<T> {
    #[cfg(target_os = "linux")]
    {
        process::spawner::run_here(f)
    }
    #[cfg(not(target_os = "linux"))]
    {
        Ok(f())
    }
}
