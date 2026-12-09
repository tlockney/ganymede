//! Server configuration: a TOML file, overridden by command line flags.
//! Unknown keys are an error, so a misspelt `token` cannot start a server
//! with a random token.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::PathBuf;

pub use ganymede_contents::MountSpec;

#[derive(Debug, Clone, Deserialize)]
#[serde(try_from = "RawConfig")]
pub struct Config {
    pub ip: String,
    pub port: u16,
    /// Empty string disables auth. Unset generates a random token.
    pub token: Option<String>,
    /// Key for signing login cookies, created on first start so browsers
    /// stay logged in across restarts. Defaults to `jupyter_cookie_secret`
    /// in the Jupyter runtime dir, the file `jupyter_server` uses.
    pub cookie_secret_file: Option<PathBuf>,
    /// Append server logs to this file instead of stderr. A leading `~/`
    /// expands to the user's home directory; missing parent directories are
    /// created (`0700` on Unix) and new files are created `0600` on Unix.
    pub log_file: Option<PathBuf>,
    /// Contents root. Defaults to the home directory of the user running
    /// the server ([`default_root_dir`]); the server refuses to start
    /// without one ([`require_root`]).
    pub root_dir: PathBuf,
    /// Named filesystem mounts for multi-root mode (`docs/multi-root.md`).
    /// `None` (the default) serves `root_dir` directly in single-root mode;
    /// `Some(mounts)` (including `Some(vec![])`) enables multi-root mode.
    /// Cannot be combined with an explicit `root_dir`.
    pub mounts: Option<Vec<MountSpec>>,
    /// Whether `root_dir` was set explicitly in config or CLI (as opposed to
    /// defaulted to `$HOME`). Used to reject combining explicit `root_dir`
    /// with `mounts` while allowing `mounts` alone.
    #[doc(hidden)]
    pub root_dir_explicit: bool,
    /// Checkpoints outside the root, for synced folders.
    pub checkpoint_dir: Option<PathBuf>,
    /// Where the notebook-signing key (`notebook_secret`) and the trusted
    /// signatures (`nbsignatures.db`) live. Defaults to the Jupyter data
    /// dir, so notebooks trusted by Jupyter are trusted here too
    /// (`NotebookNotary.data_dir`).
    pub notary_dir: Option<PathBuf>,
    /// Directory of static frontend assets served at `/`. When it is
    /// JupyterLab's static bundle (`share/jupyter/lab/static`), the server
    /// serves JupyterLab at `/lab` with its `/lab/api/*` endpoints instead.
    ///
    /// Unset, the newest JupyterLab installed by `ganymede lab install` is
    /// served, or `lab_version` if set; with none installed, only the API.
    pub static_dir: Option<PathBuf>,
    /// Extra response headers for files from a `static_dir` that isn't
    /// JupyterLab, keyed by path under `base_url`: `/kernel.html`, or
    /// `/assets/*` for every path starting with `/assets/`. None by
    /// default. For example, `Cross-Origin-Opener-Policy: same-origin` and
    /// `Cross-Origin-Embedder-Policy: require-corp` make a page
    /// cross-origin isolated, which `SharedArrayBuffer` needs.
    pub static_headers:
        std::collections::BTreeMap<String, std::collections::BTreeMap<String, String>>,
    /// The sources every response's `Content-Security-Policy` allows to
    /// frame it, as `frame-ancestors <sources>`. `'self'` by default, as
    /// `jupyter_server` sends; add an origin, such as
    /// `'self' https://portal.example.com`, to embed `/lab` in that site.
    pub frame_ancestors: String,
    /// Which installed JupyterLab to serve when `static_dir` is unset.
    pub lab_version: Option<String>,
    /// Extra directories of prebuilt JupyterLab extensions, searched before
    /// those from `ganymede lab extension install` and `labextensions` in
    /// the Jupyter data dirs.
    pub labextensions_paths: Vec<PathBuf>,
    /// Where frontend state is stored: `nbconfig/`, `lab/user-settings/`,
    /// `lab/workspaces/`. Defaults to `JUPYTER_CONFIG_DIR` or `~/.jupyter`.
    pub config_dir: Option<PathBuf>,
    /// Prefix for a reverse proxy, e.g. `/jupyter`.
    pub base_url: String,
    /// Extra kernelspec roots searched before the Jupyter data dirs.
    pub kernelspec_roots: Vec<PathBuf>,
    /// Reported as `default` in `/api/kernelspecs`.
    pub default_kernel: Option<String>,
    /// Shut down kernels idle this long with no clients. 0 disables.
    pub cull_idle_secs: u64,
    /// Restarts in a row after a kernel crashes before it is left dead
    /// (`KernelRestarter.restart_limit`). 0 never restarts.
    pub kernel_restart_limit: u32,
    /// Run kernels on this Jupyter server instead of locally, as
    /// `jupyter_server`'s `GatewayClient.url`: `http(s)://host[:port][/base]`.
    /// Kernelspecs come from it too; contents stay local.
    pub gateway_url: Option<String>,
    /// The gateway server's token (`GatewayClient.auth_token`).
    pub gateway_token: Option<String>,
    /// What to call the gateway in `/api/kernelspecs`, such as the
    /// machine's name. Defaults to the host in `gateway_url`; the URL's
    /// path, query and token are never reported.
    pub gateway_name: Option<String>,
    /// Seconds a new kernel has to answer.
    pub startup_timeout_secs: u64,
    /// Discard kernel processes' own stdout and stderr (not cell output,
    /// which reaches clients over iopub). Otherwise both go to stderr.
    pub quiet: bool,
    pub allow_origins: Vec<String>,
    /// Let listed origins send the login cookie
    /// (`Access-Control-Allow-Credentials: true`), as `jupyter_server`'s
    /// `allow_credentials`. Ignored when `allow_origins` contains `*`.
    pub allow_credentials: bool,
    /// Accept any `Host` header. Unset, it is on unless `ip` is a loopback
    /// address, as in `jupyter_server`.
    pub allow_remote_access: Option<bool>,
    /// Host names, or IP addresses, accepted besides loopback addresses
    /// while `allow_remote_access` is off.
    pub local_hostnames: Vec<String>,
    /// Trust `X-Forwarded-Proto` and `X-Scheme` from a reverse proxy, as
    /// `jupyter_server`'s `trust_xheaders`: login cookies sent over a
    /// proxied HTTPS request are marked `Secure`.
    pub trust_xheaders: bool,
    /// Largest request body accepted, in bytes. A notebook is saved in one
    /// request, so this caps its size. `jupyter_server`'s default: 512 MiB.
    pub max_body_size: u64,
    /// Serve `/api/terminals`, as `jupyter_server`'s `terminals_enabled`.
    /// A terminal is a shell as the user running the server, which the
    /// token already grants through kernels.
    pub terminals_enabled: bool,
    /// The command terminals run. Empty: `$SHELL` as a login shell, or
    /// `powershell.exe` on Windows.
    pub terminal_shell: Vec<String>,
    /// Language servers for `jupyterlab-lsp`, served at `/lsp/*`, keyed by
    /// name, in `jupyter-lsp`'s spec format: `argv`, `languages`,
    /// `mime_types`, `display_name`, `env`, `requires_documents_on_disk`,
    /// and any other field, passed to the frontend as it is. None by
    /// default; the routes answer 404 until one is configured.
    pub language_servers: std::collections::BTreeMap<String, ganymede_lsp::LanguageServerSpec>,
    /// Serve the MCP server for agents at `/mcp` (streamable HTTP), behind
    /// the token. Off by default, except for a server started with
    /// `--role background` when the config file has none of `mcp_enabled`,
    /// `mcp_read_only` and `mcp_no_execute` (see `mcp_unset`), which serves it
    /// with Edit and run (#1114).
    pub mcp_enabled: bool,
    /// The config file set none of `mcp_enabled`, `mcp_read_only` and
    /// `mcp_no_execute` (always true for `Config::default()`), so the
    /// background server's default applies: [`Config::apply_role`].
    pub mcp_unset: bool,
    /// `/mcp` reads notebooks only: no edits, no execution.
    pub mcp_read_only: bool,
    /// `/mcp` edits notebooks but runs no code.
    pub mcp_no_execute: bool,
    /// `/mcp` sends images in outputs to the model as image content.
    pub mcp_images: bool,
    /// A line for agents saying why `ganymede mcp` didn't join the Mac
    /// app's or the background server on this machine, so it runs a server
    /// of its own and notebooks open there are read-only here. `/mcp` adds it
    /// to `notebook_open` and to read-only refusals. Not read from the
    /// config file; `ganymede mcp` sets it.
    pub mcp_not_joined: Option<String>,
    /// A token `/mcp` accepts and no other route does, for agents: with
    /// the server's token an agent could also write contents, start
    /// kernels and change grants over REST. That holds only while the
    /// agent can't run code (`mcp_read_only` or `mcp_no_execute`): a cell
    /// can read the server's token from the server info file or config,
    /// and an agent reads any output that shows it.
    /// `/mcp` takes the server's token too. Unset or empty: none.
    pub mcp_token: Option<String>,
    /// Send crash reports to Sentry (docs/privacy.md). Off by default.
    /// Read by the `ganymede` binary, and only one built with its
    /// `crash-reporting` feature; `GANYMEDE_CRASH_REPORTING` overrides it.
    pub crash_reporting: bool,
    /// The host API for kernels (`docs/host-api.md`): what cell code may
    /// ask the server for. `[host] read` lists the API paths reads may
    /// reach; the root by default.
    pub host: crate::host::HostConfig,
    /// Tailnet identity in place of the token (`docs/security.md`).
    /// `[tailscale] allow` lists the logins let in; empty by default.
    pub tailscale: crate::tailscale::TailscaleConfig,
    /// Check GitHub for a newer release at start and every 24 hours, and
    /// report it at `GET /api/update` (#956). Off by default, so nothing is
    /// asked of anyone unless a person turns it on; `--check-for-updates`
    /// sets it. Only the `ganymede` binary can check, and a build of main
    /// is not checked.
    pub check_for_updates: bool,
    /// Take `PATH` from the user's login shell at start (`$SHELL -l -c
    /// 'printf %s "$PATH"'`), so kernels started by a launchd or systemd
    /// service find executables on the user's shell `PATH` (#999). Unix
    /// only (ignored with a warning on Windows); off by default.
    /// `--path-from-login-shell` sets it. Applied by the `ganymede` binary
    /// (`serve`, `lab`, `ui`) before the async runtime starts; an app
    /// embedding the server manages its own `PATH`.
    pub path_from_login_shell: bool,
    /// The kernel provider socket (`docs/kernel-provider.md`): a program
    /// of the same user registers kernelspecs and runs their kernels.
    /// Off by default.
    pub kernel_providers: KernelProvidersConfig,
    /// Optional server role label written as `"role"` in `jpserver-<pid>.json`
    /// (e.g. `background` for a LaunchAgent server, #1059). CLI-only
    /// (`--role`), never read from `ganymede.toml` so manual CLI servers sharing
    /// the config file do not inherit a service role.
    pub role: Option<String>,
}

