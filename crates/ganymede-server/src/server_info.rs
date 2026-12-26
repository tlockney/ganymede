//! The server info file, `jpserver-<pid>.json` in the Jupyter runtime dir,
//! and its `jpserver-<pid>-open.html`, as `jupyter_server` writes them.
//! `jupyter server list` and clients that look for a running server (such
//! as nb-cli's `nb connect`) read them; both hold the token, so they are
//! written readable by the owner only, and removed when the server stops.

use serde_json::{json, Value};
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};

/// One mounted folder recorded in `jpserver-<pid>.json` for multi-root servers.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct MountInfo<'a> {
    pub name: &'a str,
    pub path: &'a Path,
}

/// What goes in the file. Built from the server's settings once it is
/// listening, so `port` is the bound one.
pub struct ServerInfo<'a> {
    /// The configured `--ip`.
    pub ip: &'a str,
    /// The address the listener got.
    pub addr: SocketAddr,
    /// Starts and ends with `/`.
    pub base_url: &'a str,
    /// `None` when auth is off; written as `""`, as `jupyter_server` does.
    pub token: Option<&'a str>,
    /// Single-root directory. `None` in multi-root mode so legacy single-root
    /// auto-discovery does not attach with a misleading root.
    pub root_dir: Option<&'a Path>,
    /// Active mounts in multi-root mode; omitted when `None` (single-root).
    pub mounts: Option<&'a [MountInfo<'a>]>,
    /// The page the open file redirects to, under `base_url`: `lab` or
    /// empty.
    pub page: &'a str,
    /// The kernel provider socket (`docs/kernel-provider.md`), when the
    /// server opened one. Left out of the file when `None`.
    pub kernel_providers_socket: Option<&'a Path>,
    /// Optional server role tag (`--role`, e.g. `"background"`, #1059).
    /// Left out of the file when `None`.
    pub role: Option<&'a str>,
    /// Written as `"restart_in_place": true` when the server can restart in
    /// place (#1307), which `ganymede restart` looks for. Left out when
    /// false.
    pub restart_in_place: bool,
    /// `/api/status`'s `started`, written as `ganymede_started` when the
    /// server can restart in place: it tells `ganymede restart` the new
    /// server from the old when it can't ask.
    pub started: &'a str,
}

impl ServerInfo<'_> {
    /// The URL a client connects to: the base URL without a token, the
    /// `url` key. A wildcard `ip` becomes `localhost`, which a client on
    /// this machine can reach (`jupyter_server` puts the host name there).
    pub fn url(&self) -> String {
        let host = match self.ip {
            "" | "0.0.0.0" | "::" => "localhost".to_string(),
            ip if ip.contains(':') => format!("[{ip}]"),
            ip => ip.to_string(),
        };
        format!("http://{host}:{}{}", self.addr.port(), self.base_url)
    }

    /// `jupyter_server`'s `ServerApp.server_info()`, key for key, plus
    /// `ganymede_version` so a client can tell the two apart, and
    /// `kernel_providers_socket` when the server opened the socket.
    /// In multi-root mode, `mounts` is written and `root_dir` is omitted.
    pub fn to_json(&self) -> Value {
        let mut v = json!({
            "url": self.url(),
            "hostname": if self.ip.is_empty() { "localhost" } else { self.ip },
            "port": self.addr.port(),
            "sock": "",
            "secure": false,
            "base_url": self.base_url,
            "token": self.token.unwrap_or(""),
            "password": false,
            "pid": std::process::id(),
            "version": crate::routes::JUPYTER_SERVER_VERSION,
            "ganymede_version": env!("CARGO_PKG_VERSION"),
        });
        if let Some(root_dir) = self.root_dir {
            v["root_dir"] = json!(root_dir);
        }
        if let Some(mounts) = self.mounts {
            v["mounts"] = json!(mounts);
        }
        if let Some(sock) = self.kernel_providers_socket {
            v["kernel_providers_socket"] = sock.to_string_lossy().into_owned().into();
        }
        if let Some(role) = self.role {
            v["role"] = role.into();
        }
        if self.restart_in_place {
            v["restart_in_place"] = true.into();
            v["ganymede_started"] = self.started.into();
        }
        v
    }

    /// The page that sends a browser to the server with the token, so the
    /// token need not be on a command line.
    fn open_html(&self) -> String {
        let mut url = format!("{}{}", self.url(), self.page);
        if let Some(t) = self.token {
            url.push_str("?token=");
            url.push_str(&form_urlencoded::byte_serialize(t.as_bytes()).collect::<String>());
        }
        let url = html_attr(&url);
        format!(
            "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    \
             <meta http-equiv=\"refresh\" content=\"1;url={url}\" />\n    \
             <title>Opening Jupyter Application</title>\n</head>\n<body>\n\n<p>\n    \
             This page should redirect you to a Jupyter application. If it doesn't,\n    \
             <a href=\"{url}\">click here to go to Jupyter</a>.\n</p>\n\n</body>\n</html>\n"
        )
    }
}

