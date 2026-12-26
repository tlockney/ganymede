//! Provisioners: how a kernel comes to exist, and the process handle.

use crate::kernelspec::{InterruptMode, Kernelspec};
use crate::{Error, Result};
use async_trait::async_trait;
use ganymede_protocol::ConnectionInfo;
#[cfg(all(feature = "subprocess", unix))]
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::path::{Path, PathBuf};
#[cfg(feature = "subprocess")]
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::watch;

/// A running kernel's process, or whatever stands in for one.
#[async_trait]
pub trait KernelProcess: Send + Sync {
    fn pid(&self) -> Option<u32>;
    /// Deliver an interrupt signal. `Err(Unsupported)` when the process
    /// cannot be signalled; the session then falls back to the control
    /// channel if the kernelspec allows.
    async fn interrupt(&self) -> Result<()>;
    /// Ask the process to exit (SIGTERM on Unix), the step between a
    /// `shutdown_request` and [`KernelProcess::kill`]. `Err(Unsupported)`
    /// by default; the session then goes straight to `kill`.
    async fn terminate(&self) -> Result<()> {
        Err(Error::Unsupported("terminate"))
    }
    async fn kill(&self) -> Result<()>;
    /// Resolves when the process exits, with its exit code if known.
    async fn wait(&self) -> Option<i32>;
    fn is_alive(&self) -> bool;
    /// Kill without waiting, for use in `Drop`. Does nothing by default.
    fn kill_now(&self) {}
    /// Why the kernel ended, when it knows more than an exit code: an
    /// app's registered kernel says `"lost"` when the platform ended it
    /// ([`crate::registered::Ended`]). None by default.
    fn exit_reason(&self) -> Option<&'static str> {
        None
    }
    /// Whether the host may start the kernel again after it ends. False
    /// for one whose process is gone for good, such as a kernel provider
    /// whose connection closed ([`crate::registered::Ended::Gone`]):
    /// nothing is left to run it. True by default.
    fn restartable(&self) -> bool {
        true
    }
    /// Whether this kernel is run by an external kernel provider connected
    /// over the kernel provider socket (`Origin::Provider`, #983, #1059).
    /// False for OS subprocesses and embedded in-app kernels.
    fn is_provider(&self) -> bool {
        false
    }
    /// What a new image of the host needs to take this process over after
    /// an [`exec`](crate::handoff::exec), with the fds it names, which the
    /// caller keeps for that call: none by default, once the process has
    /// exited, and when its pipes can't be duplicated. Only
    /// [`SubprocessProvisioner`]'s processes can be handed off.
    #[cfg(all(feature = "subprocess", unix))]
    fn hand_off(&self) -> Option<(crate::handoff::ProcessHandoff, Vec<OwnedFd>)> {
        None
    }
}

pub struct LaunchedKernel {
    /// Where the kernel's ZeroMQ sockets listen. `None` for a kernel with
    /// no sockets, such as one an app runs in-process; its
    /// [`TransportFactory`](crate::TransportFactory) connects it another way.
    pub connection: Option<ConnectionInfo>,
    /// Written by the provisioner and removed on drop, when applicable.
    pub connection_file: Option<PathBuf>,
    pub process: Arc<dyn KernelProcess>,
    pub interrupt_mode: InterruptMode,
}

/// Dropping a launch kills its process if it is still running, as
/// [`KernelProcess::kill_now`] does, and removes its connection file. A
/// launch cancelled between the fork and the kernel's first answer
/// would otherwise leave the kernel running with no way to reach it.
/// Shut a kernel down before dropping its launch to let it exit cleanly.
impl Drop for LaunchedKernel {
    fn drop(&mut self) {
        if self.process.is_alive() {
            self.process.kill_now();
        }
        if let Some(p) = &self.connection_file {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// Where a line of a kernel's [`KernelOutput`] came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputSource {
    /// The kernel process's own stdout (not its cell output).
    Stdout,
    /// The kernel process's stderr.
    Stderr,
    /// The provisioner, about the process: its start and its exit.
    Host,
}

/// Receives a kernel process's output a line at a time, without the line
/// ending, and the provisioner's lines about the process. Called from the
/// tasks reading the process's pipes, so it should return quickly.
#[derive(Clone)]
pub struct KernelOutput(Arc<OutputFn>);

type OutputFn = dyn Fn(OutputSource, &str) + Send + Sync;

impl KernelOutput {
    pub fn new(f: impl Fn(OutputSource, &str) + Send + Sync + 'static) -> Self {
        KernelOutput(Arc::new(f))
    }

    pub fn line(&self, source: OutputSource, text: &str) {
        (self.0)(source, text)
    }
}

impl std::fmt::Debug for KernelOutput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("KernelOutput")
    }
}

#[derive(Debug, Clone, Default)]
pub struct LaunchOptions {
    pub cwd: Option<PathBuf>,
    pub env: Vec<(String, String)>,
    pub kernel_id: Option<String>,
    /// Discard the kernel process's own stdout and stderr (not its cell
    /// output, which travels over iopub). Otherwise both go to the host's
    /// stderr, so a host's stdout stays free for data.
    pub quiet: bool,
    /// Without `quiet`, start each line of that output with
    /// `[kernel <first 8 of kernel_id>] `, for a host running many kernels.
    pub prefix_output: bool,
    /// Also hand the process's stdout and stderr here, line by line,
    /// whether or not `quiet` discards them from the host's stderr, with
    /// lines about the process's start and exit. Provisioners without a
    /// process ignore it.
    pub output: Option<KernelOutput>,
    /// How long the launch waits for a kernel whose start finishes later
    /// to say how it went. A registered kernel's launch waits this long for
    /// the app's acknowledgement (see
    /// [`AppKernel::started`](crate::registered::AppKernel::started)), or a
    /// minute when unset. A provisioner that starts a process ignores it.
    pub startup_timeout: Option<Duration>,
}

#[async_trait]
pub trait Provisioner: Send + Sync {
    async fn launch(&self, spec: &Kernelspec, opts: LaunchOptions) -> Result<LaunchedKernel>;
}

// ----- subprocess --------------------------------------------------------

#[cfg(feature = "subprocess")]
/// Launches a kernel as a child process from its kernelspec.
#[derive(Debug, Clone)]
pub struct SubprocessProvisioner {
    pub runtime_dir: PathBuf,
    pub ip: String,
}

#[cfg(feature = "subprocess")]
impl Default for SubprocessProvisioner {
    fn default() -> Self {
        SubprocessProvisioner {
            runtime_dir: crate::kernelspec::jupyter_runtime_dir(),
            ip: "127.0.0.1".into(),
        }
    }
}

#[cfg(feature = "subprocess")]
/// How long a port handed out by [`allocate_ports`] is kept from being
/// handed out again: long enough for its kernel to bind it, including
/// cdp-kernel's retries.
const PORT_RESERVATION: std::time::Duration = std::time::Duration::from_secs(300);

#[cfg(feature = "subprocess")]
/// Ports [`allocate_ports`] handed out recently, with when. A port is free
/// again once its listener is dropped, so without this two kernels
/// started at once by this process can be given the same port before
/// either binds it. One then fails to bind: ipykernel exits before
/// answering, but cdp-kernel retries for a few seconds, answers
/// `kernel_info` meanwhile, and dies after the start has succeeded.
/// jupyter_client's `LocalPortCache` does the same job.
static RESERVED_PORTS: std::sync::Mutex<std::collections::BTreeMap<u16, std::time::Instant>> =
    std::sync::Mutex::new(std::collections::BTreeMap::new());

#[cfg(feature = "subprocess")]
/// Reserve `port` unless this process, or another of this user's
/// ganymede processes, handed it out recently.
fn reserve_port(port: u16) -> bool {
    let now = std::time::Instant::now();
    let mut reserved = RESERVED_PORTS.lock().unwrap();
    reserved.retain(|_, at| now.duration_since(*at) < PORT_RESERVATION);
    if reserved.contains_key(&port) {
        return false;
    }
    if shared_reservations().is_some_and(|dir| !reserve_port_in(&dir, port)) {
        return false;
    }
    reserved.insert(port, now);
    true
}

#[cfg(all(feature = "subprocess", test))]
/// Where this crate's unit tests reserve ports: nowhere unless a test
/// sets it, so test runs don't fill the user's real directory, which
/// running ganymede processes share.
static TEST_RESERVATIONS: std::sync::Mutex<Option<PathBuf>> = std::sync::Mutex::new(None);

#[cfg(all(feature = "subprocess", test))]
fn shared_reservations() -> Option<PathBuf> {
    TEST_RESERVATIONS.lock().unwrap().clone()
}

#[cfg(feature = "subprocess")]
/// The directory where this user's ganymede processes reserve ports, one
/// empty file per port, or `None` when it can't be made private. The
/// in-process map alone let two processes hand out the same port while
/// both kernels were starting: the second kernel to bind it waited five
/// seconds and died (#327). Stale files are removed the first time a
/// process uses the directory.
#[cfg(not(test))]
fn shared_reservations() -> Option<PathBuf> {
    static DIR: std::sync::OnceLock<Option<PathBuf>> = std::sync::OnceLock::new();
    DIR.get_or_init(|| {
        #[cfg(unix)]
        let name = format!("ganymede-ports-{}", uid());
        #[cfg(not(unix))]
        let name = "ganymede-ports".to_string();
        let dir = std::env::temp_dir().join(name);
        let made = private_dir(&dir).ok()?;
        if !made {
            sweep(&dir);
        }
        Some(dir)
    })
    .clone()
}

