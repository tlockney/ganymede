//! Taking `PATH` from the user's login shell at server startup (#999).
//!
//! A background service launched by launchd or systemd starts with a
//! minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`), so kernelspecs whose
//! `argv` names an executable by bare name fail to start even though they
//! work from a terminal. When `path_from_login_shell`
//! (`--path-from-login-shell`) is enabled on Unix, the server asks the
//! user's login shell for its `PATH` once at startup, before any kernel
//! launches, and adopts a non-empty answer as its own `PATH`.
//!
//! Unix only; on other platforms the setting is ignored with a warning.
//! The host knows no language: this only sets `PATH` and names no
//! interpreter.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

/// How long [`apply_login_shell_path`] waits for the login shell before
/// giving up and keeping the inherited `PATH`.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(5);

/// Cap on stdout read from the login shell so a misbehaving profile cannot
/// grow memory without bound.
#[cfg(unix)]
const MAX_OUTPUT_BYTES: usize = 1024 * 1024;

/// Where the server's `PATH` came from at startup.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathSource {
    /// Read from the user's login shell and set on this process.
    LoginShell,
    /// Left as the environment the server inherited.
    Inherited,
}

/// Fallback shell when `SHELL` is unset or empty: `/bin/zsh` on macOS,
/// `/bin/sh` elsewhere.
pub fn default_shell() -> &'static str {
    if cfg!(target_os = "macos") {
        "/bin/zsh"
    } else {
        "/bin/sh"
    }
}

/// The shell to query: `shell_env` (`$SHELL`) when set and non-empty, else
/// [`default_shell`].
fn resolve_shell(shell_env: Option<&OsStr>) -> PathBuf {
    match shell_env {
        Some(s) if !s.is_empty() => PathBuf::from(s),
        _ => PathBuf::from(default_shell()),
    }
}

#[cfg(unix)]
fn format_timeout(d: Duration) -> String {
    if d.subsec_nanos() == 0 {
        format!("{}s", d.as_secs())
    } else {
        format!("{}ms", d.as_millis())
    }
}

/// Run `shell -l -c 'printf %s "$PATH"'` with stdin closed (`/dev/null`)
/// and return its non-empty output within `timeout`.
///
/// An `Err` explains why it could not be read (spawn failure, non-zero
/// exit, timeout, empty output, or invalid bytes) and never includes a
/// `PATH` value.
#[cfg(unix)]
pub fn login_shell_path(shell: &Path, timeout: Duration) -> Result<String, String> {
    use std::io::Read;
    use std::process::{Command, Stdio};

    let mut child = Command::new(shell)
        .args(["-l", "-c", "printf %s \"$PATH\""])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("could not run login shell {}: {e}", shell.display()))?;

    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "login shell stdout was not piped".to_string())?;
    let (tx, rx) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let res = stdout
            .take((MAX_OUTPUT_BYTES + 1) as u64)
            .read_to_end(&mut buf)
            .map(|_| buf);
        let _ = tx.send(res);
    });

    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                let now = Instant::now();
                if now >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!(
                        "login shell {} timed out after {}",
                        shell.display(),
                        format_timeout(timeout)
                    ));
                }
                std::thread::sleep(Duration::from_millis(10).min(deadline - now));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("waiting for login shell {}: {e}", shell.display()));
            }
        }
    };

    if !status.success() {
        return Err(format!("login shell {} failed ({status})", shell.display()));
    }

    // Give the reader thread a brief floor even if the shell exited right
    // at the deadline so we don't spuriously time out on thread scheduling.
    let remaining = deadline
        .saturating_duration_since(Instant::now())
        .max(Duration::from_millis(50));
    let bytes = match rx.recv_timeout(remaining) {
        Ok(Ok(bytes)) => {
            // Wait for the reader thread to finish tearing down so the
            // process is single-threaded again before callers call `set_var`.
            let _ = reader.join();
            bytes
        }
        Ok(Err(e)) => {
            let _ = reader.join();
            return Err(format!(
                "reading output from login shell {}: {e}",
                shell.display()
            ));
        }
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
            return Err(format!(
                "login shell {} stdout stayed open past {}",
                shell.display(),
                format_timeout(timeout)
            ));
        }
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
            return Err(format!(
                "reading output from login shell {}: reader stopped",
                shell.display()
            ));
        }
    };

    if bytes.len() > MAX_OUTPUT_BYTES {
        return Err(format!(
            "login shell {} output exceeded {MAX_OUTPUT_BYTES} bytes",
            shell.display()
        ));
    }
    if bytes.contains(&0) {
        return Err(format!(
            "login shell {} output contained a NUL byte",
            shell.display()
        ));
    }
    let path = String::from_utf8(bytes)
        .map_err(|_| format!("login shell {} output was not valid UTF-8", shell.display()))?;
    if path.trim().is_empty() {
        return Err(format!(
            "login shell {} printed an empty PATH",
            shell.display()
        ));
    }
    Ok(path)
}