/// `[kernel_providers]`: the socket in the Jupyter runtime dir that a
/// program of the same user connects to, to register kernelspecs and run
/// their kernels (#983). The design is `docs/kernel-provider.md`; the
/// frames are in `docs/embedding.md`.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct KernelProvidersConfig {
    /// Open the socket. Off by default: a server started by hand doesn't
    /// need it, and nothing listens that could be connected to. It also
    /// needs auth on, a Unix platform, and a runtime dir only this user
    /// can write.
    pub enabled: bool,
    /// Kernelspec names reserved for one program, each mapped to the
    /// macOS code requirement its process must meet (`csreq`, as
    /// `codesign -r` takes it). A name here can be registered only by a
    /// peer whose code signature satisfies the requirement; off macOS,
    /// or when the peer's signature can't be read or the requirement
    /// doesn't parse, it is refused to everyone. Names are lowercased, as
    /// `register` lowercases them. Empty by default.
    #[serde(deserialize_with = "lowercase_keys")]
    pub reserve: BTreeMap<String, String>,
}

/// A string map from the config with its keys lowercased: `reserve`'s
/// kernelspec names, which a provider may spell in any case.
fn lowercase_keys<'de, D>(deserializer: D) -> Result<BTreeMap<String, String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let map = BTreeMap::<String, String>::deserialize(deserializer)?;
    let mut out = BTreeMap::new();
    for (name, requirement) in map {
        let lower = name.to_lowercase();
        if out.contains_key(&lower) {
            return Err(serde::de::Error::custom(format!(
                "kernelspec {lower:?} is listed more than once, in different case"
            )));
        }
        out.insert(lower, requirement);
    }
    Ok(out)
}