#[cfg(feature = "subprocess")]
/// Hold the directory's lock while checking and replacing or removing an
/// expired reservation, so two processes can't both take it over, or one
/// remove what another just renewed. Creating a fresh one needs no lock.
fn locked<T>(dir: &Path, f: impl FnOnce() -> T) -> Option<T> {
    let lock = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join("lock"))
        .ok()?;
    lock.lock().ok()?;
    Some(f())
}

#[cfg(feature = "subprocess")]
/// Remove expired reservations.
fn sweep(dir: &Path) {
    locked(dir, || {
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let port = entry
                .file_name()
                .to_str()
                .and_then(|n| n.parse::<u16>().ok());
            if port.is_some() && reservation_is_stale(&entry.path()) {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    });
}

#[cfg(feature = "subprocess")]
/// Make `dir` readable only by this user, or check that it already is and
/// that it is this user's own directory, not a symlink. True when this
/// call made it.
fn private_dir(dir: &Path) -> std::io::Result<bool> {
    #[cfg(unix)]
    let builder = {
        let mut b = std::fs::DirBuilder::new();
        std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
        b
    };
    #[cfg(not(unix))]
    let builder = std::fs::DirBuilder::new();
    match builder.create(dir) {
        Ok(()) => return Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e),
    }
    let meta = std::fs::symlink_metadata(dir)?;
    let not_ours = || std::io::Error::other("not this user's private directory");
    if !meta.is_dir() {
        return Err(not_ours());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != uid() || meta.mode() & 0o077 != 0 {
            return Err(not_ours());
        }
    }
    Ok(false)
}

#[cfg(all(feature = "subprocess", unix))]
fn uid() -> u32 {
    // SAFETY: getuid has no preconditions and cannot fail.
    unsafe { libc::getuid() }
}

#[cfg(feature = "subprocess")]
fn reservation_is_stale(file: &Path) -> bool {
    std::fs::metadata(file)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.elapsed().ok())
        .is_some_and(|age| age >= PORT_RESERVATION)
}

#[cfg(feature = "subprocess")]
/// Reserve `port` in `dir` unless a file there says another process
/// reserved it in the last five minutes. A directory that can't be
/// written doesn't block a port: the in-process map still applies.
fn reserve_port_in(dir: &Path, port: u16) -> bool {
    let file = dir.join(port.to_string());
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&file)
    {
        Ok(_) => true,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            // An expired reservation: take it over, renewing its time.
            locked(dir, || {
                reservation_is_stale(&file)
                    && std::fs::File::create(&file)
                        .and_then(|f| f.set_modified(std::time::SystemTime::now()))
                        .is_ok()
            })
            .unwrap_or(false)
        }
        Err(_) => true,
    }
}

#[cfg(all(feature = "subprocess", unix, not(target_os = "linux")))]
/// Serializes `TcpListener::bind` in [`allocate_ports`] against `cmd.spawn()`
/// in [`spawn_tied_to_host`] on platforms without atomic `SOCK_CLOEXEC` (macOS).
/// Without this, a concurrent `posix_spawn` between `socket()` and `fcntl(FD_CLOEXEC)`
/// duplicates the unbound socket into the child process, which shares the kernel
/// socket through `bind()`/`listen()` and keeps the port bound until the child exits.
pub(crate) static SPAWN_FD_LOCK: std::sync::RwLock<()> = std::sync::RwLock::new(());

#[cfg(feature = "subprocess")]
fn bind_cloexec_listener(
    addrs: &[std::net::IpAddr],
    port: u16,
) -> std::io::Result<std::net::TcpListener> {
    #[cfg(all(unix, not(target_os = "linux")))]
    let _guard = SPAWN_FD_LOCK.read().unwrap_or_else(|e| e.into_inner());
    let mut last_err = None;
    for &addr in addrs {
        match std::net::TcpListener::bind(std::net::SocketAddr::new(addr, port)) {
            Ok(l) => return Ok(l),
            Err(e) => last_err = Some(e),
        }
    }
    Err(last_err.unwrap_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "could not resolve to any address",
        )
    }))
}

#[cfg(feature = "subprocess")]
/// Five free TCP ports on `ip`, picked at random below the ephemeral port
/// ranges (Linux 32768-60999, macOS and Windows 49152-65535). Port 0 would
/// return an ephemeral port, which outgoing connections also take their
/// source ports from: while the kernel starts, a client reconnecting to
/// that port can be given it as its own source port and connect to
/// itself, and the kernel then fails to bind. No port is handed out twice
/// within five minutes, by this process or (through files in a private
/// temp directory) another of this user's ganymede processes, so kernels
/// started at once never share one. Still racy against other programs
/// binding the same port; `ipc` transport avoids this on POSIX.
pub async fn allocate_ports(ip: &str) -> Result<[u16; 5]> {
    const RANGE: std::ops::Range<u16> = 20000..32768;
    let addrs: Vec<std::net::IpAddr> = if let Ok(addr) = ip.parse() {
        vec![addr]
    } else {
        tokio::net::lookup_host((ip, 0))
            .await?
            .map(|sa| sa.ip())
            .collect()
    };
    if addrs.is_empty() {
        return Err(Error::Io(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "could not resolve to any address",
        )));
    }
    let mut listeners = Vec::new();
    let mut ports = [0u16; 5];
    let mut found = 0;
    for _ in 0..1000 {
        if found == ports.len() {
            break;
        }
        let span = u128::from(RANGE.end - RANGE.start);
        let port = RANGE.start + (uuid::Uuid::new_v4().as_u128() % span) as u16;
        if ports[..found].contains(&port) {
            continue;
        }
        if let Ok(l) = bind_cloexec_listener(&addrs, port) {
            if reserve_port(port) {
                ports[found] = port;
                listeners.push(l);
                found += 1;
            }
        }
    }
    // A crowded range: fall back to ports the OS picks. Holding each
    // listener keeps the OS from returning the same port twice here.
    while found < ports.len() {
        let l = bind_cloexec_listener(&addrs, 0)?;
        let port = l.local_addr()?.port();
        listeners.push(l);
        if reserve_port(port) {
            ports[found] = port;
            found += 1;
        }
    }
    drop(listeners);
    Ok(ports)
}

/// Writes `kernel-<kernel_id>.json` in `dir`, readable only by this user
/// from the moment it exists, as `jupyter_core`'s `secure_write` does: any
/// old file is removed, then the new one is created exclusively with mode
/// 0600, so a pre-planted file or symlink is never written through. A
/// `dir` this call creates is made 0700, like Jupyter's runtime dir.
pub fn write_connection_file(
    dir: &Path,
    kernel_id: &str,
    info: &ConnectionInfo,
) -> Result<PathBuf> {
    if !is_file_name_token(kernel_id) {
        return Err(Error::Io(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("kernel id {kernel_id:?} is not a valid file name"),
        )));
    }
    if !dir.exists() {
        std::fs::create_dir_all(dir)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
        }
    }
    let path = dir.join(format!("kernel-{kernel_id}.json"));
    let text = serde_json::to_string_pretty(info)?;
    match std::fs::remove_file(&path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
        _ => {}
    }
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    use std::io::Write;
    opts.open(&path)?.write_all(text.as_bytes())?;
    Ok(path)
}