/// Non-Unix stub: reading `PATH` from a login shell is Unix only.
#[cfg(not(unix))]
pub fn login_shell_path(_shell: &Path, _timeout: Duration) -> Result<String, String> {
    Err("login shell PATH is Unix only".into())
}

/// Result of [`adopt_login_shell_path`], held so callers can adopt `PATH`
/// before any background thread starts and emit the log lines once tracing
/// is initialized.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginPathOutcome {
    source: PathSource,
    warning: Option<String>,
}

impl LoginPathOutcome {
    /// Where the server's `PATH` came from.
    pub fn source(&self) -> PathSource {
        self.source
    }

    /// Warning message explaining why the inherited `PATH` was kept, if any.
    pub fn warning(&self) -> Option<&str> {
        self.warning.as_deref()
    }

    /// Emit the warning (if any) and one info line naming the `PATH` source
    /// (`PATH from login shell` or `PATH inherited`), never the `PATH` value.
    pub fn log(&self) -> PathSource {
        if let Some(msg) = &self.warning {
            tracing::warn!("{msg}");
        }
        match self.source {
            PathSource::LoginShell => tracing::info!("PATH from login shell"),
            PathSource::Inherited => tracing::info!("PATH inherited"),
        }
        self.source
    }
}

/// Adopt `PATH` from the user's login shell when `enabled` is true, without
/// logging yet. Call [`LoginPathOutcome::log`] once tracing is initialized.
///
/// Call at startup before spawning any background threads (including crash
/// reporting or async runtimes) so mutating `PATH` is single-threaded and
/// every child process inherits it. On non-Unix platforms, `enabled = true`
/// records one warning and keeps the inherited `PATH`.
pub fn adopt_login_shell_path(enabled: bool) -> LoginPathOutcome {
    let shell = resolve_shell(std::env::var_os("SHELL").as_deref());
    let (source, warning) = resolve_with(enabled, &shell, DEFAULT_TIMEOUT, |path| {
        std::env::set_var("PATH", path);
    });
    LoginPathOutcome { source, warning }
}

/// Adopt `PATH` from the user's login shell when `enabled` is true, and
/// log the `PATH` source once (`PATH from login shell` or `PATH inherited`)
/// without ever logging the `PATH` value.
///
/// Equivalent to [`adopt_login_shell_path`] followed by
/// [`LoginPathOutcome::log`]. Call before spawning worker threads or
/// launching kernels.
pub fn apply_login_shell_path(enabled: bool) -> PathSource {
    adopt_login_shell_path(enabled).log()
}