/// The server's root when neither `--root-dir` nor `root_dir` is set: the
/// home directory of the user running the server, so a server started
/// from `/` by launchd or systemd does not expose the whole disk. `None`
/// without a usable home directory: the serve path refuses to start
/// ([`require_root`]).
pub fn default_root_dir() -> Option<PathBuf> {
    usable_home(dirs::home_dir())
}

/// `home` when it is a directory that isn't the filesystem root. The
/// canonical path is what decides, so `/.`, `//` and a symlink to `/`
/// don't count as homes; the original path is returned, so a normal home
/// is unchanged.
fn usable_home(home: Option<PathBuf>) -> Option<PathBuf> {
    home.filter(|h| h.is_dir() && usable_home_path(h, std::fs::canonicalize(h)))
}

/// Whether the directory `h`, whose canonical form is `canonical`, is
/// something other than the filesystem root, judged by `canonical` when
/// it can say. Windows' canonicalize can fail on some RAM-disk, virtual
/// and network volumes, where refusing a real home would be worse than
/// missing a `/` alias, so then the original path decides.
fn usable_home_path(h: &std::path::Path, canonical: std::io::Result<PathBuf>) -> bool {
    match canonical {
        Ok(canon) => canon.parent().is_some(),
        Err(_) => h.parent().is_some(),
    }
}

/// Whether `--root-dir` (`cli_root`), `--mount` / `--multi-root`
/// (`cli_multi_root`), or the config file's text (`file`, if one is read) sets
/// `root_dir` or `mounts`, so the default `$HOME` root is not used.
pub fn root_is_set(
    cli_root: Option<&std::path::Path>,
    cli_multi_root: bool,
    file: Option<&str>,
) -> bool {
    cli_root.is_some()
        || cli_multi_root
        || file.is_some_and(|t| {
            t.parse::<toml::Table>()
                .is_ok_and(|t| t.contains_key("root_dir") || t.contains_key("mounts"))
        })
}