/// Letters, digits, `-` and `_`: what a UUID or a session name needs, and
/// nothing that can leave the directory or hide the file.
fn is_file_name_token(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

#[cfg(feature = "subprocess")]
pub(crate) struct ChildProcess {
    pid: u32,
    exit: watch::Receiver<Option<Option<i32>>>,
    /// Set as soon as the process is reaped; `exit` is sent only after
    /// its output is logged.
    reaped: Arc<AtomicBool>,
    /// Duplicates of the pipes' read ends, which a handoff duplicates
    /// again: the readers own the originals. `None` when a pipe couldn't
    /// be duplicated: this process then can't be handed off.
    #[cfg(unix)]
    pipes: Option<KeptPipes>,
    /// The job holding the kernel and everything it starts. `None` if the
    /// job could not be set up; the kernel then runs without one.
    #[cfg(windows)]
    job: Option<Arc<job::Job>>,
}

#[cfg(feature = "subprocess")]
#[async_trait]
impl KernelProcess for ChildProcess {
    fn pid(&self) -> Option<u32> {
        Some(self.pid)
    }

    async fn interrupt(&self) -> Result<()> {
        #[cfg(unix)]
        {
            // The kernel is its own process group leader; signal the group so
            // children it spawned get it too.
            self.signal_group(libc::SIGINT)
        }
        #[cfg(not(unix))]
        {
            Err(Error::Unsupported("signal interrupt on this platform"))
        }
    }

    async fn terminate(&self) -> Result<()> {
        #[cfg(unix)]
        {
            match self.signal_group(libc::SIGTERM) {
                Err(Error::KernelDied) => Ok(()),
                other => other,
            }
        }
        #[cfg(not(unix))]
        {
            Err(Error::Unsupported("terminate on this platform"))
        }
    }

    async fn kill(&self) -> Result<()> {
        #[cfg(unix)]
        {
            match self.signal_group(libc::SIGKILL) {
                Err(Error::KernelDied) => Ok(()),
                other => other,
            }
        }
        #[cfg(windows)]
        {
            self.terminate_job()
        }
        #[cfg(not(any(unix, windows)))]
        {
            Err(Error::Unsupported("kill on this platform"))
        }
    }

    async fn wait(&self) -> Option<i32> {
        let mut rx = self.exit.clone();
        loop {
            if let Some(code) = *rx.borrow() {
                return code;
            }
            if rx.changed().await.is_err() {
                return None;
            }
        }
    }

    fn is_alive(&self) -> bool {
        self.exit.borrow().is_none()
    }

    #[cfg(unix)]
    fn hand_off(&self) -> Option<(crate::handoff::ProcessHandoff, Vec<OwnedFd>)> {
        use std::os::fd::AsRawFd;
        if self.reaped.load(Ordering::SeqCst) {
            return None;
        }
        let pipes = self.pipes.as_ref()?;
        let KeptPipes { stdout, stderr } = KeptPipes::keep(
            pipes.stdout.as_ref().map(|fd| fd.as_fd()),
            pipes.stderr.as_ref().map(|fd| fd.as_fd()),
        )?;
        let handoff = crate::handoff::ProcessHandoff {
            pid: self.pid,
            stdout: stdout.as_ref().map(|fd| fd.as_raw_fd()),
            stderr: stderr.as_ref().map(|fd| fd.as_raw_fd()),
        };
        Some((handoff, stdout.into_iter().chain(stderr).collect()))
    }

    fn kill_now(&self) {
        #[cfg(unix)]
        let _ = self.signal_group(libc::SIGKILL);
        #[cfg(windows)]
        let _ = self.terminate_job();
    }
}

#[cfg(all(feature = "subprocess", windows))]
impl ChildProcess {
    /// Kill the kernel and every process in its job, the counterpart of
    /// SIGKILL to the process group. Without a job, only `Unsupported`.
    fn terminate_job(&self) -> Result<()> {
        if self.reaped.load(Ordering::SeqCst) {
            return Ok(());
        }
        match &self.job {
            Some(job) => Ok(job.terminate()?),
            None => Err(Error::Unsupported("kill without a job object")),
        }
    }
}

#[cfg(all(feature = "subprocess", unix))]
impl ChildProcess {
    /// Signal the kernel's process group, unless the kernel has already
    /// been reaped: its pid, and so the group id, may then belong to an
    /// unrelated process. `Err(KernelDied)` in that case. A narrow race
    /// remains between this check and the signal; the waiter task reaps
    /// as soon as the child exits.
    fn signal_group(&self, sig: libc::c_int) -> Result<()> {
        if self.reaped.load(Ordering::SeqCst) {
            return Err(Error::KernelDied);
        }
        let rc = unsafe { libc::kill(-(self.pid as i32), sig) };
        if rc != 0 {
            let e = std::io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::ESRCH) {
                return Err(Error::KernelDied);
            }
            return Err(e.into());
        }
        Ok(())
    }
}

/// The error for a kernel program that failed to spawn. `NotFound` can
/// mean a missing working directory, a missing program, or a program whose
/// `#!` interpreter or loader is missing; each gets its own text, naming
/// the kernelspec, its `kernel.json` and the fix. The kind stays as it
/// was, so callers that match on it still work.
#[cfg(feature = "subprocess")]
fn spawn_error(
    spec: &Kernelspec,
    program: &str,
    cwd: Option<&Path>,
    e: std::io::Error,
) -> std::io::Error {
    let kind = e.kind();
    if kind != std::io::ErrorKind::NotFound {
        return std::io::Error::new(kind, format!("spawning {program:?}: {e}"));
    }
    let origin = if spec.resource_dir.as_os_str().is_empty() {
        String::new()
    } else {
        format!(" ({})", spec.resource_dir.join("kernel.json").display())
    };
    let name = &spec.name;
    if let Some(cwd) = cwd.filter(|c| !c.is_dir()) {
        return std::io::Error::new(
            kind,
            format!(
                "starting kernelspec {name}{origin}: its working directory {} doesn't exist",
                cwd.display()
            ),
        );
    }
    let what = if program.contains(['/', std::path::MAIN_SEPARATOR]) {
        // A relative path resolves against the kernel's working directory.
        let path = match cwd {
            Some(cwd) => cwd.join(program),
            None => PathBuf::from(program),
        };
        if path.exists() {
            format!("{program}, which exists but its interpreter (#! line) or loader is missing")
        } else {
            format!("{program}, which doesn't exist")
        }
    } else {
        format!("`{program}`, which isn't on PATH")
    };
    std::io::Error::new(
        kind,
        format!("kernelspec {name}{origin} runs {what}; reinstall the kernel or fix argv in kernel.json"),
    )
}

#[cfg(feature = "subprocess")]
#[async_trait]
impl Provisioner for SubprocessProvisioner {
    async fn launch(&self, spec: &Kernelspec, opts: LaunchOptions) -> Result<LaunchedKernel> {
        let kernel_id = opts
            .kernel_id
            .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        let ports = allocate_ports(&self.ip).await?;
        let mut info = ConnectionInfo::new_tcp(&self.ip, ports);
        info.kernel_name = Some(spec.name.clone());
        let connection_file = write_connection_file(&self.runtime_dir, &kernel_id, &info)?;

        let argv = spec.command(&connection_file);
        let mut cmd = tokio::process::Command::new(&argv[0]);
        cmd.args(&argv[1..]);
        // The kernel inherits the host's environment, then the kernelspec's
        // `env`, then per-launch overrides. `$NAME` in a kernelspec value
        // expands over the host's environment and the per-launch one, as
        // jupyter_client does.
        let lookup = |name: &str| {
            opts.env
                .iter()
                .rev()
                .find(|(k, _)| k == name)
                .map(|(_, v)| v.clone())
                .or_else(|| std::env::var(name).ok())
        };
        for (k, v) in &spec.env {
            cmd.env(k, expand_env(v, lookup));
        }
        // A server sets it to the notebook's path for a session's kernel,
        // as jupyter_server does; the kernel id otherwise.
        cmd.env("JPY_SESSION_NAME", &kernel_id);
        for (k, v) in &opts.env {
            cmd.env(k, v);
        }
        cmd.env("JPY_PARENT_PID", std::process::id().to_string());
        if let Some(cwd) = &opts.cwd {
            cmd.current_dir(cwd);
        }
        cmd.stdin(std::process::Stdio::null());
        let output = opts.output.clone();
        if output.is_some() {
            cmd.stdout(std::process::Stdio::piped());
            cmd.stderr(std::process::Stdio::piped());
        } else if opts.quiet {
            cmd.stdout(std::process::Stdio::null());
            cmd.stderr(std::process::Stdio::null());
        } else if opts.prefix_output {
            cmd.stdout(std::process::Stdio::piped());
            cmd.stderr(std::process::Stdio::piped());
        } else {
            cmd.stdout(std::io::stderr());
        }
        #[cfg(unix)]
        cmd.process_group(0);
        // Started suspended, so it can't start a child before it is in
        // its job; resumed below.
        #[cfg(windows)]
        cmd.creation_flags(job::CREATE_SUSPENDED);
        cmd.kill_on_drop(false);

        let mut child = spawn_tied_to_host(cmd).await.map_err(|e| {
            let _ = std::fs::remove_file(&connection_file);
            Error::Io(spawn_error(spec, &argv[0], opts.cwd.as_deref(), e))
        })?;
        let pid = child.id().ok_or(Error::KernelDied)?;
        #[cfg(windows)]
        let job = match job::adopt(&child) {
            Ok(job) => job,
            Err(e) => {
                let _ = child.start_kill();
                let _ = std::fs::remove_file(&connection_file);
                return Err(Error::Io(std::io::Error::new(
                    e.kind(),
                    format!("resuming {:?}: {e}", argv[0]),
                )));
            }
        };
        tracing::info!(kernel = %spec.name, kernel_id, pid, "launched kernel");
        if let Some(o) = &output {
            o.line(
                OutputSource::Host,
                &format!("started process {pid}: {}", argv.join(" ")),
            );
        }
        #[cfg(unix)]
        let pipes = KeptPipes::keep(
            child.stdout.as_ref().map(|p| p.as_fd()),
            child.stderr.as_ref().map(|p| p.as_fd()),
        );
        let readers = Readers::start(
            child.stdout.take().map(|p| Box::pin(p) as Pipe),
            child.stderr.take().map(|p| Box::pin(p) as Pipe),
            &kernel_id,
            opts.prefix_output,
            opts.quiet,
            output,
        );

        let (exit_tx, exit_rx) = watch::channel(None);
        let reaped = Arc::new(AtomicBool::new(false));
        let reaped_tx = reaped.clone();
        #[cfg(windows)]
        let leftovers = job.clone();
        tokio::spawn(async move {
            let status = child.wait().await.ok();
            // Before anything else, so `signal_group` stops at once even
            // while the pipes drain below.
            reaped_tx.store(true, Ordering::SeqCst);
            // The same as for the process group, for what is left in its job.
            #[cfg(windows)]
            if let Some(job) = leftovers {
                let _ = job.terminate();
            }
            after_reap(pid, status, readers, exit_tx).await;
        });

        Ok(LaunchedKernel {
            connection: Some(info),
            connection_file: Some(connection_file),
            process: Arc::new(ChildProcess {
                pid,
                exit: exit_rx,
                reaped,
                #[cfg(unix)]
                pipes,
                #[cfg(windows)]
                job,
            }),
            interrupt_mode: spec.interrupt_mode,
        })
    }
}

#[cfg(feature = "subprocess")]
pub(crate) type Pipe = std::pin::Pin<Box<dyn tokio::io::AsyncRead + Send>>;

