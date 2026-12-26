//! Keeping launched kernels while the host replaces itself (#1306).
//!
//! The host takes a [`KernelHandoff`] from each kernel, with duplicates of
//! its pipes ([`LaunchedKernel::hand_off`]), writes the handoffs somewhere
//! the new image can read, and calls [`exec`] with the duplicates, which
//! keeps the process id, the children and those pipes. The new image gives
//! each handoff back to [`adopt`].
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
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use tokio::sync::{oneshot, watch};

/// A kernel process: its id and the fd numbers of the read ends of the
/// pipes on its stdout and stderr, which must stay open or its next write
/// ends it (`SIGPIPE`). The numbers are those of the [`OwnedFd`]s given with
/// it, so they name these pipes while those are held.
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

impl LaunchedKernel {
    /// What a new image needs to take this kernel over, and new duplicates,
    /// close-on-exec, of its pipes: keep them until they are passed to
    /// [`exec`], or drop them to give the handoff up. `None` when the kernel
    /// can't be handed off: no process of the host's own, no connection
    /// file, the process has exited, or a pipe can't be duplicated. Changes
    /// nothing else.
    pub fn hand_off(&self) -> Option<(KernelHandoff, Vec<OwnedFd>)> {
        let connection_file = self.connection_file.clone()?;
        let (process, pipes) = self.process.hand_off()?;
        let handoff = KernelHandoff {
            process,
            connection_file,
            interrupt_mode: self.interrupt_mode,
        };
        Some((handoff, pipes))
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
/// are inherited by children until they are adopted, and a pid that had been
/// reaped could be a new child's.
///
/// The pid must be a child of this process, and each fd a pipe or socket
/// that was inherited across the `exec`. On failure:
///
/// - For an impossible pid, one already adopted, or an fd that is
///   close-on-exec (this image opened it, so it launched that kernel, or has
///   adopted it), nothing is signalled, closed or removed.
/// - Otherwise the handoff is spent: its inherited pipes are closed and its
///   connection file removed. A process that is not a child of this one (it
///   was reaped before the `exec`) is not signalled.
/// - A child that has already exited gives [`Error::KernelDied`], and what
///   was left in its process group is killed.
/// - A running child that can't be taken over is killed, with its group, and
///   reaped, since nothing else would ever end it.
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
    if let Some(fd) = [stdout, stderr]
        .into_iter()
        .flatten()
        .find(|&fd| is_cloexec(fd))
    {
        return Err(refused(format!(
            "fd {fd} of process {pid} was not inherited, or is already adopted"
        )));
    }
    // Owned from here, so every way out below closes them.
    let own = |fd: Option<RawFd>| {
        fd.map(|fd| {
            inherited_pipe(fd)
                .and_then(|()| take(fd).map_err(|_| "could not be made close-on-exec"))
                .map_err(|why| refused(format!("fd {fd} of process {pid} {why}")))
        })
        .transpose()
    };
    let out = own(stdout);
    let err = if stdout.is_some() && stdout == stderr {
        Err(refused(format!(
            "process {pid} names one fd for both its pipes"
        )))
    } else {
        own(stderr)
    };
    let exited = match try_wait(pid) {
        Ok(status) => status.is_some(),
        Err(e) => {
            let _ = std::fs::remove_file(&connection_file);
            return Err(refused(format!(
                "process {pid} is not a child of this process: {e}"
            )));
        }
    };
    if exited {
        process::kill_group(pid);
        let _ = std::fs::remove_file(&connection_file);
        return Err(Error::KernelDied);
    }
    // From here the child is ours and running: every failure ends it.
    let unadopted = Unadopted {
        pid,
        connection_file: &connection_file,
    };
    let (stdout, stderr) = (out?, err?);
    let connection = process::read_connection_file(&connection_file)?;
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
    // The waiter owns the child now.
    std::mem::forget(unadopted);
    running.insert(pid);
    drop(running);
    let readers = Readers::start(
        stdout,
        stderr,
        opts.kernel_id.as_deref().unwrap_or_default(),
        opts.prefix_output,
        opts.quiet,
        opts.output,
    );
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

/// A running child of this process that [`adopt`] has not finished taking
/// over. Dropped, it ends the child and its group and removes its connection
/// file.
struct Unadopted<'a> {
    pid: u32,
    connection_file: &'a Path,
}

impl Drop for Unadopted<'_> {
    fn drop(&mut self) {
        process::kill_group(self.pid);
        // SAFETY: `kill` takes no pointers, and `pid` is a child not yet
        // reaped, so it names that process and no other.
        unsafe {
            libc::kill(self.pid as libc::pid_t, libc::SIGKILL);
        }
        wait(self.pid);
        let _ = std::fs::remove_file(self.connection_file);
    }
}