/// Why the server can't start when the default root is in use (`root_set`
/// is false) and `home` isn't usable ([`usable_home`]); `None` when it
/// can. `home` is `dirs::home_dir()`'s answer.
fn no_usable_home_error(root_set: bool, home: Option<PathBuf>) -> Option<anyhow::Error> {
    if root_set || usable_home(home.clone()).is_some() {
        return None;
    }
    let detail = match &home {
        Some(h) => format!(" (home is \"{}\")", h.display()),
        None => " (HOME is unset)".to_string(),
    };
    Some(anyhow::anyhow!(
        "no usable home directory to serve{detail}; pass --root-dir <dir>, --mount <name>=<path>, or --multi-root, or set root_dir or mounts in the config file"
    ))
}

/// Refuses a default root that would be unsafe: with no usable home
/// directory (unset, missing, or `/`) and nothing setting `root_dir` or
/// `mounts`, the server exits with an error asking for `--root-dir` (or
/// multi-root flags) instead of serving the current directory. `root_set` is
/// whether `--root-dir`, `--mount`/`--multi-root`, or the config file's
/// `root_dir`/`mounts` set the root.
pub fn require_root(root_set: bool) -> anyhow::Result<()> {
    match no_usable_home_error(root_set, dirs::home_dir()) {
        Some(e) => Err(e),
        None => Ok(()),
    }
}

/// Intermediate deserialization form of [`Config`] that keeps `root_dir` as
/// `Option<PathBuf>` so explicit `root_dir` can be distinguished from the
/// `$HOME` default and rejected when combined with `mounts`.
#[derive(Deserialize)]
#[serde(default, deny_unknown_fields)]
struct RawConfig {
    ip: String,
    port: u16,
    token: Option<String>,
    cookie_secret_file: Option<PathBuf>,
    log_file: Option<PathBuf>,
    root_dir: Option<PathBuf>,
    mounts: Option<Vec<MountSpec>>,
    checkpoint_dir: Option<PathBuf>,
    notary_dir: Option<PathBuf>,
    static_dir: Option<PathBuf>,
    static_headers: BTreeMap<String, BTreeMap<String, String>>,
    frame_ancestors: String,
    lab_version: Option<String>,
    labextensions_paths: Vec<PathBuf>,
    config_dir: Option<PathBuf>,
    base_url: String,
    kernelspec_roots: Vec<PathBuf>,
    default_kernel: Option<String>,
    cull_idle_secs: u64,
    kernel_restart_limit: u32,
    gateway_url: Option<String>,
    gateway_token: Option<String>,
    gateway_name: Option<String>,
    startup_timeout_secs: u64,
    quiet: bool,
    allow_origins: Vec<String>,
    allow_credentials: bool,
    allow_remote_access: Option<bool>,
    local_hostnames: Vec<String>,
    trust_xheaders: bool,
    max_body_size: u64,
    terminals_enabled: bool,
    terminal_shell: Vec<String>,
    language_servers: BTreeMap<String, ganymede_lsp::LanguageServerSpec>,
    mcp_enabled: Option<bool>,
    mcp_read_only: bool,
    mcp_no_execute: bool,
    mcp_images: bool,
    mcp_token: Option<String>,
    crash_reporting: bool,
    host: crate::host::HostConfig,
    tailscale: crate::tailscale::TailscaleConfig,
    check_for_updates: bool,
    path_from_login_shell: bool,
    kernel_providers: KernelProvidersConfig,
}

impl Default for RawConfig {
    fn default() -> Self {
        RawConfig {
            ip: "127.0.0.1".into(),
            port: 8888,
            token: None,
            cookie_secret_file: None,
            log_file: None,
            root_dir: None,
            mounts: None,
            checkpoint_dir: None,
            notary_dir: None,
            static_dir: None,
            static_headers: Default::default(),
            frame_ancestors: crate::DEFAULT_FRAME_ANCESTORS.into(),
            lab_version: None,
            labextensions_paths: vec![],
            config_dir: None,
            base_url: "/".into(),
            kernelspec_roots: vec![],
            default_kernel: None,
            cull_idle_secs: 0,
            kernel_restart_limit: 5,
            gateway_url: None,
            gateway_token: None,
            gateway_name: None,
            startup_timeout_secs: 60,
            quiet: false,
            allow_origins: vec![],
            allow_credentials: false,
            allow_remote_access: None,
            local_hostnames: vec!["localhost".into()],
            trust_xheaders: false,
            max_body_size: 512 * 1024 * 1024,
            terminals_enabled: true,
            terminal_shell: vec![],
            language_servers: Default::default(),
            mcp_enabled: None,
            mcp_read_only: false,
            mcp_no_execute: false,
            mcp_images: false,
            mcp_token: None,
            crash_reporting: false,
            host: Default::default(),
            tailscale: Default::default(),
            check_for_updates: false,
            path_from_login_shell: false,
            kernel_providers: Default::default(),
        }
    }
}