/// The duplicates of a kernel's pipes [`ChildProcess`] holds.
#[cfg(all(feature = "subprocess", unix))]
pub(crate) struct KeptPipes {
    pub(crate) stdout: Option<OwnedFd>,
    pub(crate) stderr: Option<OwnedFd>,
}

#[cfg(all(feature = "subprocess", unix))]
impl KeptPipes {
    /// Duplicates, close-on-exec, of the pipes that exist, or `None` when
    /// one can't be duplicated.
    pub(crate) fn keep(
        stdout: Option<BorrowedFd<'_>>,
        stderr: Option<BorrowedFd<'_>>,
    ) -> Option<KeptPipes> {
        let dup = |fd: Option<BorrowedFd<'_>>| fd.map(|fd| fd.try_clone_to_owned()).transpose();
        match (dup(stdout), dup(stderr)) {
            (Ok(stdout), Ok(stderr)) => Some(KeptPipes { stdout, stderr }),
            (Err(e), _) | (_, Err(e)) => {
                tracing::warn!("the kernel can't be kept across a restart of the host: {e}");
                None
            }
        }
    }
}

/// The tasks reading a kernel's pipes.
#[cfg(feature = "subprocess")]
pub(crate) struct Readers {
    tasks: Vec<tokio::task::JoinHandle<()>>,
    /// Set once the exit has been logged: later output, from something
    /// the kernel started outside its group that still holds a pipe,
    /// stays out of the log (and out of the next process's lines), but
    /// is still read, so its writer gets no SIGPIPE.
    cut: Arc<AtomicBool>,
    output: Option<KernelOutput>,
}

#[cfg(feature = "subprocess")]
impl Readers {
    /// Read `stdout` and `stderr` line by line: to `output`, and unless
    /// `quiet` to the host's stderr as they would go without it.
    pub(crate) fn start(
        stdout: Option<Pipe>,
        stderr: Option<Pipe>,
        kernel_id: &str,
        prefix_output: bool,
        quiet: bool,
        output: Option<KernelOutput>,
    ) -> Readers {
        let prefix = if prefix_output {
            format!("[kernel {}] ", kernel_id.get(..8).unwrap_or(kernel_id))
        } else {
            String::new()
        };
        let echo = !quiet;
        let cut = Arc::new(AtomicBool::new(false));
        let mut tasks = Vec::new();
        for (pipe, source) in [
            (stdout, OutputSource::Stdout),
            (stderr, OutputSource::Stderr),
        ] {
            let Some(pipe) = pipe else { continue };
            let output = output.clone();
            let cut = cut.clone();
            tasks.push(tokio::spawn(prefix_lines(
                pipe,
                prefix.clone(),
                move |line, text| {
                    if let Some(o) = &output {
                        if !cut.load(Ordering::SeqCst) {
                            o.line(source, &String::from_utf8_lossy(text));
                        }
                    }
                    if echo {
                        write_stderr(line);
                    }
                },
            )));
        }
        Readers { tasks, cut, output }
    }
}

/// What follows a kernel's reap, whoever waited for it: kill what is left
/// in its process group, log what it wrote and how it ended, then report
/// the exit.
#[cfg(feature = "subprocess")]
pub(crate) async fn after_reap(
    pid: u32,
    status: Option<std::process::ExitStatus>,
    readers: Readers,
    exit_tx: watch::Sender<Option<Option<i32>>>,
) {
    let code = status.and_then(|s| s.code());
    tracing::info!(pid, ?code, "kernel exited");
    // Whatever the kernel left in its process group (a background job, a
    // worker it forgot) goes with it, as `jupyter_client`'s `killpg` does
    // on shutdown.
    #[cfg(unix)]
    kill_group(pid);
    if let Some(o) = readers.output {
        // What the kernel wrote before it exited goes first, and the exit
        // line before anyone hears of the exit (a restart writes its own
        // lines). The pipes close with the process group, unless something
        // it started outside the group still holds them: after a second in
        // all, its output is left out of the log (the readers run on to
        // EOF).
        let deadline = tokio::time::Instant::now() + PIPE_DRAIN;
        for r in readers.tasks {
            let _ = tokio::time::timeout_at(deadline, r).await;
        }
        readers.cut.store(true, Ordering::SeqCst);
        o.line(OutputSource::Host, &describe_exit(status));
    }
    let _ = exit_tx.send(Some(code));
}

/// SIGKILL the process group a reaped kernel led. Safe so soon after the
/// reap: a group id is not reused as a pid while the group has members,
/// and with none left this finds nothing.
#[cfg(all(feature = "subprocess", unix))]
pub(crate) fn kill_group(pid: u32) {
    // SAFETY: `kill` takes no pointers. The caller owns the group: `pid`
    // is above 1, so this signals one group, never every process.
    unsafe {
        libc::kill(-(pid as i32), libc::SIGKILL);
    }
}

#[cfg(all(feature = "subprocess", unix))]
impl ChildProcess {
    pub(crate) fn adopted(
        pid: u32,
        exit: watch::Receiver<Option<Option<i32>>>,
        reaped: Arc<AtomicBool>,
        pipes: Option<KeptPipes>,
    ) -> ChildProcess {
        ChildProcess {
            pid,
            exit,
            reaped,
            pipes,
        }
    }
}

/// How long a kernel's exit waits for its pipes to drain, with `output`.
#[cfg(feature = "subprocess")]
const PIPE_DRAIN: std::time::Duration = std::time::Duration::from_secs(1);

/// Longest line [`prefix_lines`] holds; a longer one is passed on in
/// pieces of this size, so a stream with no newlines (a `\r` progress
/// bar, binary on stderr) can't grow the buffer without bound.
#[cfg(feature = "subprocess")]
const MAX_LINE: usize = 64 * 1024;

/// Pass `r` to `out` line by line: each line after `prefix` and ending in
/// a newline, and the line's own text, without prefix or line ending. The
/// launcher's `out` writes one line at a time to stderr.
#[cfg(feature = "subprocess")]
async fn prefix_lines(
    r: impl tokio::io::AsyncRead + Unpin,
    prefix: String,
    mut out: impl FnMut(&[u8], &[u8]),
) {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt};
    let mut r = tokio::io::BufReader::new(r);
    let mut line = prefix.into_bytes();
    let start = line.len();
    loop {
        line.truncate(start);
        let mut limited = (&mut r).take(MAX_LINE as u64);
        match limited.read_until(b'\n', &mut line).await {
            Ok(0) | Err(_) => return,
            Ok(_) => {
                if !line.ends_with(b"\n") {
                    line.push(b'\n');
                }
                let mut end = line.len() - 1;
                if line[start..end].ends_with(b"\r") {
                    end -= 1;
                }
                out(&line, &line[start..end]);
            }
        }
    }
}

/// `value` with `$NAME` and `${NAME}` replaced by `lookup(NAME)`, as
/// Python's `string.Template.safe_substitute`, which jupyter_client runs
/// on kernelspec `env` values: `$$` is `$`, and a name `lookup` doesn't
/// know, or a `$` not followed by a name, stays as it is. A name is an
/// ASCII letter or `_`, then letters, digits, or `_`.
#[cfg(feature = "subprocess")]
fn expand_env(value: &str, lookup: impl Fn(&str) -> Option<String>) -> String {
    fn name_len(s: &str) -> usize {
        let b = s.as_bytes();
        if b.first()
            .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
        {
            b.iter()
                .take_while(|c| c.is_ascii_alphanumeric() || **c == b'_')
                .count()
        } else {
            0
        }
    }
    let mut out = String::with_capacity(value.len());
    let mut rest = value;
    while let Some(i) = rest.find('$') {
        out.push_str(&rest[..i]);
        let after = &rest[i + 1..];
        if let Some(tail) = after.strip_prefix('$') {
            out.push('$');
            rest = tail;
            continue;
        }
        let (name, consumed) = match after.strip_prefix('{') {
            Some(braced) => {
                let n = name_len(braced);
                if n > 0 && braced[n..].starts_with('}') {
                    (&braced[..n], n + 2)
                } else {
                    ("", 0)
                }
            }
            None => {
                let n = name_len(after);
                (&after[..n], n)
            }
        };
        match (consumed > 0).then(|| lookup(name)).flatten() {
            Some(v) => out.push_str(&v),
            None => out.push_str(&rest[i..i + 1 + consumed]),
        }
        rest = &after[consumed..];
    }
    out.push_str(rest);
    out
}

/// "exited with code 1", or how else the process ended.
#[cfg(feature = "subprocess")]
fn describe_exit(status: Option<std::process::ExitStatus>) -> String {
    let Some(status) = status else {
        return "exited; its status could not be read".into();
    };
    if let Some(code) = status.code() {
        return format!("exited with code {code}");
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return format!("killed by signal {signal}");
        }
    }
    format!("exited: {status}")
}

#[cfg(feature = "subprocess")]
fn write_stderr(line: &[u8]) {
    use std::io::Write;
    let _ = std::io::stderr().lock().write_all(line);
}

