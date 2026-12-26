//! What `handoff::adopt` refuses, and that refusing neither signals the
//! process nor closes anything. The `exec` itself is tested in
//! ganymede-api's `tests/handoff.rs`.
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
async fn a_process_that_is_not_our_child_is_refused_and_left_alone() {
    let kernel = Kernel::start("exec sleep 60");
    for pid in [0, 1, u32::MAX, i32::MAX as u32 + 1] {
        let why = kernel.refused(kernel.handoff(pid, None, None)).await;
        assert!(why.contains("not a kernel's process id"), "{why}");
    }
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
    let why = kernel.refused(kernel.handoff(other, None, None)).await;
    assert!(why.contains("not a child"), "{why}");
    assert!(alive(other), "a refused process was signalled");
    assert!(kernel.connection_file().exists());
    // SAFETY: `kill` takes no pointers; both processes are this test's.
    unsafe {
        libc::kill(other as i32, libc::SIGKILL);
        libc::kill(kernel.pid as i32, libc::SIGKILL);
    }
}

#[tokio::test]
async fn an_fd_that_is_not_an_inherited_pipe_is_refused() {
    let kernel = Kernel::start("exec sleep 60");
    let pid = kernel.pid;
    let file = std::fs::File::open("/dev/null").unwrap();
    let file = inherit(file.into_raw_fd());
    let why = kernel.refused(kernel.handoff(pid, Some(file), None)).await;
    assert!(why.contains("is not a pipe"), "{why}");

    // Close-on-exec, as a pipe this process opened itself is.
    let why = kernel
        .refused(kernel.handoff(pid, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("was not inherited"), "{why}");

    inherit(kernel.stdout);
    let why = kernel
        .refused(kernel.handoff(pid, Some(kernel.stdout), Some(kernel.stdout)))
        .await;
    assert!(why.contains("one fd for both"), "{why}");

    // One bad fd takes neither.
    let why = kernel
        .refused(kernel.handoff(pid, Some(kernel.stdout), Some(2)))
        .await;
    assert!(why.contains("not a kernel's pipe"), "{why}");
    assert!(open(kernel.stdout) && open(file));
    assert!(alive(pid), "a refusal signalled the kernel");

    // The same fds, now right: adopted, once.
    let handoff = kernel.handoff(pid, Some(kernel.stdout), None);
    let adopted = handoff::adopt(handoff.clone(), LaunchOptions::default())
        .await
        .unwrap();
    let why = kernel.refused(handoff).await;
    assert!(why.contains("already adopted"), "{why}");
    let second = Kernel::start("exec sleep 60");
    let why = kernel
        .refused(second.handoff(second.pid, Some(kernel.stdout), None))
        .await;
    assert!(why.contains("already adopted"), "{why}");
    assert!(alive(second.pid));

    // It hands off again, with a duplicate of its pipe.
    let again = adopted.hand_off().unwrap();
    assert_eq!(again.process.pid, pid);
    assert!(again.process.stdout.is_some_and(|fd| fd != kernel.stdout));
    assert_eq!(again.fds().count(), 1);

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
    let handoff = launched.hand_off().unwrap();
    assert_eq!(handoff.fds().count(), 2);
    assert!(handoff
        .fds()
        .all(|fd| fd > 2 && fd != std::io::stdin().as_raw_fd()));
    let pid = handoff.process.pid;
    assert!(
        handoff::adopt(handoff, LaunchOptions::default())
            .await
            .is_err(),
        "adopted a kernel the launch still owns"
    );
    assert!(alive(pid));
    launched.process.kill().await.unwrap();
    launched.process.wait().await;
    assert!(launched.hand_off().is_none(), "an exited kernel hands off");
}