/// End a kernel the previous image handed off that will not be adopted, as
/// when the new image fails to start: nothing else would end it (on macOS it
/// would be left running). A running child of this process is killed with
/// its group and reaped; a process that is not a child of this one is not
/// signalled. The connection file is removed either way. An adopted kernel,
/// or an impossible pid, is left alone.
pub fn end_unadopted(handoff: &KernelHandoff) {
    let pid = handoff.process.pid;
    if pid <= 1 || i32::try_from(pid).is_err() {
        return;
    }
    // Held so no `adopt` takes the process meanwhile.
    let running = adopted();
    if running.contains(&pid) {
        return;
    }
    match try_wait(pid) {
        // Running: ended as an adoption that fails ends it.
        Ok(None) => drop(Unadopted {
            pid,
            connection_file: &handoff.connection_file,
        }),
        // Exited, and reaped now: what is left of its group goes too.
        Ok(Some(_)) => {
            process::kill_group(pid);
            let _ = std::fs::remove_file(&handoff.connection_file);
        }
        Err(_) => {
            let _ = std::fs::remove_file(&handoff.connection_file);
        }
    }
}

/// Take back a listening TCP socket that the image before this one's
/// [`exec`] passed, and make it close-on-exec again. `fd` must be an
/// inherited one (not close-on-exec, which every fd this image opened is).
/// A socket that is not a listening TCP socket is closed, and is an error.
/// Anything else is an error and is left open.
pub fn take_listener(fd: RawFd) -> std::io::Result<std::net::TcpListener> {
    let not =
        |why: &str| std::io::Error::new(std::io::ErrorKind::InvalidInput, format!("fd {fd} {why}"));
    // Held, as by `adopt`, so two calls can't both own one fd.
    let _taking = adopted();
    inherited_socket(fd).map_err(not)?;
    let owned = take(fd)?;
    if !is_listening_tcp(&owned) {
        return Err(not("is not a listening TCP socket"));
    }
    Ok(owned.into())
}

/// Check that `fd` is a socket this process inherited.
fn inherited_socket(fd: RawFd) -> std::result::Result<(), &'static str> {
    inherited_pipe(fd)?;
    // SAFETY: an all-zero `stat` is a valid place for `fstat` to write.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: `stat` is valid for writes; `fstat` checks `fd` itself.
    if unsafe { libc::fstat(fd, &mut stat) } != 0 || stat.st_mode & libc::S_IFMT != libc::S_IFSOCK {
        return Err("is not a socket");
    }
    Ok(())
}