/// Spawn the kernel so it dies with the host, where the OS allows it.
///
/// On Linux the child asks for `SIGKILL` when its parent goes
/// (`PR_SET_PDEATHSIG`), so a host killed with SIGKILL, or one that
/// panics past its cleanup, does not orphan its kernels. Linux sends that
/// signal when the *thread* that forked the child exits, not the process,
/// and a tokio worker or blocking-pool thread can retire while the kernel
/// should live. So every kernel is forked from one dedicated thread that
/// lives as long as the process. Elsewhere this is a plain spawn: kernels
/// that honour `JPY_PARENT_PID` (ipykernel does) still exit on their own.
#[cfg(feature = "subprocess")]
async fn spawn_tied_to_host(
    #[allow(unused_mut)] mut cmd: tokio::process::Command,
) -> std::io::Result<tokio::process::Child> {
    #[cfg(target_os = "linux")]
    {
        let parent = std::process::id();
        // SAFETY: `prctl`, `getppid` and `raise` are async-signal-safe and
        // the closure allocates nothing.
        unsafe {
            cmd.pre_exec(move || {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                // The host died between fork and prctl: no signal will come.
                if libc::getppid() as u32 != parent {
                    libc::raise(libc::SIGKILL);
                }
                Ok(())
            });
        }
        spawner::spawn(cmd).await
    }
    #[cfg(not(target_os = "linux"))]
    {
        #[cfg(unix)]
        let _guard = SPAWN_FD_LOCK.write().unwrap_or_else(|e| e.into_inner());
        cmd.spawn()
    }
}

/// Windows job objects: the counterpart of the Unix process group. A
/// kernel runs in its own job, so killing the job kills every process the
/// kernel started, and the job is set to kill them all when its last
/// handle closes, which happens at the latest when the host exits.
///
/// Public so other process launchers in the host (language servers)
/// share it: start the process with [`job::CREATE_SUSPENDED`], then
/// [`job::adopt`] it.
#[cfg(all(feature = "subprocess", windows))]
pub mod job {
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::sync::Arc;
    use windows_sys::Win32::Foundation::{HANDLE, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32,
    };
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
        SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    use windows_sys::Win32::System::Threading::{OpenThread, ResumeThread, THREAD_SUSPEND_RESUME};

    /// The creation flag [`adopt`] expects the process to be started with,
    /// so it can't start a child before it is in its job.
    pub const CREATE_SUSPENDED: u32 = windows_sys::Win32::System::Threading::CREATE_SUSPENDED;

    /// A job object; every process in it dies when it is terminated or
    /// when its last handle closes.
    pub struct Job(OwnedHandle);

    impl Job {
        /// A job whose processes all die when its last handle closes.
        fn new() -> io::Result<Job> {
            // SAFETY: null attributes and name are allowed; the handle is
            // checked before it is owned.
            let h = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
            if h.is_null() {
                return Err(io::Error::last_os_error());
            }
            let job = Job(unsafe { OwnedHandle::from_raw_handle(h) });
            // SAFETY: an all-zero struct is a valid "no limits" value.
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            // SAFETY: `info` is the struct this information class takes,
            // with its size.
            let ok = unsafe {
                SetInformationJobObject(
                    job.raw(),
                    JobObjectExtendedLimitInformation,
                    &info as *const _ as *const core::ffi::c_void,
                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                )
            };
            if ok == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(job)
        }

        fn raw(&self) -> HANDLE {
            self.0.as_raw_handle() as HANDLE
        }

        fn assign(&self, process: HANDLE) -> io::Result<()> {
            // SAFETY: both handles are open for the duration of the call.
            if unsafe { AssignProcessToJobObject(self.raw(), process) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        /// Kill every process in the job.
        pub fn terminate(&self) -> io::Result<()> {
            // SAFETY: the job handle is open.
            if unsafe { TerminateJobObject(self.raw(), 1) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }
    }

    /// Put a process started with [`CREATE_SUSPENDED`] in a new job, then
    /// resume it. It is resumed even when the job can't be set up (the
    /// host may itself be in a job that forbids it), so it runs either
    /// way; it then just isn't killed with its children, and this returns
    /// `Ok(None)`. An error means the process could not be resumed and
    /// stays suspended: the caller should kill it.
    pub fn adopt(child: &tokio::process::Child) -> io::Result<Option<Arc<Job>>> {
        let pid = child
            .id()
            .ok_or_else(|| io::Error::other("the process has already exited"))?;
        let job = child
            .raw_handle()
            .ok_or_else(|| io::Error::other("no process handle"))
            .and_then(|process| {
                let job = Job::new()?;
                job.assign(process as HANDLE)?;
                Ok(job)
            });
        resume(pid)?;
        match job {
            Ok(job) => Ok(Some(Arc::new(job))),
            Err(e) => {
                tracing::warn!(pid, "process runs without a job object: {e}");
                Ok(None)
            }
        }
    }

    /// Resume the threads of a process started suspended: its main
    /// thread, the only one it has. `std` doesn't hand out the thread
    /// handle, so find it in a snapshot of the system's threads.
    fn resume(pid: u32) -> io::Result<()> {
        // SAFETY: plain call; the handle is checked before it is owned.
        let snap = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) };
        if snap == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let snap = unsafe { OwnedHandle::from_raw_handle(snap) };
        let snap = snap.as_raw_handle() as HANDLE;
        // SAFETY: zeroed is valid; `dwSize` must be set before the call.
        let mut entry: THREADENTRY32 = unsafe { std::mem::zeroed() };
        entry.dwSize = std::mem::size_of::<THREADENTRY32>() as u32;
        let mut resumed = 0;
        // SAFETY: `entry` is a valid THREADENTRY32 with its size set.
        let mut more = unsafe { Thread32First(snap, &mut entry) } != 0;
        while more {
            if entry.th32OwnerProcessID == pid {
                // SAFETY: the thread handle is checked, used once, and
                // closed by `OwnedHandle`.
                let t = unsafe { OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID) };
                if !t.is_null() {
                    let t = unsafe { OwnedHandle::from_raw_handle(t) };
                    if unsafe { ResumeThread(t.as_raw_handle() as HANDLE) } != u32::MAX {
                        resumed += 1;
                    }
                }
            }
            more = unsafe { Thread32Next(snap, &mut entry) } != 0;
        }
        if resumed == 0 {
            return Err(io::Error::other(
                "no thread of the process could be resumed",
            ));
        }
        Ok(())
    }
}

#[cfg(all(feature = "subprocess", target_os = "linux"))]
pub(crate) mod spawner {
    use std::os::fd::OwnedFd;
    use std::sync::mpsc;
    use std::sync::OnceLock;
    use tokio::sync::oneshot;

    enum Job {
        Spawn(
            Box<tokio::process::Command>,
            tokio::runtime::Handle,
            oneshot::Sender<std::io::Result<tokio::process::Child>>,
        ),
        /// `exec` on this thread, keeping these fds; answers only on
        /// failure.
        Exec(
            Box<std::process::Command>,
            Vec<OwnedFd>,
            oneshot::Sender<std::io::Error>,
        ),
        /// The borrowed thread is wanted back.
        Return,
    }

    /// The spawner thread's queue. The sender lives in a static, so the
    /// thread's `recv` loop ends only when [`run_here`] is done with it.
    static JOBS: OnceLock<mpsc::Sender<Job>> = OnceLock::new();

    fn jobs() -> &'static mpsc::Sender<Job> {
        JOBS.get_or_init(|| {
            let (tx, rx) = mpsc::channel::<Job>();
            std::thread::Builder::new()
                .name("ganymede-kernel-spawner".into())
                .spawn(move || serve(rx))
                .expect("spawning the kernel spawner thread");
            tx
        })
    }

    fn serve(rx: mpsc::Receiver<Job>) {
        for job in rx {
            match job {
                Job::Spawn(mut cmd, handle, reply) => {
                    // The child's exit is watched by the caller's
                    // runtime, so register it there.
                    let _guard = handle.enter();
                    let _ = reply.send(cmd.spawn());
                }
                Job::Exec(cmd, pipes, reply) => {
                    let _ = reply.send(exec_checked(*cmd, pipes));
                }
                Job::Return => return,
            }
        }
    }

    /// `exec`, unless it would kill an adopted kernel: those are children
    /// of the main thread, which an exec from any other thread ends.
    fn exec_checked(cmd: std::process::Command, pipes: Vec<OwnedFd>) -> std::io::Error {
        // SAFETY: `gettid` has no preconditions and takes no arguments.
        let thread = unsafe { libc::syscall(libc::SYS_gettid) };
        if crate::handoff::has_adopted() && thread != libc::c_long::from(std::process::id() as i32)
        {
            return std::io::Error::other(
                "exec would kill the adopted kernels: the host must run under \
                 handoff::host_kernels_on_this_thread, called from main",
            );
        }
        crate::handoff::exec_here(cmd, pipes)
    }

    /// Make the calling thread the spawner while `f` runs on another.
    pub(crate) fn run_here<T: Send>(f: impl FnOnce() -> T + Send) -> std::io::Result<T> {
        let (tx, rx) = mpsc::channel::<Job>();
        JOBS.set(tx)
            .map_err(|_| std::io::Error::other("the kernel spawner thread is already running"))?;
        struct Return;
        impl Drop for Return {
            fn drop(&mut self) {
                if let Some(jobs) = JOBS.get() {
                    let _ = jobs.send(Job::Return);
                }
            }
        }
        std::thread::scope(|scope| {
            // As large as a main thread's stack usually is, since `f` is
            // what would have run on it.
            let host = std::thread::Builder::new()
                .name("ganymede-host".into())
                .stack_size(8 * 1024 * 1024)
                .spawn_scoped(scope, move || {
                    let _done = Return;
                    f()
                })?;
            serve(rx);
            Ok(host
                .join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic)))
        })
    }

    fn gone() -> std::io::Error {
        std::io::Error::other("kernel spawner thread is gone")
    }

    pub(super) async fn spawn(
        cmd: tokio::process::Command,
    ) -> std::io::Result<tokio::process::Child> {
        let (tx, rx) = oneshot::channel();
        jobs()
            .send(Job::Spawn(
                Box::new(cmd),
                tokio::runtime::Handle::current(),
                tx,
            ))
            .map_err(|_| gone())?;
        rx.await.map_err(|_| gone())?
    }

    pub(crate) async fn exec(cmd: std::process::Command, pipes: Vec<OwnedFd>) -> std::io::Error {
        let (tx, rx) = oneshot::channel();
        if jobs().send(Job::Exec(Box::new(cmd), pipes, tx)).is_err() {
            return gone();
        }
        rx.await.unwrap_or_else(|_| gone())
    }
}