impl TryFrom<RawConfig> for Config {
    type Error = String;

    fn try_from(raw: RawConfig) -> Result<Self, Self::Error> {
        if raw.root_dir.is_some() && raw.mounts.is_some() {
            return Err("cannot set both `root_dir` and `mounts`".into());
        }
        if let Some(mounts) = &raw.mounts {
            ganymede_contents::validate_mount_specs_syntax(mounts).map_err(|e| e.to_string())?;
        }
        let root_dir_explicit = raw.root_dir.is_some();
        let root_dir = match raw.root_dir {
            Some(dir) => dir,
            None if raw.mounts.is_some() => PathBuf::new(),
            None => default_root_dir().unwrap_or_else(|| PathBuf::from(".")),
        };
        Ok(Config {
            ip: raw.ip,
            port: raw.port,
            token: raw.token,
            cookie_secret_file: raw.cookie_secret_file,
            log_file: raw.log_file,
            root_dir,
            mounts: raw.mounts,
            root_dir_explicit,
            checkpoint_dir: raw.checkpoint_dir,
            notary_dir: raw.notary_dir,
            static_dir: raw.static_dir,
            static_headers: raw.static_headers,
            frame_ancestors: raw.frame_ancestors,
            lab_version: raw.lab_version,
            labextensions_paths: raw.labextensions_paths,
            config_dir: raw.config_dir,
            base_url: raw.base_url,
            kernelspec_roots: raw.kernelspec_roots,
            default_kernel: raw.default_kernel,
            cull_idle_secs: raw.cull_idle_secs,
            kernel_restart_limit: raw.kernel_restart_limit,
            gateway_url: raw.gateway_url,
            gateway_token: raw.gateway_token,
            gateway_name: raw.gateway_name,
            startup_timeout_secs: raw.startup_timeout_secs,
            quiet: raw.quiet,
            allow_origins: raw.allow_origins,
            allow_credentials: raw.allow_credentials,
            allow_remote_access: raw.allow_remote_access,
            local_hostnames: raw.local_hostnames,
            trust_xheaders: raw.trust_xheaders,
            max_body_size: raw.max_body_size,
            terminals_enabled: raw.terminals_enabled,
            terminal_shell: raw.terminal_shell,
            language_servers: raw.language_servers,
            mcp_unset: raw.mcp_enabled.is_none() && !raw.mcp_read_only && !raw.mcp_no_execute,
            mcp_enabled: raw.mcp_enabled.unwrap_or(false),
            mcp_read_only: raw.mcp_read_only,
            mcp_no_execute: raw.mcp_no_execute,
            mcp_images: raw.mcp_images,
            mcp_not_joined: None,
            mcp_token: raw.mcp_token,
            crash_reporting: raw.crash_reporting,
            host: raw.host,
            tailscale: raw.tailscale,
            check_for_updates: raw.check_for_updates,
            path_from_login_shell: raw.path_from_login_shell,
            kernel_providers: raw.kernel_providers,
            role: None,
        })
    }
}

impl Default for Config {
    fn default() -> Self {
        Config {
            ip: "127.0.0.1".into(),
            port: 8888,
            token: None,
            cookie_secret_file: None,
            log_file: None,
            // The serve path refuses this case before the root is used
            // (`require_root`); the embedded server passes a root itself.
            root_dir: default_root_dir().unwrap_or_else(|| PathBuf::from(".")),
            mounts: None,
            root_dir_explicit: false,
            checkpoint_dir: None,
            notary_dir: None,
            static_dir: None,
            static_headers: Default::default(),
            frame_ancestors: crate::DEFAULT_FRAME_ANCESTORS.into(),
            lab_version: None,
            labextensions_paths: vec![],
            config_dir: None,
            base_url: "/".into(),
            kernelspec_roots: vec![],
            default_kernel: None,
            cull_idle_secs: 0,
            kernel_restart_limit: 5,
            gateway_url: None,
            gateway_token: None,
            gateway_name: None,
            startup_timeout_secs: 60,
            quiet: false,
            allow_origins: vec![],
            allow_credentials: false,
            allow_remote_access: None,
            local_hostnames: vec!["localhost".into()],
            trust_xheaders: false,
            max_body_size: 512 * 1024 * 1024,
            terminals_enabled: true,
            terminal_shell: vec![],
            language_servers: Default::default(),
            mcp_enabled: false,
            mcp_unset: true,
            mcp_read_only: false,
            mcp_no_execute: false,
            mcp_images: false,
            mcp_not_joined: None,
            mcp_token: None,
            crash_reporting: false,
            host: Default::default(),
            tailscale: Default::default(),
            check_for_updates: false,
            path_from_login_shell: false,
            kernel_providers: Default::default(),
            role: None,
        }
    }
}

impl Config {
    pub fn from_toml(text: &str) -> Result<Self, toml::de::Error> {
        toml::from_str(text)
    }