fn resolve_with(
    enabled: bool,
    shell: &Path,
    timeout: Duration,
    set_path: impl FnOnce(&str),
) -> (PathSource, Option<String>) {
    if !enabled {
        return (PathSource::Inherited, None);
    }
    #[cfg(not(unix))]
    {
        let _ = (shell, timeout, set_path);
        (
            PathSource::Inherited,
            Some("path_from_login_shell is Unix only; keeping inherited PATH".into()),
        )
    }
    #[cfg(unix)]
    match login_shell_path(shell, timeout) {
        Ok(path) => {
            set_path(&path);
            (PathSource::LoginShell, None)
        }
        Err(reason) => (
            PathSource::Inherited,
            Some(format!("{reason}; keeping inherited PATH")),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_shell_matches_platform() {
        #[cfg(target_os = "macos")]
        assert_eq!(default_shell(), "/bin/zsh");
        #[cfg(not(target_os = "macos"))]
        assert_eq!(default_shell(), "/bin/sh");
    }

    #[test]
    fn resolve_shell_uses_env_when_non_empty() {
        assert_eq!(
            resolve_shell(Some(OsStr::new("/usr/local/bin/fish"))),
            PathBuf::from("/usr/local/bin/fish")
        );
        assert_eq!(resolve_shell(None), PathBuf::from(default_shell()));
        assert_eq!(
            resolve_shell(Some(OsStr::new(""))),
            PathBuf::from(default_shell())
        );
    }

    #[test]
    fn disabled_keeps_inherited_path_without_running_shell() {
        let mut applied = None;
        let (source, warning) = resolve_with(
            false,
            Path::new("/nonexistent/fake-shell"),
            Duration::from_secs(1),
            |p| applied = Some(p.to_string()),
        );
        assert_eq!(source, PathSource::Inherited);
        assert!(warning.is_none(), "{warning:?}");
        assert!(applied.is_none());
    }

    #[cfg(not(unix))]
    #[test]
    fn non_unix_warns_and_keeps_inherited_path() {
        let mut applied = None;
        let (source, warning) =
            resolve_with(true, Path::new("/bin/sh"), Duration::from_secs(1), |p| {
                applied = Some(p.to_string())
            });
        assert_eq!(source, PathSource::Inherited);
        assert!(applied.is_none());
        let msg = warning.expect("warning on non-Unix");
        assert!(msg.contains("Unix only"), "{msg}");
    }

    #[cfg(unix)]
    mod unix_tests {
        use super::*;
        use std::io::Write;
        use std::process::{Command, Stdio};

        fn fake_shell(dir: &Path, name: &str, body: &str) -> PathBuf {
            let path = dir.join(name);
            // Create and chmod the script inside a short-lived child process so
            // the test binary never holds a writable fd to its inode; otherwise
            // a concurrent `fork()` on another test thread can inherit the fd
            // until `execve` and trigger Linux `ETXTBSY` (`os error 26`) (#1035).
            let mut child = Command::new("/bin/sh")
                .arg("-c")
                .arg(r#"cat > "$1" && chmod 755 "$1""#)
                .arg("_")
                .arg(&path)
                .stdin(Stdio::piped())
                .spawn()
                .expect("spawn /bin/sh to write fake shell");
            child
                .stdin
                .take()
                .unwrap()
                .write_all(format!("#!/bin/sh\n{body}\n").as_bytes())
                .unwrap();
            let status = child.wait().expect("wait for fake shell writer");
            assert!(status.success(), "failed to write fake shell: {status}");
            path
        }

        #[test]
        fn fake_shell_prints_path_and_is_used() {
            let dir = tempfile::tempdir().unwrap();
            // Verify the exact arguments (`-l -c 'printf %s "$PATH"'`) and
            // that stdin is closed (`/dev/null`, so reading it yields EOF).
            let shell = fake_shell(
                dir.path(),
                "ok-shell",
                r#"
if [ "$1" != "-l" ] || [ "$2" != "-c" ] || [ "$3" != 'printf %s "$PATH"' ]; then
  echo "unexpected args: $*" >&2
  exit 2
fi
if [ -t 0 ]; then
  exit 3
fi
stdin_data=$(cat)
if [ -n "$stdin_data" ]; then
  exit 4
fi
printf '%s' '/fake/custom/bin:/usr/bin:/bin'
"#,
            );

            let mut applied = None;
            let (source, warning) = resolve_with(true, &shell, Duration::from_secs(2), |p| {
                applied = Some(p.to_string())
            });
            assert_eq!(source, PathSource::LoginShell);
            assert!(warning.is_none(), "{warning:?}");
            assert_eq!(applied.as_deref(), Some("/fake/custom/bin:/usr/bin:/bin"));
        }

        #[test]
        fn fake_shell_nonzero_exit_keeps_inherited_path_with_warning() {
            let dir = tempfile::tempdir().unwrap();
            let shell = fake_shell(
                dir.path(),
                "fail-shell",
                "printf '%s' '/secret/should/not/appear'\nexit 7",
            );

            let mut applied = None;
            let (source, warning) = resolve_with(true, &shell, Duration::from_secs(2), |p| {
                applied = Some(p.to_string())
            });
            assert_eq!(source, PathSource::Inherited);
            assert!(applied.is_none());
            let msg = warning.expect("warning on non-zero exit");
            assert!(msg.contains("failed"), "{msg}");
            assert!(msg.contains("7"), "{msg}");
            assert!(
                !msg.contains("/secret/should/not/appear"),
                "warning must never include PATH: {msg}"
            );
        }

        #[test]
        fn fake_shell_timeout_keeps_inherited_path_with_warning() {
            let dir = tempfile::tempdir().unwrap();
            let shell = fake_shell(dir.path(), "slow-shell", "exec sleep 10");

            let started = Instant::now();
            let mut applied = None;
            let (source, warning) = resolve_with(true, &shell, Duration::from_millis(150), |p| {
                applied = Some(p.to_string())
            });
            let elapsed = started.elapsed();

            assert_eq!(source, PathSource::Inherited);
            assert!(applied.is_none());
            let msg = warning.expect("warning on timeout");
            assert!(msg.contains("timed out"), "{msg}");
            assert!(
                elapsed < Duration::from_secs(3),
                "timeout took too long: {elapsed:?}"
            );
        }

        #[test]
        fn fake_shell_empty_output_keeps_inherited_path_with_warning() {
            let dir = tempfile::tempdir().unwrap();
            let shell = fake_shell(dir.path(), "empty-shell", "exit 0");

            let mut applied = None;
            let (source, warning) = resolve_with(true, &shell, Duration::from_secs(2), |p| {
                applied = Some(p.to_string())
            });
            assert_eq!(source, PathSource::Inherited);
            assert!(applied.is_none());
            let msg = warning.expect("warning on empty output");
            assert!(msg.contains("empty"), "{msg}");
        }

        #[test]
        fn fake_shell_missing_binary_keeps_inherited_path_with_warning() {
            let dir = tempfile::tempdir().unwrap();
            let missing = dir.path().join("no-such-shell");

            let mut applied = None;
            let (source, warning) = resolve_with(true, &missing, Duration::from_secs(2), |p| {
                applied = Some(p.to_string())
            });
            assert_eq!(source, PathSource::Inherited);
            assert!(applied.is_none());
            let msg = warning.expect("warning on spawn failure");
            assert!(msg.contains("could not run"), "{msg}");
        }

        #[test]
        fn fake_shell_nul_byte_is_rejected_without_leaking_output() {
            let dir = tempfile::tempdir().unwrap();
            let shell = fake_shell(dir.path(), "nul-shell", r"printf '/secret/bin\0/usr/bin'");

            let mut applied = None;
            let (source, warning) = resolve_with(true, &shell, Duration::from_secs(2), |p| {
                applied = Some(p.to_string())
            });
            assert_eq!(source, PathSource::Inherited);
            assert!(applied.is_none());
            let msg = warning.expect("warning on NUL byte");
            assert!(msg.contains("NUL"), "{msg}");
            assert!(!msg.contains("/secret/bin"), "{msg}");
        }
    }
}