fn is_listening_tcp(fd: &OwnedFd) -> bool {
    let option = |name: libc::c_int| {
        let mut value: libc::c_int = 0;
        let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        // SAFETY: `value` and `len` are valid for writes, and `len` is
        // `value`'s size.
        let rc = unsafe {
            libc::getsockopt(
                fd.as_raw_fd(),
                libc::SOL_SOCKET,
                name,
                std::ptr::addr_of_mut!(value).cast(),
                &mut len,
            )
        };
        (rc == 0).then_some(value)
    };
    // SAFETY: an all-zero `sockaddr_storage` is a valid place to write an
    // address.
    let mut addr: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::sockaddr_storage>() as libc::socklen_t;
    // SAFETY: `addr` and `len` are valid for writes, and `len` is `addr`'s
    // size.
    let named = unsafe {
        libc::getsockname(
            fd.as_raw_fd(),
            std::ptr::addr_of_mut!(addr).cast(),
            &mut len,
        )
    } == 0;
    let family = libc::c_int::from(addr.ss_family);
    named
        && (family == libc::AF_INET || family == libc::AF_INET6)
        && option(libc::SO_TYPE) == Some(libc::SOCK_STREAM)
        && option(libc::SO_ACCEPTCONN).is_some_and(|v| v != 0)
}