fn html_attr(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// The written files; dropping it removes them.
pub struct ServerInfoFiles {
    paths: Vec<PathBuf>,
    json_path: Option<PathBuf>,
    /// Last serialized JSON payload, kept so runtime mount changes can
    /// atomically rewrite `jpserver-<pid>.json` with updated `mounts`.
    last_json: std::sync::Mutex<Option<Value>>,
}

impl ServerInfoFiles {
    /// Writes `jpserver-<pid>.json` and `jpserver-<pid>-open.html` in
    /// `runtime_dir`, creating it, and replacing files of the same name
    /// left by an earlier process that had this pid. A failure is logged
    /// and leaves the server running without the files, as in
    /// `jupyter_server`.
    pub fn write(runtime_dir: &Path, info: &ServerInfo<'_>) -> Self {
        let mut files = ServerInfoFiles {
            paths: Vec::new(),
            json_path: None,
            last_json: std::sync::Mutex::new(None),
        };
        if let Err(e) = create_private_dir(runtime_dir) {
            tracing::warn!("cannot create {}: {e}", runtime_dir.display());
            return files;
        }
        let pid = std::process::id();
        let value = info.to_json();
        let mut json = serde_json::to_string_pretty(&value).expect("plain JSON");
        json.push('\n');
        let json_name = format!("jpserver-{pid}.json");
        for (name, text) in [
            (json_name.clone(), json),
            (format!("jpserver-{pid}-open.html"), info.open_html()),
        ] {
            let path = runtime_dir.join(&name);
            match write_private(&path, text.as_bytes()) {
                Ok(()) => {
                    if name == json_name {
                        files.json_path = Some(path.clone());
                        *files.last_json.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some(value.clone());
                    }
                    files.paths.push(path);
                }
                Err(e) => tracing::warn!("cannot write {}: {e}", path.display()),
            }
        }
        if let Some(p) = files.paths.first() {
            tracing::debug!("wrote {}", p.display());
        }
        files
    }

    /// Atomically rewrites `jpserver-<pid>.json` with an updated `mounts`
    /// array when the server's active mounts change at runtime. No-op when
    /// the JSON file was not written.
    pub fn rewrite_mounts(&self, mounts: &[MountInfo<'_>]) {
        let Some(path) = &self.json_path else {
            return;
        };
        let mut guard = self.last_json.lock().unwrap_or_else(|e| e.into_inner());
        let Some(value) = guard.as_mut() else {
            return;
        };
        value["mounts"] = json!(mounts);
        let mut json = serde_json::to_string_pretty(value).expect("plain JSON");
        json.push('\n');
        if let Err(e) = write_private(path, json.as_bytes()) {
            tracing::warn!("cannot update {}: {e}", path.display());
        }
    }

    /// The files written, the JSON first.
    pub fn paths(&self) -> &[PathBuf] {
        &self.paths
    }

    /// The `jpserver-<pid>-open.html` written, if writing it worked.
    pub fn open_html(&self) -> Option<&Path> {
        self.paths
            .iter()
            .find(|p| p.to_string_lossy().ends_with("-open.html"))
            .map(PathBuf::as_path)
    }
}

impl Drop for ServerInfoFiles {
    fn drop(&mut self) {
        for p in &self.paths {
            match std::fs::remove_file(p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => tracing::warn!("cannot remove {}: {e}", p.display()),
            }
        }
    }
}

/// Creates `dir` and its parents; the last level is made owner-only on
/// Unix, as `jupyter_core` makes the runtime dir.
pub(crate) fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    if dir.is_dir() {
        return Ok(());
    }
    if let Some(parent) = dir.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut b = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    match b.create(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        r => r,
    }
}

/// Writes `bytes` to `path` through a temporary file in the same dir, so a
/// reader never sees half a file. The temporary file is owner-only (0600
/// on Unix) and the rename keeps that.
fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    let mut tmp = tempfile::Builder::new()
        .prefix(".jpserver-")
        .tempfile_in(dir)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path).map_err(|e| e.error)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info<'a>(root: &'a Path, token: Option<&'a str>) -> ServerInfo<'a> {
        ServerInfo {
            ip: "127.0.0.1",
            addr: "127.0.0.1:8890".parse().unwrap(),
            base_url: "/jupyter/",
            token,
            root_dir: Some(root),
            mounts: None,
            page: "lab",
            kernel_providers_socket: None,
            role: None,
            restart_in_place: false,
            started: "",
        }
    }

    #[test]
    fn the_json_has_jupyter_servers_keys() {
        let root = Path::new("/notebooks");
        let v = info(root, Some("abc")).to_json();
        let mut keys: Vec<&str> = v.as_object().unwrap().keys().map(|k| k.as_str()).collect();
        keys.sort_unstable();
        assert_eq!(
            keys,
            [
                "base_url",
                "ganymede_version",
                "hostname",
                "password",
                "pid",
                "port",
                "root_dir",
                "secure",
                "sock",
                "token",
                "url",
                "version"
            ]
        );
        assert_eq!(v["url"], "http://127.0.0.1:8890/jupyter/");
        assert_eq!(v["port"], 8890);
        assert_eq!(v["token"], "abc");
        assert_eq!(v["root_dir"], "/notebooks");
        assert!(v.get("mounts").is_none());
        assert_eq!(v["pid"], std::process::id());
        assert_eq!(info(root, None).to_json()["token"], "");
        assert!(
            v.get("kernel_providers_socket").is_none(),
            "the key is left out when there is no socket"
        );
    }

    #[test]
    fn multi_root_json_lists_mounts_and_omits_root_dir() {
        let mounts = [
            MountInfo {
                name: "Alpha",
                path: Path::new("/srv/alpha"),
            },
            MountInfo {
                name: "Work",
                path: Path::new("/srv/work"),
            },
        ];
        let i = ServerInfo {
            ip: "127.0.0.1",
            addr: "127.0.0.1:8890".parse().unwrap(),
            base_url: "/",
            token: Some("abc"),
            root_dir: None,
            mounts: Some(&mounts),
            page: "",
            kernel_providers_socket: None,
            role: None,
            restart_in_place: false,
            started: "",
        };
        let v = i.to_json();
        assert!(v.get("root_dir").is_none());
        assert_eq!(
            v["mounts"],
            json!([
                {"name": "Alpha", "path": "/srv/alpha"},
                {"name": "Work", "path": "/srv/work"},
            ])
        );
    }

    #[test]
    fn the_json_names_the_kernel_provider_socket_when_there_is_one() {
        let root = Path::new("/notebooks");
        let sock = Path::new("/run/user/501/jupyter/ganymede-kernels-12.sock");
        let mut i = info(root, Some("abc"));
        i.kernel_providers_socket = Some(sock);
        let v = i.to_json();
        assert_eq!(
            v["kernel_providers_socket"],
            sock.to_string_lossy().as_ref()
        );
    }

    #[test]
    fn the_json_records_role_only_when_set() {
        let root = Path::new("/notebooks");
        let mut i = info(root, Some("abc"));
        assert!(i.to_json().get("role").is_none());
        i.role = Some("background");
        assert_eq!(i.to_json()["role"], "background");
    }

    #[test]
    fn wildcard_and_ipv6_addresses_make_connectable_urls() {
        let root = Path::new("/");
        let mut i = info(root, None);
        i.ip = "0.0.0.0";
        assert_eq!(i.url(), "http://localhost:8890/jupyter/");
        i.ip = "::1";
        assert_eq!(i.url(), "http://[::1]:8890/jupyter/");
    }

    #[test]
    fn files_are_private_and_removed_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = dir.path().join("runtime");
        let pid = std::process::id();
        let json = runtime.join(format!("jpserver-{pid}.json"));
        // A file left by an earlier process with this pid is replaced.
        std::fs::create_dir(&runtime).unwrap();
        std::fs::write(&json, "stale").unwrap();

        let files = ServerInfoFiles::write(&runtime, &info(dir.path(), Some("a&b")));
        assert_eq!(files.paths().len(), 2);
        let v: Value = serde_json::from_slice(&std::fs::read(&json).unwrap()).unwrap();
        assert_eq!(v["token"], "a&b");
        let html =
            std::fs::read_to_string(runtime.join(format!("jpserver-{pid}-open.html"))).unwrap();
        assert!(
            html.contains("url=http://127.0.0.1:8890/jupyter/lab?token=a%26b\""),
            "{html}"
        );
        #[cfg(unix)]
        for p in files.paths() {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "{}", p.display());
        }
        drop(files);
        assert_eq!(std::fs::read_dir(&runtime).unwrap().count(), 0);
    }

    #[test]
    fn the_runtime_dir_is_created_owner_only() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = dir.path().join("a/runtime");
        let files = ServerInfoFiles::write(&runtime, &info(dir.path(), None));
        assert_eq!(files.paths().len(), 2);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&runtime).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700);
        }
    }

    #[test]
    fn rewrites_mounts_atomically_on_runtime_change() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = dir.path().join("runtime");
        let pid = std::process::id();
        let json_path = runtime.join(format!("jpserver-{pid}.json"));
        let initial = [MountInfo {
            name: "Alpha",
            path: Path::new("/srv/alpha"),
        }];
        let files = ServerInfoFiles::write(
            &runtime,
            &ServerInfo {
                ip: "127.0.0.1",
                addr: "127.0.0.1:8890".parse().unwrap(),
                base_url: "/",
                token: Some("tok"),
                root_dir: None,
                mounts: Some(&initial),
                page: "",
                kernel_providers_socket: None,
                role: None,
                restart_in_place: false,
                started: "",
            },
        );
        let updated = [
            MountInfo {
                name: "Alpha",
                path: Path::new("/srv/alpha"),
            },
            MountInfo {
                name: "Work",
                path: Path::new("/srv/work"),
            },
        ];
        files.rewrite_mounts(&updated);
        let v: Value = serde_json::from_slice(&std::fs::read(&json_path).unwrap()).unwrap();
        assert_eq!(
            v["mounts"],
            json!([
                {"name": "Alpha", "path": "/srv/alpha"},
                {"name": "Work", "path": "/srv/work"},
            ])
        );
        assert!(v.get("root_dir").is_none());
        assert_eq!(v["token"], "tok");
    }
}
