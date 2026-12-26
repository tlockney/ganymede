//! What `handoff::adopt` refuses, and what it does to the process, pipes
//! and connection file of a handoff it can't take. The `exec` itself is
//! tested in ganymede-api's `tests/handoff.rs`.
#![cfg(all(unix, feature = "subprocess"))]

use ganymede_kernel_host::handoff::{self, KernelHandoff, ProcessHandoff};
use ganymede_kernel_host::process::write_connection_file;
use ganymede_kernel_host::protocol::ConnectionInfo;
use ganymede_kernel_host::{InterruptMode, LaunchOptions};
use std::os::fd::{AsRawFd, IntoRawFd, RawFd};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn alive(pid: u32) -> bool {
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

async fn until_gone(pid: u32) {
    let end = Instant::now() + Duration::from_secs(10);
    while alive(pid) {
        assert!(Instant::now() < end, "{pid} is still running");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// As `exec` leaves a kept fd: open and not close-on-exec.
fn inherit(fd: RawFd) -> RawFd {
    // SAFETY: F_SETFD takes no pointers.
    assert_eq!(unsafe { libc::fcntl(fd, libc::F_SETFD, 0) }, 0);
    fd
}

fn open(fd: RawFd) -> bool {
    // SAFETY: F_GETFD only reads the fd's flags.
    unsafe { libc::fcntl(fd, libc::F_GETFD) >= 0 }
}

/// What `fd` is open on, to tell later whether anything still holds it: a
/// number may have been reused since.
fn name(fd: RawFd) -> Option<(u64, u64)> {
    // SAFETY: an all-zero `stat` is a valid place for `fstat` to write, and
    // `fstat` checks `fd` itself.
    let stat = unsafe {
        let mut stat: libc::stat = std::mem::zeroed();
        (libc::fstat(fd, &mut stat) == 0).then_some(stat)
    }?;
    Some((stat.st_dev as u64, stat.st_ino as u64))
}

/// Whether this process holds no fd for what [`name`] named.
fn closed(was: Option<(u64, u64)>) -> bool {
    assert!(was.is_some());
    (0..1024).all(|fd| name(fd) != was)
}

/// One test at a time: macOS names a pipe by its address, which another
/// test's new pipe could have as soon as this one's is closed.
async fn alone() -> tokio::sync::MutexGuard<'static, ()> {
    static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    LOCK.lock().await
}

/// Whether the child has been reaped, so `waitpid` no longer knows it.
fn reaped(pid: u32) -> bool {
    let mut status = 0;
    // SAFETY: `status` is a valid place for the result.
    unsafe { libc::waitpid(pid as i32, &mut status, libc::WNOHANG) == -1 }
}

/// Block until the child has exited, leaving it to be reaped.
fn exited(pid: u32) {
    // SAFETY: an all-zero `siginfo_t` is a valid place to write one.
    unsafe {
        let mut info: libc::siginfo_t = std::mem::zeroed();
        let flags = libc::WEXITED | libc::WNOWAIT;
        assert_eq!(
            libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, flags),
            0
        );
    }
}

struct Kernel {
    dir: tempfile::TempDir,
    pid: u32,
    stdout: RawFd,
}

impl Kernel {
    /// A child of this process with a piped stdout, standing in for one an
    /// earlier image launched.
    // Never waited for here: that is `adopt`'s to do.
    #[allow(clippy::zombie_processes)]
    fn start(script: &str) -> Kernel {
        let mut child = Command::new("sh")
            .args(["-c", script])
            .stdout(Stdio::piped())
            // A kernel leads its own group, which is what is signalled.
            .process_group(0)
            .spawn()
            .unwrap();
        let dir = tempfile::tempdir().unwrap();
        let info = ConnectionInfo::new_tcp("127.0.0.1", [1, 2, 3, 4, 5]);
        write_connection_file(dir.path(), "k", &info).unwrap();
        Kernel {
            dir,
            pid: child.id(),
            stdout: child.stdout.take().unwrap().into_raw_fd(),
        }
    }

    fn connection_file(&self) -> PathBuf {
        self.dir.path().join("kernel-k.json")
    }

    fn handoff(&self, pid: u32, stdout: Option<RawFd>, stderr: Option<RawFd>) -> KernelHandoff {
        KernelHandoff {
            process: ProcessHandoff {
                pid,
                stdout,
                stderr,
            },
            connection_file: self.connection_file(),
            interrupt_mode: InterruptMode::Signal,
        }
    }

    async fn refused(&self, handoff: KernelHandoff) -> String {
        match handoff::adopt(handoff, LaunchOptions::default()).await {
            Ok(_) => panic!("adopted"),
            Err(e) => e.to_string(),
        }
    }
}

#[tokio::test]
async fn a_process_that_is_not_our_child_is_refused_and_never_signalled() {
    let _alone = alone().await;
    let kernel = Kernel::start("exec sleep 60");
    for pid in [0, 1, u32::MAX, i32::MAX as u32 + 1] {
        let why = kernel.refused(kernel.handoff(pid, None, None)).await;
        assert!(why.contains("not a kernel's process id"), "{why}");
    }
    assert!(kernel.connection_file().exists());
    // A grandchild: running, and nothing here may wait for it.
    let out = Command::new("sh")
        .args(["-c", "sleep 60 >/dev/null 2>&1 & echo $!"])
        .output()
        .unwrap();
    let other: u32 = String::from_utf8(out.stdout)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let pipe = name(kernel.stdout);
    inherit(kernel.stdout);
    let why = kernel
        .refused(kernel.handoff(other, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("not a child"), "{why}");
    assert!(alive(other), "a refused process was signalled");
    // The handoff is spent all the same.
    assert!(closed(pipe));
    assert!(!kernel.connection_file().exists());
    // SAFETY: `kill` takes no pointers; both processes are this test's.
    unsafe {
        libc::kill(other as i32, libc::SIGKILL);
        libc::kill(kernel.pid as i32, libc::SIGKILL);
    }
}

#[tokio::test]
async fn a_close_on_exec_fd_is_refused_and_nothing_is_touched() {
    let _alone = alone().await;
    let kernel = Kernel::start("exec sleep 60");
    // As a pipe this process opened itself is.
    let why = kernel
        .refused(kernel.handoff(kernel.pid, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("was not inherited"), "{why}");
    assert!(alive(kernel.pid), "a refusal signalled the kernel");
    assert!(open(kernel.stdout) && kernel.connection_file().exists());
    // SAFETY: `kill` takes no pointers.
    unsafe { libc::kill(kernel.pid as i32, libc::SIGKILL) };
}

/// Nothing else would ever end a child that can't be taken over.
#[tokio::test]
async fn a_child_that_cannot_be_adopted_is_ended() {
    let _alone = alone().await;
    let file = std::fs::File::open("/dev/null").unwrap();
    let file = inherit(file.into_raw_fd());
    for (case, stderr, expected) in [
        ("not a pipe", Some(file), "is not a pipe"),
        ("a standard stream", Some(2), "not a kernel's pipe"),
        ("not open", Some(1_000_000), "is not open"),
        ("one fd twice", None, "one fd for both"),
        ("no connection file", None, "No such file"),
    ] {
        let kernel = Kernel::start("exec sleep 60");
        inherit(kernel.stdout);
        let pipe = name(kernel.stdout);
        let stderr = match case {
            "one fd twice" => Some(kernel.stdout),
            _ => stderr,
        };
        if case == "no connection file" {
            std::fs::remove_file(kernel.connection_file()).unwrap();
        }
        let why = kernel
            .refused(kernel.handoff(kernel.pid, Some(kernel.stdout), stderr))
            .await;
        assert!(why.contains(expected), "{case}: {why}");
        assert!(reaped(kernel.pid), "{case}: not ended and reaped");
        assert!(closed(pipe), "{case}: the pipe is open");
        assert!(!kernel.connection_file().exists(), "{case}");
    }
    // Not a pipe, so not this handoff's to close.
    assert!(open(file));
}

/// The group goes, not only the kernel: what it started would otherwise
/// run on with nothing to end it.
#[tokio::test]
async fn ending_a_child_that_cannot_be_adopted_ends_its_group() {
    let _alone = alone().await;
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    let kernel = Kernel::start(&format!(
        "sleep 60 >/dev/null 2>&1 & echo $! > {0}.new; mv {0}.new {0}; exec sleep 60",
        pid_file.display()
    ));
    let end = Instant::now() + Duration::from_secs(10);
    while !pid_file.exists() {
        assert!(Instant::now() < end, "no second process");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let second: u32 = std::fs::read_to_string(pid_file)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    assert!(alive(second));
    std::fs::remove_file(kernel.connection_file()).unwrap();
    inherit(kernel.stdout);
    kernel
        .refused(kernel.handoff(kernel.pid, Some(kernel.stdout), None))
        .await;
    until_gone(second).await;
}

/// Once an adopted kernel has been reaped, its pid may be another
/// process's: it is not handed off again, or signalled.
#[tokio::test]
async fn an_adopted_kernel_that_exited_is_not_handed_off() {
    let _alone = alone().await;
    let kernel = Kernel::start("exec sleep 60");
    inherit(kernel.stdout);
    let handoff = kernel.handoff(kernel.pid, Some(kernel.stdout), None);
    let adopted = handoff::adopt(handoff, LaunchOptions::default())
        .await
        .unwrap();
    assert!(adopted.hand_off().is_some());
    // SAFETY: `kill` takes no pointers.
    unsafe { libc::kill(kernel.pid as i32, libc::SIGKILL) };
    adopted.process.wait().await;
    assert!(adopted.hand_off().is_none());
    assert!(matches!(
        adopted.process.interrupt().await,
        Err(ganymede_kernel_host::Error::KernelDied)
    ));
}

/// Exited, and not yet reaped: `adopt` reaps it and ends what it left.
#[tokio::test]
async fn an_exited_child_has_its_group_killed_and_pipes_closed() {
    let _alone = alone().await;
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    let kernel = Kernel::start(&format!(
        "sleep 60 >/dev/null 2>&1 & echo $! > {}",
        pid_file.display()
    ));
    exited(kernel.pid);
    let left: u32 = std::fs::read_to_string(pid_file)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    assert!(alive(left));
    inherit(kernel.stdout);
    let pipe = name(kernel.stdout);
    let why = kernel
        .refused(kernel.handoff(kernel.pid, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("kernel died"), "{why}");
    assert!(reaped(kernel.pid));
    until_gone(left).await;
    assert!(closed(pipe));
    assert!(!kernel.connection_file().exists());
}

#[tokio::test]
async fn an_inherited_pipe_is_adopted_once() {
    let _alone = alone().await;
    let kernel = Kernel::start("exec sleep 60");
    let pid = kernel.pid;
    inherit(kernel.stdout);
    let handoff = kernel.handoff(pid, Some(kernel.stdout), None);
    let adopted = handoff::adopt(handoff.clone(), LaunchOptions::default())
        .await
        .unwrap();
    let why = kernel.refused(handoff).await;
    assert!(why.contains("already adopted"), "{why}");
    // Another kernel's handoff naming the taken fd.
    let second = Kernel::start("exec sleep 60");
    let why = kernel
        .refused(second.handoff(second.pid, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("already adopted"), "{why}");
    assert!(alive(second.pid) && alive(pid));
    assert!(second.connection_file().exists() && kernel.connection_file().exists());

    // It hands off again, with a duplicate of its pipe for the caller.
    let (again, pipes) = adopted.hand_off().unwrap();
    assert_eq!(again.process.pid, pid);
    let fds: Vec<RawFd> = pipes.iter().map(|fd| fd.as_raw_fd()).collect();
    assert_eq!(again.process.stdout, fds.first().copied());
    assert!(fds.len() == 1 && fds[0] != kernel.stdout);

    // Dropped, it is killed, and its connection file goes.
    drop(adopted);
    until_gone(pid).await;
    assert!(!kernel.connection_file().exists());
    // SAFETY: `kill` takes no pointers.
    unsafe { libc::kill(second.pid as i32, libc::SIGKILL) };
}

/// A launched kernel is owned by its launch: adopting it in the same image,
/// with no exec between, is refused.
#[tokio::test]
async fn a_kernel_this_image_launched_is_not_adopted() {
    let _alone = alone().await;
    use ganymede_kernel_host::{Kernelspec, Provisioner, SubprocessProvisioner};
    let dir = tempfile::tempdir().unwrap();
    let spec: Kernelspec =
        serde_json::from_value(serde_json::json!({"argv": ["sh", "-c", "exec sleep 60"]})).unwrap();
    let provisioner = SubprocessProvisioner {
        runtime_dir: dir.path().into(),
        ip: "127.0.0.1".into(),
    };
    let opts = LaunchOptions {
        output: Some(ganymede_kernel_host::KernelOutput::new(|_, _| {})),
        quiet: true,
        ..Default::default()
    };
    let launched = provisioner.launch(&spec, opts).await.unwrap();
    let (handoff, pipes) = launched.hand_off().unwrap();
    assert_eq!(pipes.len(), 2);
    assert!(pipes.iter().all(|fd| fd.as_raw_fd() > 2));
    let pid = handoff.process.pid;
    let file = handoff.connection_file.clone();
    assert!(
        handoff::adopt(handoff, LaunchOptions::default())
            .await
            .is_err(),
        "adopted a kernel the launch still owns"
    );
    assert!(alive(pid) && file.exists());
    launched.process.kill().await.unwrap();
    launched.process.wait().await;
    assert!(launched.hand_off().is_none(), "an exited kernel hands off");
}