// ----- attach --------------------------------------------------------------

/// A kernel someone else started. No process handle, so interrupts go
/// over the control channel and `wait` never resolves.
struct NoProcess {
    alive: watch::Receiver<bool>,
    /// Held so `alive` never reports closed; `wait` pends forever.
    _keep: watch::Sender<bool>,
}

#[async_trait]
impl KernelProcess for NoProcess {
    fn pid(&self) -> Option<u32> {
        None
    }
    async fn interrupt(&self) -> Result<()> {
        Err(Error::Unsupported(
            "no process handle; use interrupt_mode=message",
        ))
    }
    async fn kill(&self) -> Result<()> {
        Err(Error::Unsupported("no process handle"))
    }
    async fn wait(&self) -> Option<i32> {
        let mut rx = self.alive.clone();
        while *rx.borrow() {
            if rx.changed().await.is_err() {
                break;
            }
        }
        None
    }
    fn is_alive(&self) -> bool {
        *self.alive.borrow()
    }
}

/// Use an already running kernel from its connection info.
pub fn attach(connection: ConnectionInfo) -> LaunchedKernel {
    let mut launched = in_process();
    launched.connection = Some(connection);
    launched
}

/// A kernel with no process and no sockets, such as one an app runs on
/// its own thread: what an in-process [`Provisioner`] returns. Its
/// [`TransportFactory`](crate::TransportFactory) supplies the transport,
/// and interrupts go over the control channel.
pub fn in_process() -> LaunchedKernel {
    let (tx, rx) = watch::channel(true);
    let process = NoProcess {
        alive: rx,
        _keep: tx,
    };
    LaunchedKernel {
        connection: None,
        connection_file: None,
        process: Arc::new(process),
        interrupt_mode: InterruptMode::Message,
    }
}