    /// Sets the server's role (`--role`), and with it the background
    /// server's default: `/mcp` on, with Edit and run, unless the config
    /// file set `mcp_enabled` (so `mcp_enabled = false` keeps it off) or
    /// `mcp_read_only` or `mcp_no_execute`. Any other role, or none, changes
    /// nothing: MCP stays off unless configured (#1114).
    pub fn apply_role(&mut self, role: String) {
        if role == "background" && self.mcp_unset {
            self.mcp_enabled = true;
        }
        self.role = Some(role);
    }

    /// `allow_remote_access`, or whether `ip` listens beyond loopback:
    /// `jupyter_server`'s default. Off when unset and `[tailscale] allow`
    /// is set, which needs the `Host` check.
    pub fn allow_remote_access(&self) -> bool {
        if let Some(v) = self.allow_remote_access {
            return v;
        }
        if !self.tailscale.allow.is_empty() {
            return false;
        }
        if self.ip.is_empty() {
            return true;
        }
        if let Ok(addr) = self.ip.parse::<std::net::IpAddr>() {
            return !addr.is_loopback();
        }
        use std::net::ToSocketAddrs;
        match (self.ip.as_str(), self.port).to_socket_addrs() {
            Ok(addrs) => addrs.into_iter().any(|a| !a.ip().is_loopback()),
            Err(_) => true,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{no_usable_home_error, root_is_set, usable_home, usable_home_path, Config};
    use std::path::PathBuf;

    /// `/mcp` is on for `--role background` when the config file doesn't
    /// decide, off when it says `mcp_enabled = false`, and off for another
    /// role or none (#1114).
    #[test]
    fn the_background_role_serves_mcp_unless_the_config_decides() {
        let mcp_after = |toml: &str, role: Option<&str>| {
            let mut cfg = Config::from_toml(toml).unwrap();
            if let Some(r) = role {
                cfg.apply_role(r.into());
            }
            (cfg.mcp_enabled, cfg.mcp_read_only, cfg.mcp_no_execute)
        };
        assert_eq!(mcp_after("", Some("background")), (true, false, false));
        assert_eq!(
            mcp_after("port = 1\n", Some("background")),
            (true, false, false)
        );
        let mut cfg = Config::default();
        cfg.apply_role("background".into());
        assert!(cfg.mcp_enabled && cfg.role.as_deref() == Some("background"));
        // An explicit key decides, either way.
        assert!(!mcp_after("mcp_enabled = false", Some("background")).0);
        assert!(mcp_after("mcp_enabled = true", Some("background")).0);
        // The restricting keys without `mcp_enabled` keep today's behavior.
        assert_eq!(
            mcp_after("mcp_read_only = true", Some("background")),
            (false, true, false)
        );
        assert_eq!(
            mcp_after("mcp_no_execute = true", Some("background")),
            (false, false, true)
        );
        // Another role, or none, leaves it off.
        assert!(!mcp_after("", Some("ci")).0);
        assert!(!mcp_after("", None).0);
        assert!(mcp_after("mcp_enabled = true", None).0);
    }

    #[test]
    fn a_usable_home_is_a_directory_that_is_not_the_filesystem_root() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(
            usable_home(Some(home.path().into())),
            Some(home.path().into())
        );

        assert!(usable_home(None).is_none());
        assert!(usable_home(Some(home.path().join("missing"))).is_none());

        let file = home.path().join("file");
        std::fs::write(&file, "x").unwrap();
        assert!(usable_home(Some(file)).is_none());
    }

    /// `/.` and `//` canonicalize to `/`, and `/` is no one's home.
    #[test]
    fn the_filesystem_root_is_not_a_usable_home() {
        for root in ["/", "/.", "//"] {
            assert!(usable_home(Some(PathBuf::from(root))).is_none(), "{root}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_symlink_to_the_filesystem_root_is_not_a_usable_home() {
        let home = tempfile::tempdir().unwrap();
        let link = home.path().join("root-link");
        std::os::unix::fs::symlink("/", &link).unwrap();
        assert!(
            usable_home(Some(link.clone())).is_none(),
            "{}",
            link.display()
        );
    }

    /// Where canonicalize fails, the original path decides: a real home is
    /// kept, and `/` is still refused.
    #[test]
    fn an_uncanonicalizable_path_falls_back_to_the_original() {
        fn no_canonical_path() -> std::io::Result<PathBuf> {
            Err(std::io::Error::other("no canonical path on this volume"))
        }
        let home = tempfile::tempdir().unwrap();
        assert!(usable_home_path(home.path(), no_canonical_path()));
        assert!(!usable_home_path(
            std::path::Path::new("/"),
            no_canonical_path()
        ));
    }

    #[test]
    fn the_default_root_is_refused_without_a_usable_home() {
        let home = tempfile::tempdir().unwrap();
        let file = home.path().join("file");
        std::fs::write(&file, "x").unwrap();
        for bad in [
            None,
            Some(home.path().join("missing")),
            Some(file),
            Some("/".into()),
        ] {
            let e = no_usable_home_error(false, bad.clone())
                .unwrap_or_else(|| panic!("no error for {bad:?}"));
            let message = e.to_string();
            assert!(message.contains("--root-dir"), "{message}");
            assert!(message.contains("no usable home directory"), "{message}");
        }
        // The home that is no home is named in the message.
        let e = no_usable_home_error(false, Some("/".into())).unwrap();
        assert!(e.to_string().contains("home is \"/\""), "{e}");
        // A usable home, or a root someone set, is fine.
        assert!(no_usable_home_error(false, Some(home.path().into())).is_none());
        assert!(no_usable_home_error(true, None).is_none());
        assert!(no_usable_home_error(true, Some("/".into())).is_none());
    }

    #[test]
    fn the_root_is_set_by_the_flag_or_the_file_key() {
        use std::path::Path;
        assert!(!root_is_set(None, false, None));
        assert!(!root_is_set(None, false, Some("port = 0\n")));
        assert!(!root_is_set(None, false, Some("# root_dir = \"/x\"\n")));
        assert!(root_is_set(
            None,
            false,
            Some("port = 0\nroot_dir = \"/x\"\n")
        ));
        assert!(root_is_set(None, false, Some("mounts = []\n")));
        assert!(root_is_set(
            None,
            false,
            Some("[[mounts]]\nname = \"Work\"\npath = \"/x\"\n")
        ));
        assert!(root_is_set(None, true, None));
        assert!(root_is_set(Some(Path::new("/y")), false, None));
        assert!(root_is_set(
            Some(Path::new("/y")),
            false,
            Some("port = 0\n")
        ));
    }

    #[test]
    fn a_config_without_root_dir_gets_the_default_and_one_with_it_keeps_it() {
        let bare = Config::from_toml("port = 0\n").unwrap();
        assert_eq!(bare.root_dir, Config::default().root_dir);
        assert!(!bare.root_dir_explicit);
        assert!(bare.mounts.is_none());

        let explicit = Config::from_toml("root_dir = \"/x\"\n").unwrap();
        assert_eq!(explicit.root_dir, PathBuf::from("/x"));
        assert!(explicit.root_dir_explicit);
    }

    #[test]
    fn mounts_parse_and_conflict_with_explicit_root_dir() {
        let cfg = Config::from_toml(
            r#"
[[mounts]]
name = "Ganymede"
path = "/srv/ganymede"

[[mounts]]
name = "Work"
path = "/srv/work"
read_only = true
"#,
        )
        .unwrap();
        assert!(!cfg.root_dir_explicit);
        let mounts = cfg.mounts.unwrap();
        assert_eq!(mounts.len(), 2);
        assert_eq!(mounts[0].name, "Ganymede");
        assert_eq!(mounts[0].path, PathBuf::from("/srv/ganymede"));
        assert!(!mounts[0].read_only);
        assert_eq!(mounts[1].name, "Work");
        assert_eq!(mounts[1].path, PathBuf::from("/srv/work"));
        assert!(mounts[1].read_only);

        // Empty mounts list enables multi-root mode without root_dir.
        let empty = Config::from_toml("mounts = []\n").unwrap();
        assert_eq!(empty.mounts, Some(vec![]));
        assert!(!empty.root_dir_explicit);

        // Explicit root_dir + mounts fails cleanly (both TOML and JSON).
        let err = Config::from_toml(
            "root_dir = \"/srv/nb\"\n[[mounts]]\nname = \"A\"\npath = \"/srv/a\"\n",
        )
        .unwrap_err();
        assert!(err.to_string().contains("root_dir"), "{err}");

        let err = Config::from_toml("root_dir = \"/srv/nb\"\nmounts = []\n").unwrap_err();
        assert!(err.to_string().contains("root_dir"), "{err}");

        let err: Result<Config, _> =
            serde_json::from_str(r#"{"root_dir": "/srv/nb", "mounts": []}"#);
        assert!(err.unwrap_err().to_string().contains("root_dir"));

        // JSON with only mounts succeeds.
        let from_json: Config = serde_json::from_str(r#"{"mounts": []}"#).unwrap();
        assert_eq!(from_json.mounts, Some(vec![]));

        // Unknown field inside [[mounts]] is rejected.
        assert!(
            Config::from_toml("[[mounts]]\nname = \"A\"\npath = \"/a\"\nreadonly = true\n")
                .is_err()
        );

        // Invalid or case-colliding mount names are rejected.
        assert!(Config::from_toml("[[mounts]]\nname = \".hidden\"\npath = \"/a\"\n").is_err());
        assert!(Config::from_toml(
            "[[mounts]]\nname = \"Work\"\npath = \"/a\"\n[[mounts]]\nname = \"work\"\npath = \"/b\"\n"
        )
        .is_err());
    }

    #[test]
    fn toml_sets_keys_and_defaults_the_rest() {
        let cfg = Config::from_toml(
            "port = 0\ntoken = \"x\"\ncull_idle_secs = 30\nallow_origins = [\"https://a\"]\n",
        )
        .unwrap();
        assert_eq!(cfg.port, 0);
        assert_eq!(cfg.token.as_deref(), Some("x"));
        assert_eq!(cfg.cull_idle_secs, 30);
        assert_eq!(cfg.allow_origins, ["https://a"]);
        assert_eq!(cfg.ip, "127.0.0.1");
        assert_eq!(cfg.startup_timeout_secs, 60);
        assert!(!cfg.quiet);
    }

    #[test]
    fn language_servers_are_tables_in_jupyter_lsp_format() {
        let cfg = Config::from_toml(
            r#"
[language_servers.pyright]
argv = ["pyright-langserver", "--stdio"]
languages = ["python"]
mime_types = ["text/x-python"]
env = { NODE_OPTIONS = "${HOME}" }
workspace_configuration = { "python.analysis.typeCheckingMode" = "strict" }

[language_servers.off]
"#,
        )
        .unwrap();
        let p = &cfg.language_servers["pyright"];
        assert_eq!(p.argv, ["pyright-langserver", "--stdio"]);
        assert_eq!(p.languages, ["python"]);
        assert_eq!(p.env["NODE_OPTIONS"], "${HOME}");
        assert!(p.requires_documents_on_disk);
        assert_eq!(
            p.extra["workspace_configuration"]["python.analysis.typeCheckingMode"],
            "strict"
        );
        assert!(cfg.language_servers["off"].argv.is_empty());
        assert!(Config::default().language_servers.is_empty());
    }

    #[test]
    fn static_headers_are_tables_by_path() {
        let cfg = Config::from_toml(
            r#"
[static_headers."/kernel.html"]
Cross-Origin-Opener-Policy = "same-origin"
Cross-Origin-Embedder-Policy = "require-corp"
"#,
        )
        .unwrap();
        let k = &cfg.static_headers["/kernel.html"];
        assert_eq!(k["Cross-Origin-Opener-Policy"], "same-origin");
        assert_eq!(k["Cross-Origin-Embedder-Policy"], "require-corp");
        assert!(Config::default().static_headers.is_empty());
    }

    #[test]
    fn kernel_providers_is_a_table_off_by_default() {
        assert!(!Config::default().kernel_providers.enabled);
        let cfg = Config::from_toml("[kernel_providers]\nenabled = true\n").unwrap();
        assert!(cfg.kernel_providers.enabled);
        // Unknown keys in the table are an error, as at the top level.
        assert!(Config::from_toml("[kernel_providers]\nenabeld = true\n").is_err());
    }

    /// A reservation's name is lowercased on load, as `register`
    /// lowercases the names it is given; empty by default.
    #[test]
    fn kernel_provider_reservations_are_lowercased() {
        assert!(Config::default().kernel_providers.reserve.is_empty());
        let cfg =
            Config::from_toml("[kernel_providers]\nreserve = { \"CDP-Browser\" = \"always\" }\n")
                .unwrap();
        assert_eq!(cfg.kernel_providers.reserve["cdp-browser"], "always");
        assert_eq!(cfg.kernel_providers.reserve.len(), 1);
        // Two spellings of one name would leave one requirement silently.
        let err = Config::from_toml(
            "[kernel_providers]\nreserve = { \"CDP-Browser\" = \"always\", \"cdp-browser\" = \"never\" }\n",
        )
        .unwrap_err();
        assert!(err.to_string().contains("more than once"), "{err}");
    }

    #[test]
    fn unknown_keys_are_rejected() {
        let err = Config::from_toml("port = 0\ntokn = \"x\"\n").unwrap_err();
        assert!(err.to_string().contains("tokn"), "{err}");
        assert!(Config::from_toml("cull_idle_sec = 30").is_err());
    }

    #[test]
    fn wrong_types_are_rejected() {
        assert!(Config::from_toml("port = \"8888\"").is_err());
    }

    #[test]
    fn remote_access_defaults_to_whether_ip_is_loopback() {
        let with_ip = |ip: &str| Config {
            ip: ip.into(),
            ..Config::default()
        };
        assert!(!with_ip("127.0.0.1").allow_remote_access());
        assert!(!with_ip("::1").allow_remote_access());
        assert!(!with_ip("localhost").allow_remote_access());
        assert!(with_ip("0.0.0.0").allow_remote_access());
        assert!(with_ip("").allow_remote_access());
        assert!(with_ip("192.168.1.10").allow_remote_access());
        let mut cfg = with_ip("0.0.0.0");
        cfg.allow_remote_access = Some(false);
        assert!(!cfg.allow_remote_access());
        // Tailnet identity needs the Host check, so it stays on.
        let mut cfg = with_ip("100.64.0.1");
        cfg.tailscale.allow = vec!["me@example.com".into()];
        assert!(!cfg.allow_remote_access());
        cfg.allow_remote_access = Some(true);
        assert!(cfg.allow_remote_access());
    }
}