/// The user this process runs as (its effective uid), to check that a file
/// it reads back is its own.
pub fn user_id() -> u32 {
    // SAFETY: `geteuid` has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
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

/// Whether `fd` is open and close-on-exec, as every fd Rust opens is, and
/// one [`take`] has taken.
fn is_cloexec(fd: RawFd) -> bool {
    // SAFETY: F_GETFD takes no argument and only reads the fd's flags.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    flags >= 0 && flags & libc::FD_CLOEXEC != 0
}

/// Check that `fd` is a pipe or socket this process inherited and owns
/// nowhere else: not a standard stream, and not close-on-exec.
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
    if is_cloexec(fd) {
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

/// Replace this process's program with `cmd`, same process id, keeping
/// `pipes` open: pass what [`LaunchedKernel::hand_off`] gave with every
/// handoff. Owning them is what keeps their numbers, which the handoffs
/// name, from being reused meanwhile, even when a kernel ends. It returns
/// only on failure, with `pipes` closed and every kernel still owned by this
/// image.
///
/// Nothing is dropped or flushed. `cmd` should not redirect stdio, which
/// would be replaced even if the `exec` then failed.
///
/// On Linux it fails, leaving everything running, when an adopted kernel
/// would not survive it: see [`host_kernels_on_this_thread`].
pub async fn exec(cmd: std::process::Command, pipes: Vec<OwnedFd>) -> std::io::Error {
    #[cfg(target_os = "linux")]
    {
        process::spawner::exec(cmd, pipes).await
    }
    #[cfg(not(target_os = "linux"))]
    {
        // Held so no kernel spawned meanwhile inherits the pipes.
        let _guard = process::SPAWN_FD_LOCK
            .write()
            .unwrap_or_else(|e| e.into_inner());
        exec_here(cmd, pipes)
    }
}

/// [`exec`], on the calling thread.
pub(crate) fn exec_here(mut cmd: std::process::Command, pipes: Vec<OwnedFd>) -> std::io::Error {
    let inherit: Vec<RawFd> = pipes.iter().map(|fd| fd.as_raw_fd()).collect();
    // SAFETY: the closure calls only `fcntl`, which is async-signal-safe,
    // and allocates nothing. (`exec` runs it in this process, unforked.)
    unsafe {
        cmd.pre_exec(move || {
            for &fd in &inherit {
                set_cloexec(fd, false)?;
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

    // Their close-on-exec flag is cleared, so they go before a kernel can
    // be forked and inherit them.
    drop(pipes);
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::IntoRawFd;

    /// `fd` as an `exec` would leave it: open and not close-on-exec.
    fn inheritable(fd: impl Into<OwnedFd>) -> RawFd {
        let fd = fd.into().into_raw_fd();
        set_cloexec(fd, false).unwrap();
        fd
    }

    fn is_open(fd: RawFd) -> bool {
        // SAFETY: F_GETFD only reads the fd's flags.
        unsafe { libc::fcntl(fd, libc::F_GETFD) >= 0 }
    }

    #[test]
    fn take_listener_takes_only_an_inherited_listening_tcp_socket() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        // Opened here, so close-on-exec: refused, and left open.
        let ours = listener.as_raw_fd();
        assert!(take_listener(ours).is_err());
        assert!(is_open(ours));

        let fd = inheritable(listener);
        let taken = take_listener(fd).unwrap();
        assert_eq!(taken.local_addr().unwrap(), addr);
        assert!(is_cloexec(taken.as_raw_fd()), "made close-on-exec");
        // Taken once: it is close-on-exec now.
        assert!(take_listener(fd).is_err());

        // A connected TCP socket and a Unix listener are sockets, but not
        // what was asked for: closed.
        let client = std::net::TcpStream::connect(addr).unwrap();
        let fd = inheritable(client);
        assert!(take_listener(fd).is_err());
        assert!(!is_open(fd));
        let dir = tempfile::tempdir().unwrap();
        let unix = std::os::unix::net::UnixListener::bind(dir.path().join("s")).unwrap();
        let fd = inheritable(unix);
        assert!(take_listener(fd).is_err());
        assert!(!is_open(fd));
        let udp = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let fd = inheritable(udp);
        assert!(take_listener(fd).is_err());

        // Not a socket: left open.
        let file = std::fs::File::create(dir.path().join("f")).unwrap();
        let fd = inheritable(file);
        assert!(take_listener(fd).is_err());
        assert!(is_open(fd));
        // SAFETY: `fd` is open and owned by nothing else.
        drop(unsafe { OwnedFd::from_raw_fd(fd) });
        assert!(take_listener(0).is_err());
    }

    fn handoff(pid: u32, connection_file: &Path) -> KernelHandoff {
        KernelHandoff {
            process: ProcessHandoff {
                pid,
                stdout: None,
                stderr: None,
            },
            connection_file: connection_file.to_path_buf(),
            interrupt_mode: InterruptMode::default(),
        }
    }

    fn exists(pid: u32) -> bool {
        // SAFETY: signal 0 sends nothing.
        unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
    }

    #[test]
    // The function under test reaps the child.
    #[allow(clippy::zombie_processes)]
    fn end_unadopted_ends_a_child_with_its_group_and_nothing_else() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("kernel.json");

        // A child in its own group, with a child of its own.
        std::fs::write(&file, "{}").unwrap();
        let mut cmd = std::process::Command::new("sh");
        cmd.args(["-c", "sleep 60 & echo $!; wait"])
            .stdout(std::process::Stdio::piped())
            .process_group(0);
        let mut child = cmd.spawn().unwrap();
        let mut line = String::new();
        std::io::BufRead::read_line(
            &mut std::io::BufReader::new(child.stdout.take().unwrap()),
            &mut line,
        )
        .unwrap();
        let grandchild: u32 = line.trim().parse().unwrap();
        end_unadopted(&handoff(child.id(), &file));
        assert!(!file.exists());
        // Reaped here: `std` finds nothing to wait for.
        assert!(try_wait(child.id()).is_err());
        // The grandchild is reaped by `init`, in its own time.
        let running = |pid: u32| {
            std::fs::read_to_string(format!("/proc/{pid}/stat"))
                .map(|s| !s.contains(") Z "))
                .unwrap_or_else(|_| cfg!(not(target_os = "linux")) && exists(pid))
        };
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while running(grandchild) && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(!running(grandchild), "the group was killed");

        // Not a child of this process: not signalled.
        std::fs::write(&file, "{}").unwrap();
        let parent = std::os::unix::process::parent_id();
        end_unadopted(&handoff(parent, &file));
        assert!(!file.exists());
        assert!(exists(parent));

        // Impossible pids are not signalled, and nothing is removed.
        std::fs::write(&file, "{}").unwrap();
        for pid in [0, 1, u32::MAX] {
            end_unadopted(&handoff(pid, &file));
        }
        assert!(file.exists());
    }
}