/// Resolve a `--existing` argument as `jupyter_client.find_connection_file`
/// does, minus its globbing: a path that exists is used as given; a bare
/// file name is looked up in `runtime_dir`, as `<name>` and then as
/// `kernel-<name>.json`; an empty path means the most recently modified
/// `kernel-*.json` there.
pub fn find_connection_file(name: &Path, runtime_dir: &Path) -> Result<PathBuf> {
    let not_found =
        |what: String| Error::Io(std::io::Error::new(std::io::ErrorKind::NotFound, what));
    if name.as_os_str().is_empty() {
        let newest = std::fs::read_dir(runtime_dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| {
                let n = e.file_name();
                let n = n.to_string_lossy();
                n.starts_with("kernel-") && n.ends_with(".json")
            })
            .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
            .max();
        return newest.map(|(_, p)| p).ok_or_else(|| {
            not_found(format!(
                "no kernel-*.json connection file in {}",
                runtime_dir.display()
            ))
        });
    }
    if name.exists() {
        return Ok(name.to_path_buf());
    }
    let bare = name.components().count() == 1 && name.file_name().is_some();
    if bare {
        let n = name.to_string_lossy();
        for candidate in [
            runtime_dir.join(name),
            runtime_dir.join(format!("kernel-{n}.json")),
        ] {
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
        return Err(not_found(format!(
            "no connection file {} here or in {}",
            name.display(),
            runtime_dir.display()
        )));
    }
    Err(not_found(format!("no connection file {}", name.display())))
}

/// Read a connection file written by this host or by `jupyter_client`.
pub fn read_connection_file(path: &Path) -> Result<ConnectionInfo> {
    Ok(serde_json::from_str(&std::fs::read_to_string(path)?)?)
}

#[cfg(all(test, feature = "subprocess"))]
mod tests {
    use super::*;

    #[test]
    fn env_values_expand_as_safe_substitute() {
        let lookup = |n: &str| match n {
            "PATH" => Some("/usr/bin:/bin".to_string()),
            "A_1" => Some("x".to_string()),
            "EMPTY" => Some(String::new()),
            _ => None,
        };
        let cases = [
            ("/opt/x/bin:${PATH}", "/opt/x/bin:/usr/bin:/bin"),
            ("$PATH:/opt", "/usr/bin:/bin:/opt"),
            ("$A_1.$A_1y", "x.$A_1y"),
            ("${A_1}y", "xy"),
            ("[$EMPTY]", "[]"),
            ("$$PATH costs $$5", "$PATH costs $5"),
            ("$UNKNOWN ${UNKNOWN}", "$UNKNOWN ${UNKNOWN}"),
            ("$ $1 ${} ${A_1 ${1x} $", "$ $1 ${} ${A_1 ${1x} $"),
            ("ü$A_1ü", "üxü"),
            ("no dollars", "no dollars"),
        ];
        for (input, want) in cases {
            assert_eq!(expand_env(input, lookup), want, "{input}");
        }
    }

    #[tokio::test]
    async fn kernel_output_lines_get_the_prefix() {
        let (mut got, mut texts) = (Vec::new(), Vec::new());
        super::prefix_lines(&b"one\ntwo\r\n\nlast"[..], "[kernel ab] ".into(), |l, t| {
            got.push(String::from_utf8_lossy(l).into_owned());
            texts.push(String::from_utf8_lossy(t).into_owned());
        })
        .await;
        assert_eq!(
            got,
            [
                "[kernel ab] one\n",
                "[kernel ab] two\r\n",
                "[kernel ab] \n",
                "[kernel ab] last\n"
            ]
        );
        assert_eq!(texts, ["one", "two", "", "last"]);
    }

    /// A stream with no newline is passed on in pieces of `MAX_LINE`
    /// bytes, not held whole.
    #[tokio::test]
    async fn a_line_with_no_end_is_passed_on_in_pieces() {
        let long = vec![b'x'; MAX_LINE * 2 + 5];
        let mut sizes = Vec::new();
        super::prefix_lines(&long[..], String::new(), |_, t| sizes.push(t.len())).await;
        assert_eq!(sizes, [MAX_LINE, MAX_LINE, 5]);
    }

    /// With `output`, the process's stdout and stderr reach it line by
    /// line, between a line about its start and one about its exit, even
    /// when `quiet` keeps them off the host's stderr.
    #[cfg(unix)]
    #[tokio::test]
    async fn output_gets_the_process_lines_and_its_exit() {
        let dir = tempfile::tempdir().unwrap();
        let prov = SubprocessProvisioner {
            runtime_dir: dir.path().into(),
            ip: "127.0.0.1".into(),
        };
        let lines = Arc::new(std::sync::Mutex::new(Vec::new()));
        let got = lines.clone();
        let opts = LaunchOptions {
            quiet: true,
            output: Some(KernelOutput::new(move |source, text| {
                got.lock().unwrap().push((source, text.to_string()))
            })),
            ..Default::default()
        };
        let k = prov
            .launch(&sh_spec("echo out; echo err >&2; exit 3"), opts)
            .await
            .unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), k.process.wait())
            .await
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while lines.lock().unwrap().len() < 4 && std::time::Instant::now() < deadline {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let lines = lines.lock().unwrap().clone();
        assert_eq!(lines.len(), 4, "{lines:?}");
        assert_eq!(lines[0].0, OutputSource::Host);
        assert!(lines[0].1.starts_with("started process "), "{lines:?}");
        assert!(lines[1..3].contains(&(OutputSource::Stdout, "out".into())));
        assert!(lines[1..3].contains(&(OutputSource::Stderr, "err".into())));
        assert_eq!(lines[3], (OutputSource::Host, "exited with code 3".into()));
    }

    /// Output from something the kernel left outside its group, after the
    /// exit is logged, stays out of the log but is still read: its writer
    /// gets no SIGPIPE.
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn late_output_is_read_but_not_logged() {
        let dir = tempfile::tempdir().unwrap();
        let prov = SubprocessProvisioner {
            runtime_dir: dir.path().into(),
            ip: "127.0.0.1".into(),
        };
        let lines = Arc::new(std::sync::Mutex::new(Vec::new()));
        let got = lines.clone();
        let opts = LaunchOptions {
            quiet: true,
            output: Some(KernelOutput::new(move |_, text| {
                got.lock().unwrap().push(text.to_string())
            })),
            ..Default::default()
        };
        // The pause lets `setsid` leave the group before the group is
        // killed at the exit.
        let marker = dir.path().join("wrote");
        let script = format!(
            "setsid sh -c 'sleep 2; echo late; echo ok > {}' & sleep 0.5; exit 0",
            marker.display()
        );
        let k = prov.launch(&sh_spec(&script), opts).await.unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), k.process.wait())
            .await
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while !marker.exists() && std::time::Instant::now() < deadline {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        assert!(marker.exists(), "the late writer was cut off");
        let lines = lines.lock().unwrap().clone();
        assert_eq!(lines.last().unwrap(), "exited with code 0", "{lines:?}");
        assert!(!lines.contains(&"late".to_string()), "{lines:?}");
    }

    /// Kernels started at once must not share a port (#260): each port is
    /// free once `allocate_ports` returns, so only the reservation keeps
    /// the next call from picking it again.
    #[tokio::test]
    async fn concurrent_allocations_never_share_a_port() {
        let calls = (0..400).map(|_| tokio::spawn(allocate_ports("127.0.0.1")));
        let mut seen = std::collections::HashSet::new();
        for call in futures::future::join_all(calls).await {
            for port in call.unwrap().unwrap() {
                assert!(seen.insert(port), "port {port} handed out twice");
            }
        }
    }

    /// Another process's recent reservation keeps a port from being
    /// handed out again; an expired one doesn't (#327).
    #[test]
    fn reservations_are_shared_through_files() {
        let dir = tempfile::tempdir().unwrap();
        assert!(reserve_port_in(dir.path(), 20001), "a free port");
        assert!(
            !reserve_port_in(dir.path(), 20001),
            "reserved by another process"
        );
        assert!(reserve_port_in(dir.path(), 20002), "another port");
        let old = std::time::SystemTime::now() - PORT_RESERVATION;
        std::fs::File::options()
            .write(true)
            .open(dir.path().join("20001"))
            .unwrap()
            .set_modified(old)
            .unwrap();
        assert!(
            reserve_port_in(dir.path(), 20001),
            "the reservation expired"
        );
        assert!(
            !reserve_port_in(dir.path(), 20001),
            "taking it over renews it"
        );
    }

    /// `reserve_port` refuses a port another process reserved in the
    /// shared directory, and leaves a file of its own there (#327).
    #[test]
    fn reserve_port_consults_the_shared_directory() {
        let dir = tempfile::tempdir().unwrap();
        *TEST_RESERVATIONS.lock().unwrap() = Some(dir.path().into());
        // Ports no other test reserves: outside allocate_ports' range.
        std::fs::write(dir.path().join("40001"), "").unwrap();
        let theirs = reserve_port(40001);
        let mine = reserve_port(40002);
        *TEST_RESERVATIONS.lock().unwrap() = None;
        assert!(!theirs, "reserved by another process");
        assert!(mine, "a free port");
        assert!(dir.path().join("40002").exists());
    }

    /// The sweep removes expired reservations and nothing else.
    #[test]
    fn the_sweep_removes_only_expired_reservations() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["20001", "20002", "notes"] {
            std::fs::write(dir.path().join(name), "").unwrap();
        }
        let old = std::time::SystemTime::now() - PORT_RESERVATION;
        for name in ["20001", "notes"] {
            std::fs::File::options()
                .write(true)
                .open(dir.path().join(name))
                .unwrap()
                .set_modified(old)
                .unwrap();
        }
        sweep(dir.path());
        assert!(!dir.path().join("20001").exists(), "expired");
        assert!(dir.path().join("20002").exists(), "fresh");
        assert!(dir.path().join("notes").exists(), "not a port");
    }

    #[test]
    fn a_shared_directory_others_can_write_is_not_used() {
        let dir = tempfile::tempdir().unwrap();
        let ports = dir.path().join("ports");
        assert!(private_dir(&ports).unwrap(), "made");
        assert!(!private_dir(&ports).unwrap(), "already there");
        let file = dir.path().join("file");
        std::fs::write(&file, "").unwrap();
        assert!(private_dir(&file).is_err(), "not a directory");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&ports, std::fs::Permissions::from_mode(0o777)).unwrap();
            assert!(private_dir(&ports).is_err(), "writable by others");
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&ports, &link).unwrap();
            assert!(private_dir(&link).is_err(), "a symlink");
        }
    }

    #[tokio::test]
    async fn ports_are_distinct_and_connection_file_is_private() {
        let ports = allocate_ports("127.0.0.1").await.unwrap();
        let set: std::collections::HashSet<_> = ports.iter().collect();
        assert_eq!(set.len(), 5);
        assert!(
            ports.iter().all(|p| (20000..32768).contains(p)),
            "{ports:?}"
        );
        let dir = tempfile::tempdir().unwrap();
        let info = ConnectionInfo::new_tcp("127.0.0.1", ports);
        let path = write_connection_file(dir.path(), "abc", &info).unwrap();
        assert!(path.ends_with("kernel-abc.json"));
        let back = read_connection_file(&path).unwrap();
        assert_eq!(back, info);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }

    #[test]
    fn connection_file_is_created_private_and_replaces_an_old_one() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("runtime");
        let info = ConnectionInfo::new_tcp("127.0.0.1", [1, 2, 3, 4, 5]);
        let path = write_connection_file(&dir, "k1", &info).unwrap();
        // A restart writes the same name again.
        let mut again = info.clone();
        again.shell_port = 9;
        write_connection_file(&dir, "k1", &again).unwrap();
        assert_eq!(read_connection_file(&path).unwrap(), again);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(&dir), 0o700, "a runtime dir the host creates");
            assert_eq!(mode(&path), 0o600);

            // A planted symlink is replaced, not written through.
            let target = root.path().join("target");
            std::fs::write(&target, "untouched").unwrap();
            let planted = dir.join("kernel-k2.json");
            std::os::unix::fs::symlink(&target, &planted).unwrap();
            write_connection_file(&dir, "k2", &info).unwrap();
            assert_eq!(std::fs::read_to_string(&target).unwrap(), "untouched");
            assert!(!std::fs::symlink_metadata(&planted).unwrap().is_symlink());
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn reaped_kernel_is_not_signalled() {
        let dir = tempfile::tempdir().unwrap();
        let mut spec: Kernelspec =
            serde_json::from_str(r#"{"argv":["sleep","30"],"display_name":"","language":""}"#)
                .unwrap();
        spec.name = "sleep".into();
        let prov = SubprocessProvisioner {
            runtime_dir: dir.path().into(),
            ip: "127.0.0.1".into(),
        };
        let k = prov
            .launch(
                &spec,
                LaunchOptions {
                    quiet: true,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        assert!(k.process.is_alive());
        k.process.terminate().await.unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), k.process.wait())
            .await
            .unwrap();
        assert!(!k.process.is_alive());
        assert!(matches!(
            k.process.interrupt().await,
            Err(Error::KernelDied)
        ));
        k.process.terminate().await.unwrap();
        k.process.kill().await.unwrap();
    }

    async fn launch_missing(argv0: &str, resource_dir: &Path) -> Error {
        launch_failing(argv0, resource_dir, None).await
    }

    async fn launch_failing(argv0: &str, resource_dir: &Path, cwd: Option<PathBuf>) -> Error {
        let dir = tempfile::tempdir().unwrap();
        let mut spec: Kernelspec = serde_json::from_value(serde_json::json!({
            "argv": [argv0, "-f", "{connection_file}"],
            "display_name": "",
            "language": "",
        }))
        .unwrap();
        spec.name = "gone".into();
        spec.resource_dir = resource_dir.into();
        let prov = SubprocessProvisioner {
            runtime_dir: dir.path().into(),
            ip: "127.0.0.1".into(),
        };
        let opts = LaunchOptions {
            quiet: true,
            cwd,
            ..Default::default()
        };
        prov.launch(&spec, opts).await.err().unwrap()
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn missing_cwd_is_named_not_the_program() {
        let tmp = tempfile::tempdir().unwrap();
        let gone = tmp.path().join("moved-notebook-folder");
        let err = launch_failing("/bin/sh", &tmp.path().join("k"), Some(gone.clone())).await;
        let msg = err.to_string();
        assert!(
            msg.contains(&format!(
                "working directory {} doesn't exist",
                gone.display()
            )),
            "{msg}"
        );
        assert!(!msg.contains("reinstall"), "{msg}");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn missing_interpreter_says_program_exists() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let launcher = tmp.path().join("launcher");
        std::fs::write(&launcher, "#!/ganymede/no/such/interp\n").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o755)).unwrap();
        let err = launch_missing(launcher.to_str().unwrap(), &tmp.path().join("k")).await;
        let msg = err.to_string();
        assert!(
            msg.contains("which exists but its interpreter (#! line) or loader is missing"),
            "{msg}"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn relative_program_resolves_against_the_kernel_cwd() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let bin = tmp.path().join("bin");
        std::fs::create_dir(&bin).unwrap();
        let launcher = bin.join("launcher");
        std::fs::write(&launcher, "#!/ganymede/no/such/interp\n").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o755)).unwrap();
        let err = launch_failing(
            "./bin/launcher",
            &tmp.path().join("k"),
            Some(tmp.path().into()),
        )
        .await;
        let msg = err.to_string();
        assert!(
            msg.contains("runs ./bin/launcher, which exists but its interpreter"),
            "{msg}"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn other_spawn_errors_keep_spawning_text() {
        let tmp = tempfile::tempdir().unwrap();
        let prog = tmp.path().join("not-executable");
        std::fs::write(&prog, "").unwrap();
        let err = launch_missing(prog.to_str().unwrap(), &tmp.path().join("k")).await;
        let Error::Io(io) = &err else {
            panic!("expected Io, got {err:?}");
        };
        assert_eq!(io.kind(), std::io::ErrorKind::PermissionDenied);
        assert!(io.to_string().starts_with("spawning "), "{io}");
    }

    #[tokio::test]
    async fn missing_absolute_program_names_spec_and_path() {
        let tmp = tempfile::tempdir().unwrap();
        let program = tmp.path().join("no-such-dir").join("kernel-prog");
        let spec_dir = tmp.path().join("kernels").join("gone");
        let err = launch_missing(program.to_str().unwrap(), &spec_dir).await;
        let Error::Io(io) = &err else {
            panic!("expected Io, got {err:?}");
        };
        assert_eq!(io.kind(), std::io::ErrorKind::NotFound);
        let msg = io.to_string();
        assert!(msg.contains("kernelspec gone"), "{msg}");
        assert!(
            msg.contains(&spec_dir.join("kernel.json").display().to_string()),
            "{msg}"
        );
        assert!(
            msg.contains(&format!("runs {}, which doesn't exist", program.display())),
            "{msg}"
        );
        assert!(msg.contains("fix argv in kernel.json"), "{msg}");
    }

    #[tokio::test]
    async fn missing_bare_program_says_not_on_path() {
        let tmp = tempfile::tempdir().unwrap();
        let spec_dir = tmp.path().join("gone");
        let err = launch_missing("ganymede-no-such-program", &spec_dir).await;
        let Error::Io(io) = &err else {
            panic!("expected Io, got {err:?}");
        };
        assert_eq!(io.kind(), std::io::ErrorKind::NotFound);
        let msg = io.to_string();
        assert!(
            msg.contains("runs `ganymede-no-such-program`, which isn't on PATH"),
            "{msg}"
        );
        assert!(msg.contains("kernel.json"), "{msg}");
    }

    #[tokio::test]
    async fn missing_program_without_resource_dir_omits_path() {
        let err = launch_missing("ganymede-no-such-program", Path::new("")).await;
        let msg = err.to_string();
        assert!(msg.contains("kernelspec gone runs `"), "{msg}");
        assert!(!msg.contains("kernel.json)"), "{msg}");
    }

    #[cfg(unix)]
    fn sh_spec(script: &str) -> Kernelspec {
        let mut spec: Kernelspec = serde_json::from_value(serde_json::json!({
            "argv": ["sh", "-c", script],
            "display_name": "",
            "language": "",
        }))
        .unwrap();
        spec.name = "sh".into();
        spec
    }

    #[cfg(unix)]
    async fn launch_sh(runtime_dir: &Path, script: &str) -> LaunchedKernel {
        let prov = SubprocessProvisioner {
            runtime_dir: runtime_dir.into(),
            ip: "127.0.0.1".into(),
        };
        let opts = LaunchOptions {
            quiet: true,
            ..Default::default()
        };
        prov.launch(&sh_spec(script), opts).await.unwrap()
    }

    /// Alive and not a zombie waiting for a reaper.
    #[cfg(unix)]
    fn pid_running(pid: i32) -> bool {
        if unsafe { libc::kill(pid, 0) } != 0 {
            return false;
        }
        match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            Ok(stat) => !stat
                .rsplit_once(')')
                .is_some_and(|(_, rest)| rest.trim_start().starts_with('Z')),
            Err(_) => !cfg!(target_os = "linux"),
        }
    }

    #[cfg(unix)]
    fn read_pid(path: &Path) -> i32 {
        for _ in 0..100 {
            if let Some(pid) = std::fs::read_to_string(path)
                .ok()
                .and_then(|s| s.trim().parse().ok())
            {
                return pid;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        panic!("no pid in {}", path.display());
    }

    #[cfg(unix)]
    async fn until_gone(pid: i32) -> bool {
        for _ in 0..100 {
            if !pid_running(pid) {
                return true;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        false
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dropping_a_launch_kills_its_kernel() {
        // A start cancelled after the fork drops the launch unanswered.
        let dir = tempfile::tempdir().unwrap();
        let k = launch_sh(dir.path(), "exec sleep 30").await;
        let pid = k.process.pid().unwrap() as i32;
        let file = k.connection_file.clone().unwrap();
        assert!(pid_running(pid));
        drop(k);
        assert!(until_gone(pid).await, "kernel {pid} outlived its launch");
        assert!(!file.exists());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn processes_left_in_the_group_die_with_the_kernel() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("bg.pid");
        // A background job stays in the kernel's group; the kernel exits.
        let script = format!("sleep 30 & echo $! > '{}'; exit 0", file.display());
        let k = launch_sh(dir.path(), &script).await;
        tokio::time::timeout(std::time::Duration::from_secs(5), k.process.wait())
            .await
            .unwrap();
        let bg = read_pid(&file);
        assert!(
            until_gone(bg).await,
            "background job {bg} outlived the kernel"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn kernel_outlives_the_thread_that_launched_it() {
        // Launch from a thread that then exits, as a tokio worker can.
        let dir = tempfile::tempdir().unwrap();
        let rt_dir = dir.path().to_path_buf();
        let pid = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let k = rt.block_on(launch_sh(&rt_dir, "exec sleep 30"));
            let pid = k.process.pid().unwrap() as i32;
            std::mem::forget(k);
            pid
        })
        .join()
        .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(300));
        assert!(pid_running(pid), "kernel died with its launching thread");
        unsafe {
            libc::kill(-pid, libc::SIGKILL);
        }
    }

    /// Run by [`kernel_dies_with_its_host`] in a child test process: launch
    /// a kernel, report its pid, then wait to be killed.
    #[cfg(target_os = "linux")]
    #[tokio::test]
    #[ignore = "helper process for kernel_dies_with_its_host"]
    async fn host_helper() {
        let Some(out) = std::env::var_os("GANYMEDE_TEST_HOST_PID_FILE") else {
            return;
        };
        let out = PathBuf::from(out);
        let k = launch_sh(out.parent().unwrap(), "exec sleep 30").await;
        std::fs::write(&out, k.process.pid().unwrap().to_string()).unwrap();
        tokio::time::sleep(std::time::Duration::from_secs(30)).await;
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn kernel_dies_with_its_host() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("kernel.pid");
        let mut host = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "process::tests::host_helper", "--ignored"])
            .env("GANYMEDE_TEST_HOST_PID_FILE", &file)
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let kernel = read_pid(&file);
        assert!(pid_running(kernel));
        host.kill().unwrap();
        host.wait().unwrap();
        assert!(
            until_gone(kernel).await,
            "kernel {kernel} outlived its host"
        );
    }

    #[test]
    fn connection_files_are_found_in_the_runtime_dir() {
        let rt = tempfile::tempdir().unwrap();
        let info = ConnectionInfo::new_tcp("127.0.0.1", [1, 2, 3, 4, 5]);
        let missing = find_connection_file(Path::new(""), rt.path()).unwrap_err();
        assert!(
            missing.to_string().contains("no kernel-*.json"),
            "{missing}"
        );

        let old = write_connection_file(rt.path(), "old", &info).unwrap();
        let t = std::time::SystemTime::now() - std::time::Duration::from_secs(60);
        std::fs::File::options()
            .write(true)
            .open(&old)
            .unwrap()
            .set_modified(t)
            .unwrap();
        let new = write_connection_file(rt.path(), "new", &info).unwrap();
        std::fs::write(rt.path().join("other.json"), "{}").unwrap();

        let find = |n: &str| find_connection_file(Path::new(n), rt.path());
        assert_eq!(find("").unwrap(), new);
        assert_eq!(find("kernel-old.json").unwrap(), old);
        assert_eq!(find("old").unwrap(), old);
        assert_eq!(find("other.json").unwrap(), rt.path().join("other.json"));
        // A path that exists is used as given.
        assert_eq!(find(old.to_str().unwrap()).unwrap(), old);
        let e = find("nope").unwrap_err();
        assert!(e.to_string().contains("here or in"), "{e}");
        // Only a bare name is searched for.
        assert!(find("sub/kernel-old.json").is_err());
    }

    #[test]
    fn kernel_ids_that_are_not_file_names_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let info = ConnectionInfo::new_tcp("127.0.0.1", [1, 2, 3, 4, 5]);
        for bad in [
            "",
            "../x",
            "a/b",
            ".hidden",
            "a\\b",
            "a\0b",
            &"x".repeat(129),
        ] {
            assert!(
                write_connection_file(dir.path(), bad, &info).is_err(),
                "{bad:?}"
            );
        }
        write_connection_file(dir.path(), "6f1c0c2e-2b9f-4c1e-9d8b-1a2b3c4d5e6f", &info).unwrap();
    }

    #[cfg(all(unix, not(target_os = "linux")))]
    #[tokio::test]
    async fn spawn_and_port_bind_serialize_over_cloexec_window() {
        let attempting = Arc::new(AtomicBool::new(false));
        let attempting_flag = attempting.clone();
        let spawned = Arc::new(AtomicBool::new(false));
        let spawned_flag = spawned.clone();
        let mut cmd = tokio::process::Command::new("/bin/sh");
        cmd.args(["-c", "true"]);

        let read_guard = SPAWN_FD_LOCK.read().unwrap();
        let rt = tokio::runtime::Handle::current();
        let spawn_task = tokio::task::spawn_blocking(move || {
            attempting_flag.store(true, Ordering::SeqCst);
            let child = rt.block_on(spawn_tied_to_host(cmd)).unwrap();
            spawned_flag.store(true, Ordering::SeqCst);
            child
        });

        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !attempting.load(Ordering::SeqCst) {
            assert!(
                std::time::Instant::now() < deadline,
                "spawn task did not start"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        std::thread::sleep(Duration::from_millis(50));
        assert!(
            !spawned.load(Ordering::SeqCst),
            "spawn proceeded while a port bind read lock was held"
        );
        drop(read_guard);

        let mut child = spawn_task.await.unwrap();
        let _ = child.wait().await;
        assert!(spawned.load(Ordering::SeqCst));
    }
}
