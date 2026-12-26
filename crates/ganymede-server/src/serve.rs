//! Running the server: flags, config, startup, and shutdown. Shared by
//! `ganymede serve`, `ganymede mcp`, and the apps (`ganymede-ffi`).

use crate::combined::Kernels;
use crate::config::Config;
use crate::AppState;
use anyhow::{Context, Result};
use ganymede_api::{KernelManager, KernelManagerConfig, SessionManager, TransportFactory};
use ganymede_contents::{FsContents, FsOptions, MountSpec, MultiRootContents, Notary};
use ganymede_kernel_host::{FsKernelspecs, KernelspecSource, Provisioner, RegisteredKernels};
use ganymede_lsp::{LspConfig, LspManager};
use ganymede_terminals::{TerminalConfig, TerminalManager};
use std::future::IntoFuture;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

/// Command line flags. Each overrides the config file's setting.
#[derive(Debug, Clone, Default, clap::Args)]
pub struct ServeArgs {
    /// TOML config file. Default: `ganymede.toml` in Ganymede's config
    /// dir (`$XDG_CONFIG_HOME/ganymede`, else `~/.config/ganymede`;
    /// `%APPDATA%\ganymede` on Windows), if it exists.
    #[arg(long)]
    pub config: Option<PathBuf>,
    /// Log level: trace, debug, info, warn or error (`WARNING` and
    /// `CRITICAL` as in Jupyter). Overrides -v and `RUST_LOG`.
    #[arg(long, value_name = "LEVEL", value_parser = parse_log_level)]
    pub log_level: Option<tracing::Level>,
    /// Append the log to this file instead of writing it to stderr. A
    /// leading `~/` expands to the home directory; missing parent
    /// directories are created (`0700` on Unix) and new files are `0600`.
    /// Pass an empty string to override `log_file` in the config file.
    #[arg(long, value_name = "FILE", value_parser = log_file_value_parser())]
    pub log_file: Option<PathBuf>,
    /// Address to listen on. Default 127.0.0.1; a non-loopback address
    /// also turns on --allow-remote-access.
    #[arg(long)]
    pub ip: Option<String>,
    /// 0 picks a free port; the URL printed on stdout has it.
    #[arg(long)]
    pub port: Option<u16>,
    /// Auth token. Pass an empty string to disable auth.
    #[arg(long)]
    pub token: Option<String>,
    /// Directory served as the contents root. Default: your home
    /// directory; without a usable one (unset, missing, or `/`) the
    /// server won't start and asks for this flag.
    #[arg(long)]
    pub root_dir: Option<PathBuf>,
    /// Named folder to mount under the virtual root (`NAME=PATH`). Repeatable.
    /// Enables multi-root mode; cannot be combined with `--root-dir` or
    /// `root_dir` in the config file.
    #[arg(long, value_name = "NAME=PATH", value_parser = parse_mount_arg)]
    pub mount: Vec<MountSpec>,
    /// Start in multi-root mode with a read-only virtual root (even with no
    /// `--mount` flags). Cannot be combined with `--root-dir` or `root_dir`
    /// in the config file.
    #[arg(long)]
    pub multi_root: bool,
    /// Directory with the notebook-signing key and trusted signatures;
    /// see `notary_dir` in the config file.
    #[arg(long)]
    pub notary_dir: Option<PathBuf>,
    /// Static assets to serve; JupyterLab's `share/jupyter/lab/static`
    /// serves it at `/lab`. Defaults to the newest installed with
    /// `ganymede lab install`.
    #[arg(long)]
    pub static_dir: Option<PathBuf>,
    /// Installed JupyterLab version to serve when --static-dir is not given.
    #[arg(long, value_name = "VERSION")]
    pub lab_version: Option<String>,
    /// Extra directory of prebuilt JupyterLab extensions, searched before
    /// those from `ganymede lab extension install`. Repeatable.
    #[arg(long)]
    pub labextensions_path: Vec<PathBuf>,
    /// Frontend state directory; see `config_dir` in the config file.
    #[arg(long)]
    pub config_dir: Option<PathBuf>,
    /// Extra kernelspec roots (directories holding `kernels/`), searched
    /// before the Jupyter data dirs. Repeatable.
    #[arg(long, value_name = "DIR")]
    pub kernelspec_root: Vec<PathBuf>,
    /// Kernelspec reported as the default, which new notebooks start.
    #[arg(long, value_name = "NAME")]
    pub default_kernel: Option<String>,
    /// Shut down kernels idle this many seconds with no clients
    /// connected. 0 (the default) never does.
    #[arg(long, value_name = "SECS")]
    pub cull_idle_secs: Option<u64>,
    /// Restart a kernel that crashes, up to this many times in a row,
    /// before leaving it dead. Default 5; 0 never restarts.
    #[arg(long, value_name = "N")]
    pub kernel_restart_limit: Option<u32>,
    /// Run kernels on this Jupyter server (`http(s)://host[:port][/base]`)
    /// instead of locally.
    #[arg(long, value_name = "URL", env = "JUPYTER_GATEWAY_URL")]
    pub gateway_url: Option<String>,
    /// Token for --gateway-url.
    #[arg(
        long,
        value_name = "TOKEN",
        env = "JUPYTER_GATEWAY_AUTH_TOKEN",
        hide_env_values = true
    )]
    pub gateway_token: Option<String>,
    /// What to call the gateway in /api/kernelspecs, such as the machine's
    /// name. Default: the URL's host.
    #[arg(long, value_name = "NAME")]
    pub gateway_name: Option<String>,
    /// Prefix for a reverse proxy, e.g. `/jupyter`.
    #[arg(long)]
    pub base_url: Option<String>,
    /// Keep checkpoints here instead of `.ipynb_checkpoints` in the root.
    #[arg(long)]
    pub checkpoint_dir: Option<PathBuf>,
    /// Key file for signing login cookies; see `cookie_secret_file` in the
    /// config file.
    #[arg(long)]
    pub cookie_secret_file: Option<PathBuf>,
    /// An origin allowed to make requests besides the server's own.
    /// Repeatable.
    #[arg(long, value_name = "ORIGIN")]
    pub allow_origin: Vec<String>,
    /// Let pages on the --allow-origin origins use the login cookie, by
    /// sending `Access-Control-Allow-Credentials: true`. Ignored with `*`.
    #[arg(long)]
    pub allow_credentials: bool,
    /// Accept requests whose `Host` is not a loopback address or a name in
    /// `local_hostnames`. On by default when --ip is not loopback.
    #[arg(long)]
    pub allow_remote_access: bool,
    /// Serve the MCP server for agents at `/mcp`, behind the token; see
    /// `ganymede mcp`.
    #[arg(long)]
    pub mcp: bool,
    /// Check GitHub for a newer release at start and every 24 hours, and
    /// report it at `GET /api/update`. Off by default; see
    /// `check_for_updates` in the config file.
    #[arg(long)]
    pub check_for_updates: bool,
    /// Take `PATH` from the user's login shell at start, for services
    /// launched with a minimal `PATH` such as launchd (Unix only). Off by
    /// default; see `path_from_login_shell` in the config file.
    #[arg(long)]
    pub path_from_login_shell: bool,
    /// Optional server role tag written as `"role"` in `jpserver-<pid>.json`
    /// (for example `--role background` for a managed background service).
    /// Omitted from the info file when unset.
    #[arg(long, value_name = "ROLE", value_parser = parse_role)]
    pub role: Option<String>,
}

/// The file name looked for in [`ganymede_config_dir`] when `--config`
/// is not given.
pub const DEFAULT_CONFIG_FILE: &str = "ganymede.toml";

/// Ganymede's config dir, which holds [`DEFAULT_CONFIG_FILE`]:
/// `$GANYMEDE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/ganymede`, else
/// `~/.config/ganymede`, on Linux and macOS; `$GANYMEDE_CONFIG_DIR`, else
/// `%APPDATA%\ganymede`, on Windows.
pub fn ganymede_config_dir() -> Option<PathBuf> {
    let platform = if cfg!(windows) {
        dirs::config_dir()
    } else {
        None
    };
    config_dir_from(
        std::env::var_os("GANYMEDE_CONFIG_DIR"),
        std::env::var_os("XDG_CONFIG_HOME"),
        dirs::home_dir(),
        platform,
    )
}

/// [`ganymede_config_dir`] from its inputs. `platform` is the OS's config
/// dir where it isn't XDG's (Windows), else `None`.
fn config_dir_from(
    ganymede: Option<std::ffi::OsString>,
    xdg: Option<std::ffi::OsString>,
    home: Option<PathBuf>,
    platform: Option<PathBuf>,
) -> Option<PathBuf> {
    if let Some(d) = ganymede.filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(d));
    }
    if let Some(p) = platform {
        return Some(p.join("ganymede"));
    }
    // The XDG spec ignores a relative value.
    match xdg.map(PathBuf::from) {
        Some(x) if x.is_absolute() => Some(x.join("ganymede")),
        _ => home.map(|h| h.join(".config").join("ganymede")),
    }
}

/// The default config file, as [`find_default_config`] finds it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DefaultConfig {
    /// The file to read, if any.
    pub path: Option<PathBuf>,
    /// Said once when the file is, or would have been, the old one in the
    /// Jupyter config dir.
    pub warning: Option<String>,
}

/// The default config file: [`DEFAULT_CONFIG_FILE`] in `dir` when it
/// exists, else in `legacy_dir` (the Jupyter config dir, where earlier
/// releases read it), with a warning to move it.
pub fn find_default_config(dir: Option<&Path>, legacy_dir: Option<&Path>) -> DefaultConfig {
    let new = dir.map(|d| d.join(DEFAULT_CONFIG_FILE));
    let old = legacy_dir
        .map(|d| d.join(DEFAULT_CONFIG_FILE))
        .filter(|p| p.is_file() && !same_file(Some(p), new.as_deref()));
    let shown = |p: &Option<PathBuf>| {
        p.as_deref()
            .map_or("Ganymede's config dir".to_string(), |p| {
                p.display().to_string()
            })
    };
    match (new.clone().filter(|p| p.is_file()), old) {
        (Some(path), Some(old)) => DefaultConfig {
            path: Some(path),
            warning: Some(format!(
                "ignoring {}: the config file is now {}",
                old.display(),
                shown(&new)
            )),
        },
        (Some(path), None) => DefaultConfig {
            path: Some(path),
            warning: None,
        },
        (None, Some(old)) => DefaultConfig {
            warning: Some(format!(
                "reading {}, from the Jupyter config dir; move it to {}, where Ganymede looks first",
                old.display(),
                shown(&new)
            )),
            path: Some(old),
        },
        (None, None) => DefaultConfig::default(),
    }
}

/// Whether `a` and `b` name one file, through symlinks too.
fn same_file(a: Option<&Path>, b: Option<&Path>) -> bool {
    let canon = |p: &Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    match (a, b) {
        (Some(a), Some(b)) => canon(a) == canon(b),
        _ => false,
    }
}

/// [`find_default_config`] in [`ganymede_config_dir`], then the Jupyter
/// config dir.
pub fn default_config() -> DefaultConfig {
    find_default_config(
        ganymede_config_dir().as_deref(),
        Some(&ganymede_kernel_host::kernelspec::jupyter_config_dir()),
    )
}

impl ServeArgs {
    /// The config file, if any, with these flags applied on top. Without
    /// `--config`, [`default_config`] is read when there is one.
    pub fn into_config(self) -> Result<Config> {
        let default = if self.config.is_some() {
            None
        } else {
            let d = default_config();
            if let Some(w) = &d.warning {
                tracing::warn!("{w}");
            }
            d.path
        };
        self.into_config_with(default)
    }

    /// [`ServeArgs::into_config`], reading `default` when `--config` is
    /// not given.
    pub fn into_config_with(self, default: Option<PathBuf>) -> Result<Config> {
        let cli = self;
        let path = cli.config.clone().or(default);
        let mut file_text = None;
        let mut cfg = match &path {
            Some(p) => {
                tracing::info!("reading config from {}", p.display());
                let text = std::fs::read_to_string(p)
                    .with_context(|| format!("reading {}", p.display()))?;
                let cfg = Config::from_toml(&text)
                    .with_context(|| format!("config file {}", p.display()))?;
                file_text = Some(text);
                cfg
            }
            None => Config::default(),
        };
        let cli_multi_root = cli.multi_root || !cli.mount.is_empty();
        let has_explicit_root = cfg.root_dir_explicit || cli.root_dir.is_some();
        let has_mounts = cfg.mounts.is_some() || cli_multi_root;
        if has_explicit_root && has_mounts {
            anyhow::bail!(
                "cannot combine root_dir / --root-dir with mounts / --mount / --multi-root"
            );
        }
        crate::config::require_root(crate::config::root_is_set(
            cli.root_dir.as_deref(),
            cli_multi_root,
            file_text.as_deref(),
        ))?;
        if let Some(v) = cli.ip {
            cfg.ip = v;
        }
        if let Some(v) = cli.port {
            cfg.port = v;
        }
        if let Some(v) = cli.token {
            cfg.token = Some(v);
        }
        if let Some(v) = cli.root_dir {
            cfg.root_dir = v;
            cfg.root_dir_explicit = true;
        }
        if cli_multi_root {
            cfg.mounts.get_or_insert_with(Vec::new).extend(cli.mount);
        }
        if let Some(mounts) = &cfg.mounts {
            ganymede_contents::validate_mount_specs_syntax(mounts)?;
        }
        if let Some(v) = cli.notary_dir {
            cfg.notary_dir = Some(v);
        }
        if let Some(v) = cli.static_dir {
            cfg.static_dir = Some(v);
        }
        if let Some(v) = cli.lab_version {
            cfg.lab_version = Some(v);
        }
        if let Some(v) = cli.default_kernel {
            cfg.default_kernel = Some(v);
        }
        if let Some(v) = cli.cull_idle_secs {
            cfg.cull_idle_secs = v;
        }
        if let Some(v) = cli.kernel_restart_limit {
            cfg.kernel_restart_limit = v;
        }
        if let Some(v) = cli.gateway_url {
            cfg.gateway_url = Some(v);
        }
        if let Some(v) = cli.gateway_token {
            cfg.gateway_token = Some(v);
        }
        if let Some(v) = cli.gateway_name {
            cfg.gateway_name = Some(v);
        }
        if let Some(v) = cli.config_dir {
            cfg.config_dir = Some(v);
        }
        if let Some(v) = cli.base_url {
            cfg.base_url = v;
        }
        if let Some(v) = cli.checkpoint_dir {
            cfg.checkpoint_dir = Some(v);
        }
        if let Some(v) = cli.cookie_secret_file {
            cfg.cookie_secret_file = Some(v);
        }
        if let Some(v) = cli.log_file {
            cfg.log_file = (!v.as_os_str().is_empty()).then_some(v);
        }
        cfg.allow_origins.extend(cli.allow_origin);
        if cli.allow_credentials {
            cfg.allow_credentials = true;
        }
        if cli.allow_remote_access {
            cfg.allow_remote_access = Some(true);
        }
        if cli.mcp {
            cfg.mcp_enabled = true;
        }
        if cli.check_for_updates {
            cfg.check_for_updates = true;
        }
        if cli.path_from_login_shell {
            cfg.path_from_login_shell = true;
        }
        if let Some(role) = cli.role {
            cfg.apply_role(role);
        }
        cfg.kernelspec_roots.extend(cli.kernelspec_root);
        cfg.labextensions_paths.extend(cli.labextensions_path);

        Ok(cfg)
    }
}

/// Validates `--role <ROLE>`: 1..=64 ASCII `[A-Za-z0-9_-]` characters.
fn parse_role(s: &str) -> std::result::Result<String, String> {
    if s.is_empty() || s.len() > 64 {
        return Err("role must be 1 to 64 characters long".into());
    }
    if !s
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(format!(
            "role {s:?} may contain only ASCII letters, digits, '-' and '_'"
        ));
    }
    Ok(s.to_owned())
}

/// Parse `--mount NAME=PATH` into a [`MountSpec`].
fn parse_mount_arg(s: &str) -> std::result::Result<MountSpec, String> {
    let Some((name, path)) = s.split_once('=') else {
        return Err(format!("{s:?}: expected NAME=PATH"));
    };
    ganymede_contents::validate_mount_name(name).map_err(|e| e.to_string())?;
    if path.is_empty() {
        return Err(format!("{s:?}: mount path must not be empty"));
    }
    Ok(MountSpec {
        name: name.to_owned(),
        path: PathBuf::from(path),
        read_only: false,
    })
}

/// Accepts any path for `--log-file`, including `""` (which overrides a
/// config file's `log_file` back to stderr) and non-UTF-8 Unix paths.
fn log_file_value_parser() -> impl clap::builder::TypedValueParser<Value = PathBuf> {
    use clap::builder::TypedValueParser;
    clap::builder::OsStringValueParser::new().map(PathBuf::from)
}

/// `--log-level`: tracing's names and numbers, plus Python logging's
/// `WARNING` and `CRITICAL`, which Jupyter's `--log-level` takes.
fn parse_log_level(s: &str) -> std::result::Result<tracing::Level, String> {
    match s.to_ascii_lowercase().as_str() {
        "warning" => Ok(tracing::Level::WARN),
        "critical" => Ok(tracing::Level::ERROR),
        l => l
            .parse()
            .map_err(|_| format!("{s:?} is not one of trace, debug, info, warn, error")),
    }
}

/// The log filter for a server at `level`: kernel transport noise off,
/// and HTTP internals kept at info when debugging.
pub fn log_filter(level: tracing::Level) -> String {
    if level >= tracing::Level::DEBUG {
        format!("{level},zeromq=error,hyper=info,h2=info").to_lowercase()
    } else {
        format!("{level},zeromq=error").to_lowercase()
    }
}

/// Expands a leading `~` or `~/` against `home`. Leaves `~user/...` and
/// non-leading `~` untouched. Fails when `path` starts with `~` and `home`
/// is missing or empty.
pub fn expand_home(path: &Path, home: Option<&Path>) -> Result<PathBuf> {
    let Ok(rest) = path.strip_prefix("~") else {
        return Ok(path.to_path_buf());
    };
    let Some(home) = home.filter(|h| !h.as_os_str().is_empty()) else {
        anyhow::bail!("cannot expand {}: no home directory is set", path.display());
    };
    if rest.as_os_str().is_empty() {
        Ok(home.to_path_buf())
    } else {
        Ok(home.join(rest))
    }
}

/// The log file for a server run: `--log-file` when given, else `log_file`
/// from `--config` or `default_config_path`. An empty path means stderr (so
/// `--log-file ""` overrides a config file's `log_file`). A missing or
/// invalid config file yields `None` here so `into_config` reports it after
/// logging is initialized.
fn resolve_log_file(args: &ServeArgs, default_config_path: Option<&Path>) -> Option<PathBuf> {
    let path = match &args.log_file {
        Some(path) => Some(path.clone()),
        None => {
            let config_path = args.config.as_deref().or(default_config_path)?;
            let text = std::fs::read_to_string(config_path).ok()?;
            Config::from_toml(&text).ok()?.log_file
        }
    };
    path.filter(|p| !p.as_os_str().is_empty())
}

/// Whether [`open_log_file`] would manage `path`, without creating anything:
/// a file that is there is opened for appending; else the nearest directory
/// that is there must be one to make things in.
fn check_log_file(path: &Path, home: Option<&Path>) -> Result<()> {
    let path = expand_home(path, home)?;
    let cannot = || format!("log file {}", path.display());
    match std::fs::metadata(&path) {
        Ok(_) => {
            std::fs::OpenOptions::new()
                .append(true)
                .open(&path)
                .with_context(cannot)?;
            return Ok(());
        }
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e).with_context(cannot),
        Err(_) => {}
    }
    // A bare file name is in the current directory.
    let parent = path
        .ancestors()
        .skip(1)
        .find(|p| p.as_os_str().is_empty() || p.symlink_metadata().is_ok())
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    if !parent.is_dir() {
        anyhow::bail!("{}: {} is not a directory", cannot(), parent.display());
    }
    #[cfg(all(unix, feature = "subprocess"))]
    if !ganymede_kernel_host::handoff::can_create_in(parent) {
        anyhow::bail!("{}: {} is not writable", cannot(), parent.display());
    }
    Ok(())
}

/// Whether an address configured for a restarted server can be bound, when it
/// is not the one the running server is configured with: that one it holds
/// already, and passes on.
fn check_bind(ip: &str, port: u16, running: (&str, u16)) -> Result<()> {
    if (ip, port) == running {
        return Ok(());
    }
    match std::net::TcpListener::bind((ip, port)) {
        Ok(_) => Ok(()),
        // It may be the running server that is in the way, as when `ip`
        // goes from loopback to every address on the same port: it closes
        // its socket before the new one is bound.
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && overlaps((ip, port), running) => {
            Ok(())
        }
        Err(e) => Err(e).with_context(|| format!("binding {ip}:{port}")),
    }
}

/// Whether a socket on `a` keeps one on `b` from being bound.
fn overlaps(a: (&str, u16), b: (&str, u16)) -> bool {
    use std::net::ToSocketAddrs;
    let addresses = |(ip, port): (&str, u16)| {
        (ip, port)
            .to_socket_addrs()
            .map(|a| a.map(|a| a.ip()).collect::<Vec<_>>())
            .unwrap_or_default()
    };
    if a.1 != b.1 || a.1 == 0 {
        return false;
    }
    let (a, b) = (addresses(a), addresses(b));
    a.iter().any(|a| {
        b.iter()
            .any(|b| a == b || a.is_unspecified() || b.is_unspecified())
    })
}

/// The log file `args` and the config file name, if any.
fn configured_log_file(args: &ServeArgs) -> Option<PathBuf> {
    if args.log_file.is_some() {
        resolve_log_file(args, None)
    } else {
        let default = default_config().path;
        resolve_log_file(args, default.as_deref())
    }
}

/// [`check_startup`], and what only a server taking over from a running one
/// needs (#1307): that the log file can be opened, and that the address can
/// be bound when it is not `running`, the `--ip` and `--port` that server is
/// configured with; and that it would serve what that one does, `serving`.
/// It changes nothing.
pub fn check_takeover(
    cfg: &Config,
    args: &ServeArgs,
    running: (&str, u16),
    serving: &crate::restart::Served,
) -> Result<()> {
    if served(&checked_startup(cfg)?.root_mode) != *serving {
        anyhow::bail!(
            "the root directory or mounts changed, which a restart in place can't take: \
             a full restart is needed (stop the server, then start it again)"
        );
    }
    if let Some(path) = configured_log_file(args) {
        check_log_file(&path, dirs::home_dir().as_deref())?;
    }
    check_bind(&cfg.ip, cfg.port, running)
}

/// Opens `path` for appending after expanding a leading `~/`, creating
/// missing parent directories (`0700` on Unix) and creating new files with
/// mode `0600` on Unix.
fn open_log_file(path: &Path, home: Option<&Path>) -> Result<std::fs::File> {
    let path = expand_home(path, home)?;
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        if !parent.is_dir() {
            let mut builder = std::fs::DirBuilder::new();
            builder.recursive(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            builder
                .create(parent)
                .with_context(|| format!("creating log directory {}", parent.display()))?;
        }
    }
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .open(&path)
        .with_context(|| format!("log file {}", path.display()))
}

/// Install the global tracing subscriber. The filter is `--log-level`'s
/// when given, else `RUST_LOG`, else `default_filter`; the log goes to
/// `--log-file` or `log_file` from the config file (appended, no colors)
/// when set, else stderr. `args` is `None` for commands that do not serve.
pub fn init_logging(default_filter: &str, args: Option<&ServeArgs>) -> Result<()> {
    init_logging_with(default_filter, args, None)
}

/// A layer that sees events beside the log output, such as a crash
/// reporter's. It gets every event its own filter lets through, not only
/// those the log filter does.
pub type ExtraLayer =
    Box<dyn tracing_subscriber::Layer<tracing_subscriber::Registry> + Send + Sync>;

/// [`init_logging`], plus `extra` beside the log output.
pub fn init_logging_with(
    default_filter: &str,
    args: Option<&ServeArgs>,
    extra: Option<ExtraLayer>,
) -> Result<()> {
    use tracing_subscriber::fmt::writer::BoxMakeWriter;
    use tracing_subscriber::prelude::*;
    use tracing_subscriber::EnvFilter;
    let filter = match args.and_then(|a| a.log_level) {
        Some(level) => EnvFilter::new(log_filter(level)),
        None => EnvFilter::try_from_default_env().unwrap_or_else(|_| default_filter.into()),
    };
    let log_path = args.and_then(configured_log_file);
    let (writer, ansi) = match log_path {
        Some(path) => {
            let file = open_log_file(&path, dirs::home_dir().as_deref())?;
            (BoxMakeWriter::new(std::sync::Mutex::new(file)), false)
        }
        None => (BoxMakeWriter::new(std::io::stderr), true),
    };
    let log = tracing_subscriber::fmt::layer()
        .with_writer(writer)
        .with_ansi(ansi)
        .with_filter(filter);
    tracing_subscriber::registry().with(extra).with(log).init();
    Ok(())
}

/// Called with the printed URL once the port is bound.
pub type OnListening = Box<dyn FnOnce(&str) + Send>;

/// Called with the printed URL and the `jpserver-<pid>-open.html` this
/// server wrote (`None` when it wrote none) once the port is bound.
pub type OnOpenPage = Box<dyn FnOnce(&str, Option<&Path>) + Send>;

/// How the binary finds the latest release (#956): it answers the
/// version, such as `0.19.0`, and does the HTTP itself, so this crate
/// brings no HTTP client. `ganymede serve`, `ganymede lab` and
/// `ganymede ui` give one; an app embedding the server gives none, and
/// never checks.
pub type UpdateCheck = Arc<dyn Fn() -> anyhow::Result<String> + Send + Sync>;

/// Whether a server's rooms lock their files in the Jupyter runtime
/// dir, so the first server with a room open on a notebook owns it and
/// another server's room on the same file is read-only (#272,
/// `room_lock.rs`). Every server locks, embedded ones included (#966):
/// the Mac app's server and a `ganymede serve` on one notebook can't
/// both autosave it. Only iOS locks nothing, which its app asks for
/// through [`Startup::room_locks`].
#[derive(Default, Clone, Copy, PartialEq, Eq)]
pub enum RoomLocks {
    /// Lock in the Jupyter runtime dir's `ganymede-rooms/`.
    #[default]
    RuntimeDir,
    /// Take no locks: two servers' rooms on one file both autosave it.
    Off,
}

/// What `ganymede lab` asks of [`run_with`] beyond `ganymede serve`.
#[derive(Default)]
pub struct Startup {
    /// Ports after the configured one to try while it is taken, like
    /// `jupyter_server`'s `port_retries`.
    pub port_retries: u16,
    /// Fail instead of serving only the API when there is no JupyterLab,
    /// and print the URL of `/lab` rather than of the root.
    pub require_lab: bool,
    pub on_listening: Option<OnListening>,
    /// Like `on_listening`, also given the redirect page, so a browser can
    /// be opened without the token in its arguments.
    pub on_open_page: Option<OnOpenPage>,
    /// Stop on a message here instead of on Ctrl-C or SIGTERM, and print
    /// nothing to stdout: how an app embedding the server runs it.
    pub stop: Option<tokio::sync::mpsc::Receiver<()>>,
    /// Whether the server's rooms lock their files in the Jupyter
    /// runtime dir ([`RoomLocks`]). On, as for `ganymede serve`, unless
    /// an embedding app turns it off; only iOS does (#966).
    pub room_locks: RoomLocks,
    /// Where kernelspecs come from, instead of the config's kernelspec
    /// dirs: an app listing the kernels it runs itself.
    pub kernelspecs: Option<Arc<dyn KernelspecSource>>,
    /// How kernels start, instead of as subprocesses.
    pub provisioner: Option<Arc<dyn Provisioner>>,
    /// How the server talks to kernels, instead of over ZeroMQ.
    pub transports: Option<Arc<dyn TransportFactory>>,
    /// Kernels the app runs itself and registers (#266), listed after
    /// the others (the gateway's, or those the fields above give) and in
    /// place of one of the same name.
    pub registered: Option<Arc<RegisteredKernels>>,
    /// The machines mounted under `/machines/{id}/`, kept by the app so
    /// it can add and remove them while the server runs (#894).
    pub machines: Option<Arc<crate::mount::Machines>>,
    /// The named filesystem mounts on a multi-root server, kept by the app so
    /// it can attach, detach, and list mounts while the server runs.
    pub mounts: Option<Arc<crate::mounts::MountRegistry>>,
    /// Told of each write the server makes of a file, with the file's
    /// stamp before and after (#916), kept by the app so it can set and
    /// replace its function while the server runs. Nothing is reported
    /// unless the contents are a local directory.
    pub write_observer: Option<Arc<crate::write_observer::WriteObserver>>,
    /// How to find the latest release for the update check (#956). `None`
    /// — an app's server, or `ganymede mcp`'s — never checks and asks no
    /// one anything; `ganymede serve`, `lab` and `ui` give one and turn
    /// the check on with `check_for_updates`.
    pub update_check: Option<UpdateCheck>,
    /// The version this build is, as `ganymede --version` prints it:
    /// `0.18.0`, or `0.18.0+main.<commit>` for a build of main, which the
    /// update check reads to leave those builds alone (#956). `None` — an
    /// app's server, or `ganymede mcp`'s — is this crate's version, which
    /// is what a release build has.
    pub running_version: Option<String>,
    /// How to restart this process in place (#1307), which `ganymede
    /// serve` alone gives. `None`: `POST /api/server/restart` answers 501.
    pub restart: Option<crate::restart::InPlace>,
    /// What the image before this one's `exec` handed on
    /// ([`crate::restart::resume_from_env`]): kernels to adopt, and the
    /// token and listening socket to go on with.
    #[cfg(all(unix, feature = "subprocess"))]
    pub resume: Option<crate::restart::Resume>,
}

#[cfg(feature = "subprocess")]
fn default_provisioner() -> Result<Arc<dyn Provisioner>> {
    Ok(Arc::new(
        ganymede_kernel_host::SubprocessProvisioner::default(),
    ))
}

#[cfg(not(feature = "subprocess"))]
fn default_provisioner() -> Result<Arc<dyn Provisioner>> {
    anyhow::bail!("no kernel provisioner: built without `subprocess` and none given")
}

/// Where kernels run when `gateway_url` is set: the gateway's, and what
/// `/api/kernelspecs` says about it. Only a build with the `gateway`
/// feature makes one.
#[cfg_attr(not(feature = "gateway"), allow(dead_code))]
struct Remote {
    kernels: Kernels,
    /// The gateway's last refresh, for the API's `gateway`.
    status: Option<Arc<dyn ganymede_api::GatewayStatus>>,
}

/// Whether `cfg` runs kernels on another server (`gateway_url` is set).
pub fn gateway_configured(cfg: &Config) -> bool {
    cfg.gateway_url.as_deref().is_some_and(|u| !u.is_empty())
}

/// What `/api/kernelspecs` reports about the gateway: its name, which is
/// `gateway_name` or else the URL's host (never its path, query or token),
/// and whether its last refresh reached it.
#[cfg(feature = "gateway")]
struct RemoteStatus {
    gateway: Arc<ganymede_gateway::Gateway>,
    name: String,
}

#[cfg(feature = "gateway")]
impl ganymede_api::GatewayStatus for RemoteStatus {
    fn gateway_status(&self) -> ganymede_api::GatewayModel {
        let status = self.gateway.status();
        ganymede_api::GatewayModel {
            name: self.name.clone(),
            reachable: status.reachable,
            error: status.error,
        }
    }
}

/// `gateway_url`'s kernels, refreshing its kernelspecs every minute (every
/// 15 seconds while it isn't answering).
#[cfg(feature = "gateway")]
fn gateway(cfg: &Config) -> Result<Option<Remote>> {
    let Some(url) = cfg
        .gateway_url
        .as_deref()
        .filter(|_| gateway_configured(cfg))
    else {
        return Ok(None);
    };
    let g = Arc::new(ganymede_gateway::Gateway::new(
        url,
        cfg.gateway_token.clone(),
    )?);
    g.refresh_every(Duration::from_secs(60));
    let name = cfg
        .gateway_name
        .clone()
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| g.host().to_string());
    let status = Arc::new(RemoteStatus {
        gateway: g.clone(),
        name,
    });
    // Without its query, which can hold the token.
    tracing::info!(
        "kernels run on the gateway at {}",
        url.split('?').next().unwrap_or(url)
    );
    Ok(Some(Remote {
        kernels: (g.clone(), g.clone(), g),
        status: Some(status),
    }))
}

#[cfg(not(feature = "gateway"))]
fn gateway(cfg: &Config) -> Result<Option<Remote>> {
    if gateway_configured(cfg) {
        anyhow::bail!("gateway_url is set, but this build has no `gateway` feature");
    }
    Ok(None)
}

/// This machine's own kernels, to list beside a gateway's: those an app
/// supplies, else the build's defaults. None when this build can't run a
/// kernel here at all (no `zmq` or `subprocess`, and no app to run one), so
/// a build such as the iPad's lists only the gateway's, as before.
fn local_kernels(startup: &Startup, cfg: &Config) -> Option<Kernels> {
    let provisioner = match &startup.provisioner {
        Some(p) => p.clone(),
        None => default_provisioner().ok()?,
    };
    let transports = match &startup.transports {
        Some(t) => t.clone(),
        None => default_transports().ok()?,
    };
    let specs = match &startup.kernelspecs {
        Some(s) => s.clone(),
        None => Arc::new(FsKernelspecs::discover(cfg.kernelspec_roots.clone())),
    };
    Some((specs, provisioner, transports))
}

#[cfg(feature = "zmq")]
fn default_transports() -> Result<Arc<dyn TransportFactory>> {
    Ok(Arc::new(ganymede_api::ZmqTransportFactory))
}

#[cfg(not(feature = "zmq"))]
fn default_transports() -> Result<Arc<dyn TransportFactory>> {
    anyhow::bail!("no kernel transport factory: built without `zmq` and none given")
}

/// The notary for `dir`, else for the Jupyter data dir. When neither can
/// hold a key, notebooks are signed for this process only.
pub fn notary(dir: Option<PathBuf>) -> Notary {
    let dir = dir.or_else(ganymede_kernel_host::kernelspec::jupyter_user_data_dir);
    let opened = match &dir {
        Some(d) => Notary::open(d).map_err(|e| format!("{}: {e}", d.display())),
        None => Err("no Jupyter data dir".to_string()),
    };
    opened.unwrap_or_else(|e| {
        tracing::warn!("notebook trust is per-process: {e}");
        Notary::ephemeral().expect("the OS provides random bytes")
    })
}

/// The contents a server on `root` serves: the files, with every save
/// keeping its file's host grant (#767). The server, an embedded host
/// and the tests all build it here, so none can leave the grants out.
pub fn contents_for(
    root: &std::path::Path,
    options: FsOptions,
    collab: &Arc<crate::collab::Collab>,
) -> anyhow::Result<Arc<dyn ganymede_contents::Contents>> {
    Ok(collab.stamping(Arc::new(FsContents::new(root, options)?)))
}

/// Document rooms' file ids for `root`, kept in the Jupyter data dir's
/// `ganymede_file_ids.db` when there is one.
pub fn file_ids(root: &std::path::Path) -> ganymede_contents::FileIds {
    match file_ids_db() {
        Some(db) => ganymede_contents::FileIds::open(&db, root),
        None => ganymede_contents::FileIds::in_memory(),
    }
}

/// The file id database [`file_ids`] keeps, shared by every root.
pub fn file_ids_db() -> Option<std::path::PathBuf> {
    Some(ganymede_kernel_host::kernelspec::jupyter_user_data_dir()?.join("ganymede_file_ids.db"))
}

/// The host API without a listener (`docs/host-api.md`): how
/// `ganymede execute` answers its kernels' calls. API paths are relative
/// to `root_dir`; the grants are a notebook's own, kept with the file ids
/// for `root_dir` as `ganymede grant` keeps them, over `cfg.host`. Kernels
/// it starts are only the runs its kernels ask for (`notebooks.run`),
/// from `cfg.kernelspec_roots`.
pub struct LocalHost {
    api: Arc<crate::host::HostApi>,
    responder: Arc<dyn ganymede_host::Responder>,
    state: AppState,
}

impl LocalHost {
    /// The state its host API answers from, for tests of routes.
    #[cfg(test)]
    pub(crate) fn state(&self) -> AppState {
        self.state.clone()
    }

    pub fn new(cfg: &Config, root_dir: &Path) -> Result<Self> {
        let root_dir = root_dir
            .canonicalize()
            .with_context(|| format!("root dir {}", root_dir.display()))?;
        let kernels = Arc::new(KernelManager::new(
            Arc::new(FsKernelspecs::discover(cfg.kernelspec_roots.clone())),
            default_provisioner()?,
            default_transports()?,
            KernelManagerConfig {
                startup_timeout: Duration::from_secs(cfg.startup_timeout_secs),
                quiet: cfg.quiet,
                restart_limit: 0,
                root_dir: root_dir.clone(),
                ..Default::default()
            },
        ));
        // The same file ids as a server on this root and `ganymede
        // grant`, so a notebook's own grant applies here too.
        let collab = Arc::new(crate::collab::Collab::new(
            file_ids(&root_dir),
            Some(root_dir.clone()),
        ));
        let state = AppState {
            sessions: Arc::new(SessionManager::new(kernels.clone())),
            kernels: kernels.clone(),
            contents: contents_for(&root_dir, FsOptions::default(), &collab)?,
            token: None,
            cookie_secret: Arc::from(&[][..]),
            allow_origins: Vec::new(),
            allow_credentials: false,
            allow_remote_access: false,
            local_hostnames: Vec::new(),
            trust_xheaders: false,
            tailnet_allow: Arc::from([]),
            tailnet_whois: None,
            tailnet_seen: Default::default(),
            max_body_size: 0,
            base_url: "/".into(),
            config_dir: cfg
                .config_dir
                .clone()
                .unwrap_or_else(ganymede_kernel_host::kernelspec::jupyter_config_dir),
            lab: None,
            static_dir: None,
            static_headers: Arc::new([]),
            frame_ancestors: crate::frame_ancestors_directive("'self'")?,
            collab,
            // The host API has no events socket: nothing subscribes, and
            // writes are reported to no one.
            write_observer: Default::default(),
            terminals: None,
            lsp: None,
            mcp: None,
            metrics: Default::default(),
            host: Arc::new(cfg.host.clone()),
            machines: Default::default(),
            mounts: Default::default(),
            registered: None,
            // `ganymede grant`'s host API asks no one anything.
            update: Default::default(),
            conns: Default::default(),
            restart: Default::default(),
        };
        let api = Arc::new(crate::host::HostApi::new(state.clone(), &cfg.host));
        let responder: Arc<dyn ganymede_host::Responder> = api.clone();
        kernels.set_host(&responder, env!("CARGO_PKG_VERSION"));
        Ok(LocalHost {
            api,
            responder,
            state,
        })
    }

    /// Answer `session`'s calls as the kernel of `notebook`, an API path,
    /// for as long as the link is kept.
    pub fn attach(
        &self,
        session: &ganymede_kernel_host::KernelSession,
        notebook: Option<String>,
    ) -> LocalHostLink {
        let kernel_id = uuid::Uuid::new_v4().simple().to_string();
        self.api.pin(&kernel_id, notebook);
        let link = ganymede_host::attach(
            session,
            ganymede_host::Caller {
                kernel_id: kernel_id.clone(),
            },
            self.responder.clone(),
            env!("CARGO_PKG_VERSION"),
        );
        LocalHostLink {
            api: self.api.clone(),
            kernel_id,
            _link: link,
        }
    }

    /// Stop any run kernels still going.
    pub async fn shutdown(&self) {
        self.state.kernels.shutdown_all().await;
    }
}

/// One kernel's host comm from [`LocalHost::attach`]. Dropping it stops
/// answering and forgets the kernel.
pub struct LocalHostLink {
    api: Arc<crate::host::HostApi>,
    kernel_id: String,
    _link: ganymede_host::HostLink,
}

impl Drop for LocalHostLink {
    fn drop(&mut self) {
        self.api.unpin(&self.kernel_id);
    }
}

/// Serve until Ctrl-C, then shut down every kernel. Prints the URL, with
/// its token, as the only line on stdout, and writes `jpserver-<pid>.json`
/// in the runtime dir for as long as it serves.
pub async fn run(cfg: Config) -> Result<()> {
    run_with(cfg, Startup::default()).await
}

/// `--base-url` without its trailing slash and with a leading one, as
/// `jupyter_server` adds it: `jupyter` serves under `/jupyter/`, and `/`
/// or an empty value is the root (an empty string here).
fn normalize_base_url(base_url: &str) -> String {
    let base = base_url.trim_matches('/');
    if base.is_empty() {
        String::new()
    } else {
        format!("/{base}")
    }
}

/// Whether `[tailscale]` makes sense with the rest of `cfg`: `run_with`
/// refuses to start otherwise. With `whois` on, the tailnet address the
/// server listens on.
pub fn check_tailscale(cfg: &Config) -> Result<Option<std::net::IpAddr>> {
    cfg.tailscale.validate().map_err(anyhow::Error::msg)?;
    if !cfg.tailscale.allow.is_empty() && cfg.token.as_deref() == Some("") {
        anyhow::bail!(
            "[tailscale] allow has no effect with auth off (token = \"\"): set a token, or \
             leave allow empty"
        );
    }
    if !cfg.tailscale.allow.is_empty() && cfg.allow_remote_access() {
        anyhow::bail!(
            "[tailscale] allow needs the Host check: leave allow_remote_access off \
             (add the tailnet name to local_hostnames instead)"
        );
    }
    // `whois` needs the server on exactly its tailnet address: on any
    // other, or on all of them, addresses in the tailnet ranges could come
    // from elsewhere, and the server couldn't tell its own address (which
    // local processes connect from) from a peer's.
    if !(cfg.tailscale.whois && !cfg.tailscale.allow.is_empty()) {
        return Ok(None);
    }
    let ip = cfg
        .ip
        .parse::<std::net::IpAddr>()
        .ok()
        .filter(|ip| crate::tailscale::is_tailnet_addr(*ip));
    match ip {
        Some(ip) => Ok(Some(ip)),
        None => anyhow::bail!(
            "[tailscale] whois needs ip set to this machine's tailnet address \
             (`tailscale ip -4`), not {:?}",
            cfg.ip
        ),
    }
}

/// Dynamic root resolver backed by [`MultiRootContents`] for kernels
/// ([`ganymede_api::KernelRootResolver`]) and terminals
/// ([`ganymede_terminals::TerminalRootResolver`]).
pub struct MultiRootResolver {
    multi: Arc<MultiRootContents>,
}

impl MultiRootResolver {
    pub fn new(multi: Arc<MultiRootContents>) -> Self {
        Self { multi }
    }

    fn first_mount_root(&self) -> Option<PathBuf> {
        self.multi.mounts().first().map(|m| m.root().to_path_buf())
    }
}

impl ganymede_api::KernelRootResolver for MultiRootResolver {
    fn resolve_cwd(&self, path: Option<&str>) -> ganymede_api::Result<PathBuf> {
        if let Some(raw) = path {
            let norm = ganymede_contents::normalize_api_path(raw);
            if !norm.is_empty() {
                let (first, rel) = norm.split_once('/').unwrap_or((&norm, ""));
                if let Some(mount) = self.multi.mounts().iter().find(|m| m.name() == first) {
                    return Ok(ganymede_contents::kernel_cwd(mount.root(), rel));
                }
            }
        }
        self.first_mount_root()
            .ok_or_else(|| ganymede_api::ApiError::bad_request("no mounts are registered"))
    }
}

impl ganymede_terminals::TerminalRootResolver for MultiRootResolver {
    fn resolve(
        &self,
        cwd: Option<&str>,
    ) -> ganymede_terminals::Result<ganymede_terminals::ResolvedTerminalRoot> {
        let Some(raw) = cwd.filter(|c| !c.is_empty()) else {
            let root = self.first_mount_root().ok_or_else(|| {
                ganymede_terminals::Error::BadRequest("no mounts are registered".into())
            })?;
            return Ok(ganymede_terminals::ResolvedTerminalRoot {
                cwd: root.clone(),
                server_root: root,
            });
        };

        let norm = ganymede_contents::normalize_api_path(raw);
        if norm.is_empty() {
            let root = self.first_mount_root().ok_or_else(|| {
                ganymede_terminals::Error::BadRequest("no mounts are registered".into())
            })?;
            return Ok(ganymede_terminals::ResolvedTerminalRoot {
                cwd: root.clone(),
                server_root: root,
            });
        }

        let raw_path = Path::new(raw);
        if raw_path.is_absolute() {
            // 1. Existing OS directory: accept only when its canonical target lies
            //    inside an active mount; reject paths outside active mounts.
            if let Ok(real) = std::fs::canonicalize(raw_path) {
                if real.is_dir() {
                    if let Some(mount) = self
                        .multi
                        .mounts()
                        .iter()
                        .find(|m| real.starts_with(m.root()))
                    {
                        return Ok(ganymede_terminals::ResolvedTerminalRoot {
                            cwd: real,
                            server_root: mount.root().to_path_buf(),
                        });
                    }
                    return Err(ganymede_terminals::Error::BadRequest(format!(
                        "cwd {raw:?} is outside active mounts"
                    )));
                }
            }
        }

        // 2. Virtual mount path (`"<mount>"` or `"<mount>/<rel>"`, with optional leading `/`).
        let (first, rel) = norm.split_once('/').unwrap_or((&norm, ""));
        if let Some(mount) = self.multi.mounts().iter().find(|m| m.name() == first) {
            let resolved = ganymede_contents::kernel_cwd(mount.root(), rel);
            return Ok(ganymede_terminals::ResolvedTerminalRoot {
                cwd: resolved,
                server_root: mount.root().to_path_buf(),
            });
        }

        // 3. Explicit absolute OS path that did not match any active mount -> 400.
        if raw_path.is_absolute() {
            return Err(ganymede_terminals::Error::BadRequest(format!(
                "cwd {raw:?} is outside active mounts"
            )));
        }

        // 4. Unrecognized relative path falls back to the first active mount (or 400 if empty).
        let root = self.first_mount_root().ok_or_else(|| {
            ganymede_terminals::Error::BadRequest("no mounts are registered".into())
        })?;
        Ok(ganymede_terminals::ResolvedTerminalRoot {
            cwd: root.clone(),
            server_root: root,
        })
    }
}

/// Where the contents come from.
enum RootMode {
    Single { root_dir: PathBuf },
    Multi { multi: Arc<MultiRootContents> },
}

/// What [`preflight`] found.
struct Preflight {
    /// [`check_tailscale`]'s answer.
    whois_own: Option<std::net::IpAddr>,
    root_mode: RootMode,
    static_headers: Vec<crate::static_headers::StaticHeaders>,
    frame_ancestors: axum::http::HeaderValue,
    static_dir: Option<PathBuf>,
}

/// The start-up checks that change nothing, which [`run_with`] makes before
/// anything else and [`check_startup`] makes without starting.
fn preflight(cfg: &Config, fs_options: &FsOptions) -> Result<Preflight> {
    if cfg.root_dir_explicit && cfg.mounts.is_some() {
        anyhow::bail!("cannot set both root_dir and mounts");
    }
    let whois_own = check_tailscale(cfg)?;
    let root_mode = match &cfg.mounts {
        None => {
            let root_dir = cfg
                .root_dir
                .canonicalize()
                .with_context(|| format!("root dir {}", cfg.root_dir.display()))?;
            RootMode::Single { root_dir }
        }
        Some(specs) => {
            let multi = Arc::new(MultiRootContents::new(specs, fs_options.clone())?);
            RootMode::Multi { multi }
        }
    };
    let static_headers = crate::static_headers::StaticHeaders::parse(&cfg.static_headers)?;
    let frame_ancestors = crate::frame_ancestors_directive(&cfg.frame_ancestors)?;
    let static_dir = match &cfg.static_dir {
        Some(d) => Some(d.clone()),
        None => installed_lab(cfg.lab_version.as_deref())?,
    };
    Ok(Preflight {
        whois_own,
        root_mode,
        static_headers,
        frame_ancestors,
        static_dir,
    })
}

/// What `root_mode` serves, mounts in the order of their names.
fn served(root_mode: &RootMode) -> crate::restart::Served {
    match root_mode {
        RootMode::Single { root_dir } => vec![(None, root_dir.clone())],
        RootMode::Multi { multi } => {
            let mut mounts: Vec<_> = multi
                .mounts()
                .iter()
                .map(|m| (Some(m.name().to_string()), m.root().to_path_buf()))
                .collect();
            mounts.sort();
            mounts
        }
    }
}

/// Whether a server would start with `cfg`, as far as that can be told
/// without starting it or writing anything: how a new program answers for
/// taking over from a running one (#1307).
pub fn check_startup(cfg: &Config) -> Result<()> {
    checked_startup(cfg).map(drop)
}

/// [`check_startup`], and what was found.
fn checked_startup(cfg: &Config) -> Result<Preflight> {
    let fs_options = FsOptions {
        checkpoint_dir: cfg.checkpoint_dir.clone(),
        ..Default::default()
    };
    let found = preflight(cfg, &fs_options)?;
    #[cfg(feature = "gateway")]
    if let Some(url) = cfg
        .gateway_url
        .as_deref()
        .filter(|_| gateway_configured(cfg))
    {
        ganymede_gateway::Gateway::new(url, cfg.gateway_token.clone())?;
    }
    #[cfg(not(feature = "gateway"))]
    if gateway_configured(cfg) {
        anyhow::bail!("gateway_url is set, but this build has no `gateway` feature");
    }
    Ok(found)
}

/// [`run`], adjusted by `startup`.
pub async fn run_with(
    mut cfg: Config,
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(unused_mut))] mut startup: Startup,
) -> Result<()> {
    let embedded = startup.stop.is_some();
    #[cfg(all(unix, feature = "subprocess"))]
    let mut resume = startup.resume.take();
    let fs_options = FsOptions {
        checkpoint_dir: cfg.checkpoint_dir.clone(),
        notary: Some(Arc::new(notary(cfg.notary_dir.clone()))),
        ..Default::default()
    };
    let Preflight {
        whois_own,
        root_mode,
        static_headers,
        frame_ancestors,
        static_dir,
    } = preflight(&cfg, &fs_options)?;
    // Clients may name the server by its tailnet address, so the Host
    // check accepts it.
    if let Some(ip) = whois_own {
        cfg.local_hostnames.push(ip.to_string());
    }
    #[cfg(all(unix, feature = "subprocess"))]
    let kept_token = resume.as_ref().and_then(|r| r.token().map(str::to_string));
    #[cfg(not(all(unix, feature = "subprocess")))]
    let kept_token: Option<String> = None;
    let (token, generated_token) = server_token(cfg.token.as_deref(), kept_token);
    // Only a restart in place keeps it.
    #[cfg(not(all(unix, feature = "subprocess")))]
    let _ = generated_token;

    let base = normalize_base_url(&cfg.base_url);
    let base_url = format!("{base}/");
    let config_dir = cfg
        .config_dir
        .clone()
        .unwrap_or_else(ganymede_kernel_host::kernelspec::jupyter_config_dir);
    let lab = static_dir.as_ref().and_then(|dir| {
        let mut ext_dirs = cfg.labextensions_paths.clone();
        ext_dirs.extend(crate::lab::extensions_dir());
        ext_dirs.extend(
            ganymede_kernel_host::kernelspec::jupyter_data_dirs()
                .into_iter()
                .map(|d| d.join("labextensions")),
        );
        match &root_mode {
            RootMode::Single { root_dir } => {
                crate::lab::Lab::detect(dir, &ext_dirs, &config_dir, root_dir)
            }
            RootMode::Multi { .. } => {
                crate::lab::Lab::detect_multi_root(dir, &ext_dirs, &config_dir)
            }
        }
    });
    match (&static_dir, &lab) {
        (_, Some(_)) => {}
        (Some(d), None) if startup.require_lab => {
            anyhow::bail!("{} is not a JupyterLab static dir", d.display())
        }
        (None, None) if startup.require_lab => {
            anyhow::bail!("no JupyterLab installed; run `ganymede lab install` first")
        }
        (None, None) => tracing::info!(
            "no JupyterLab installed; serving the API only (`ganymede lab install` adds it)"
        ),
        (Some(_), None) => {}
    }
    if (lab.is_some() || static_dir.is_none()) && !static_headers.is_empty() {
        tracing::warn!("static_headers applies to a static_dir other than JupyterLab; ignored");
    }
    if let Some(lab) = &lab {
        tracing::info!(
            "serving {} {} from {} with {} prebuilt extension(s)",
            lab.app_name,
            lab.app_version,
            lab.static_dir.display(),
            lab.extensions.len()
        );
    }

    let remote = gateway(&cfg)?;
    let gateway_status = remote.as_ref().and_then(|r| r.status.clone());
    let (specs, provisioner, transports) = match remote {
        Some(Remote { kernels, .. }) => match local_kernels(&startup, &cfg) {
            // This machine runs kernels too: list the gateway's, then its own
            // whose names the gateway lacks (#963). A gateway spec wins a
            // name clash, so its kernel still runs there.
            Some(local) => {
                tracing::info!("listing this machine's kernels beside the gateway's");
                let both = Arc::new(crate::combined::Combined::new(kernels, local));
                (
                    both.clone() as Arc<dyn KernelspecSource>,
                    both.clone() as Arc<dyn Provisioner>,
                    both as Arc<dyn TransportFactory>,
                )
            }
            // No way to run a kernel here: the gateway's, as before.
            None => kernels,
        },
        None => (
            match &startup.kernelspecs {
                Some(s) => s.clone(),
                None => Arc::new(FsKernelspecs::discover(cfg.kernelspec_roots.clone())),
            },
            match &startup.provisioner {
                Some(p) => p.clone(),
                None => default_provisioner()?,
            },
            match &startup.transports {
                Some(t) => t.clone(),
                None => default_transports()?,
            },
        ),
    };
    // A server with no embedding app still keeps a registered set, in
    // front of its own kernels, so a kernel provider has somewhere to
    // register its specs when the socket lands (#983). Nothing registered
    // lists and launches as the fallback alone.
    let registered = startup
        .registered
        .unwrap_or_else(|| Arc::new(RegisteredKernels::new()));
    registered.set_fallback(specs, provisioner, transports);
    // For the provider socket, which starts before the info file is
    // written so the file can name it (#983).
    #[cfg(unix)]
    let provider_kernels = registered.clone();
    let (specs, provisioner, transports) = (
        registered.clone() as Arc<dyn KernelspecSource>,
        registered.clone() as Arc<dyn Provisioner>,
        registered.clone() as Arc<dyn TransportFactory>,
    );
    let multi_resolver = match &root_mode {
        RootMode::Single { .. } => None,
        RootMode::Multi { multi } => Some(Arc::new(MultiRootResolver::new(multi.clone()))),
    };
    let single_root_dir = match &root_mode {
        RootMode::Single { root_dir } => root_dir.clone(),
        RootMode::Multi { .. } => PathBuf::new(),
    };
    let kernels = Arc::new(KernelManager::new(
        specs,
        provisioner,
        transports,
        KernelManagerConfig {
            default_kernel: cfg.default_kernel.clone(),
            startup_timeout: Duration::from_secs(cfg.startup_timeout_secs),
            quiet: cfg.quiet,
            cull_idle: (cfg.cull_idle_secs > 0).then(|| Duration::from_secs(cfg.cull_idle_secs)),
            restart_limit: cfg.kernel_restart_limit,
            root_dir: single_root_dir.clone(),
            root_resolver: multi_resolver
                .clone()
                .map(|r| r as Arc<dyn ganymede_api::KernelRootResolver>),
            base_url: base_url.clone(),
            ..Default::default()
        },
    ));
    if let Some(status) = gateway_status {
        kernels.set_gateway_status(status);
    }
    let sessions = Arc::new(SessionManager::new(kernels.clone()));
    let cookie_secret_file = cfg.cookie_secret_file.clone().unwrap_or_else(|| {
        ganymede_kernel_host::kernelspec::jupyter_runtime_dir().join("jupyter_cookie_secret")
    });
    let terminals = (cfg.terminals_enabled && TerminalManager::supported()).then(|| {
        Arc::new(TerminalManager::new(TerminalConfig {
            shell: cfg.terminal_shell.clone(),
            root_dir: single_root_dir,
            root_resolver: multi_resolver
                .map(|r| r as Arc<dyn ganymede_terminals::TerminalRootResolver>),
        }))
    });
    let lsp = match &root_mode {
        RootMode::Single { root_dir } => LspManager::supported()
            .then(|| {
                LspManager::new(LspConfig {
                    servers: cfg.language_servers.clone(),
                    root_dir: root_dir.clone(),
                })
            })
            .filter(|m| !m.is_empty())
            .map(Arc::new),
        RootMode::Multi { .. } => {
            if !cfg.language_servers.is_empty() {
                tracing::warn!("language servers are not yet supported in multi-root mode");
            }
            None
        }
    };
    if !cfg.language_servers.is_empty() && !LspManager::supported() {
        tracing::warn!("language servers are configured but cannot run on this platform");
    }
    // Every server reports its writes (#978): to an embedding app's
    // function when it gave one, and to any client of
    // `/api/events/subscribe`, so a client of a server it doesn't embed
    // hears what an embedding app does. With neither listening nothing is
    // stamped before a write.
    let write_observer = match &startup.write_observer {
        Some(observer) => observer.clone(),
        None => Arc::new(crate::write_observer::WriteObserver::new()),
    };
    let mut collab = match &root_mode {
        RootMode::Single { root_dir } => {
            crate::collab::Collab::new(file_ids(root_dir), Some(root_dir.clone()))
                .with_configured_root(cfg.root_dir.clone())
        }
        RootMode::Multi { multi } => {
            let configured: std::collections::HashMap<&str, &Path> = cfg
                .mounts
                .as_deref()
                .unwrap_or(&[])
                .iter()
                .map(|s| (s.name.as_str(), s.path.as_path()))
                .collect();
            let mounts = multi.mounts().into_iter().map(|m| {
                let canonical = m.root().to_path_buf();
                let raw = configured.get(m.name()).map(|p| p.to_path_buf());
                crate::collab::CollabMount {
                    name: m.name().to_string(),
                    ids: file_ids(&canonical),
                    root: Some(canonical),
                    configured_root: raw,
                }
            });
            crate::collab::Collab::new_multi(mounts)
        }
    }
    .with_write_observer(write_observer.clone());
    // Every server locks, an embedded app's too (#966): the first to
    // open a room on a notebook owns it. Only iOS, with no runtime dir,
    // locks nothing, which its app asks for through `room_locks`.
    match startup.room_locks {
        RoomLocks::RuntimeDir => {
            collab = collab.with_room_locks(
                ganymede_kernel_host::kernelspec::jupyter_runtime_dir().join("ganymede-rooms"),
            );
        }
        RoomLocks::Off => {}
    }
    // Recovery copies outlive a reboot, unlike the runtime dir.
    if let Some(data) = crate::lab::data_dir() {
        collab = collab.with_recovery_dir(crate::recovery::dir_in(&data));
    }
    let state_collab = Arc::new(collab);
    let contents = match &root_mode {
        RootMode::Single { root_dir } => contents_for(root_dir, fs_options, &state_collab)?,
        RootMode::Multi { multi } => state_collab.stamping(multi.clone()),
    };
    // `/api/update` (#956): the check `startup` gave a way to make, on only
    // when `check_for_updates` is, and never for a build of main. The
    // version is the binary's, `+main.<commit>` and all; a server embedded
    // in an app has this crate's, which is what a release build has.
    let running = startup
        .running_version
        .clone()
        .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
    let conns = Arc::new(crate::connections::Connections::default());
    let update = Arc::new(crate::update::Update::new(
        running,
        cfg.check_for_updates,
        startup.update_check.clone(),
    ));
    let mounts_registry = startup.mounts.clone().unwrap_or_default();
    let in_place = startup.restart.filter(|_| !embedded);
    let secrets = [
        token.clone(),
        cfg.gateway_token.clone(),
        cfg.mcp_token.clone(),
        std::env::var("JUPYTER_GATEWAY_AUTH_TOKEN").ok(),
    ]
    .into_iter()
    .flatten()
    .collect();
    let served = served(&root_mode);
    let (restart_control, restarts) = crate::restart::Control::new(
        in_place.clone(),
        (cfg.ip.clone(), cfg.port),
        served.clone(),
        secrets,
    );
    let restart_control = Arc::new(restart_control);
    let restart_in_place = restart_control.supported();
    #[cfg_attr(
        not(all(unix, feature = "subprocess")),
        allow(unused_mut, unused_variables)
    )]
    let mut restarts = restarts;
    let state = AppState {
        kernels: kernels.clone(),
        sessions: sessions.clone(),
        contents,
        token: token.clone(),
        cookie_secret: crate::auth::load_cookie_secret(&cookie_secret_file).into(),
        allow_origins: cfg.allow_origins.clone(),
        allow_credentials: cfg.allow_credentials,
        allow_remote_access: cfg.allow_remote_access(),
        local_hostnames: cfg.local_hostnames.clone(),
        trust_xheaders: cfg.trust_xheaders,
        tailnet_allow: cfg.tailscale.allow.clone().into(),
        tailnet_whois: whois_own
            .map(|own| Arc::new(crate::tailscale::WhoIs::new(cfg.tailscale.cli.clone(), own))),
        tailnet_seen: Default::default(),
        max_body_size: usize::try_from(cfg.max_body_size).unwrap_or(usize::MAX),
        base_url: base_url.clone(),
        config_dir,
        static_dir: if lab.is_some() { None } else { static_dir },
        static_headers: static_headers.into(),
        frame_ancestors: frame_ancestors.clone(),
        lab: lab.map(Arc::new),
        collab: state_collab.clone(),
        write_observer: write_observer.clone(),
        terminals: terminals.clone(),
        lsp: lsp.clone(),
        mcp: cfg.mcp_enabled.then(|| {
            Arc::new(
                crate::mcp::McpState::new(crate::mcp::McpOptions {
                    read_only: cfg.mcp_read_only,
                    no_execute: cfg.mcp_no_execute,
                    images: cfg.mcp_images,
                    not_joined: cfg.mcp_not_joined.clone(),
                    outputs_dir: None,
                })
                .with_token(cfg.mcp_token.clone()),
            )
        }),
        metrics: Default::default(),
        host: Arc::new(cfg.host.clone()),
        machines: startup.machines.clone().unwrap_or_default(),
        mounts: mounts_registry.clone(),
        registered: Some(registered),
        update: update.clone(),
        conns: conns.clone(),
        restart: restart_control,
    };

    // Kept here for as long as the server runs: the manager holds it
    // weakly, since it holds the state that holds the manager.
    let host_api = Arc::new(crate::host::HostApi::new(state.clone(), &cfg.host));
    let host: Arc<dyn ganymede_host::Responder> = host_api.clone();
    kernels.set_host(&host, env!("CARGO_PKG_VERSION"));
    let mut app = crate::build_router(state);
    if !base.is_empty() {
        // Paths outside the prefix get the same frame-ancestors.
        app = axum::Router::new()
            .nest(&base, app)
            .layer(axum::middleware::from_fn_with_state(
                frame_ancestors,
                crate::frame_ancestors,
            ));
    }
    let app = app.layer(
        tower_http::trace::TraceLayer::new_for_http().make_span_with(
            |req: &axum::http::Request<axum::body::Body>| {
                tracing::debug_span!(
                    "request",
                    method = %req.method(),
                    uri = %crate::auth::scrub_uri(req.uri()),
                    version = ?req.version(),
                    who = tracing::field::Empty,
                )
            },
        ),
    );

    let culling =
        (cfg.cull_idle_secs > 0).then(|| culling_rounds(kernels.clone(), Duration::from_secs(60)));

    // After a restart in place, one that came before these handlers was
    // noted by `resume_from_env`'s, and `stop_signals` sends it.
    let mut stop = match startup.stop {
        Some(stop) => stop,
        None => stop_signals()?,
    };
    // So that none is lost to the `exec` of a restart. After the handlers
    // above, which it calls.
    #[cfg(all(unix, feature = "subprocess"))]
    if restart_in_place {
        ganymede_kernel_host::handoff::catch_stop_signals().context("stop signal handlers")?;
    }
    // The socket from before a restart in place, which connections have
    // been queueing on.
    #[cfg(all(unix, feature = "subprocess"))]
    let inherited = resume
        .as_mut()
        .and_then(|r| r.take_listener(&cfg.ip, cfg.port));
    #[cfg(not(all(unix, feature = "subprocess")))]
    let inherited: Option<std::net::TcpListener> = None;
    let listener = match inherited {
        Some(inherited) => {
            inherited.set_nonblocking(true)?;
            tokio::net::TcpListener::from_std(inherited)?
        }
        None => bind(&cfg.ip, cfg.port, startup.port_retries).await?,
    };
    // A second handle on the socket, so it goes on listening when the
    // server stops serving for a restart.
    #[cfg(unix)]
    let mut kept_listener: Option<std::os::fd::OwnedFd> = if restart_in_place {
        use std::os::fd::AsFd;
        Some(listener.as_fd().try_clone_to_owned()?)
    } else {
        None
    };
    #[cfg(not(unix))]
    let mut kept_listener: Option<()> = None;
    let addr = listener.local_addr()?;
    let page = if startup.require_lab { "lab" } else { "" };
    let url = match &token {
        Some(t) => format!("http://{addr}{base_url}{page}?token={t}"),
        None => format!("http://{addr}{base_url}{page}"),
    };
    match &root_mode {
        RootMode::Single { root_dir } => {
            tracing::info!("serving {} at {url}", root_dir.display());
        }
        RootMode::Multi { multi } => {
            tracing::info!("serving {} mount(s) at {url}", multi.mounts().len());
        }
    }
    if token.is_none() {
        tracing::warn!("auth disabled: anyone who can reach this port can run code");
    } else if !cfg.tailscale.allow.is_empty() {
        let how = if cfg.tailscale.whois {
            "`tailscale serve` or `tailscale whois`"
        } else {
            "`tailscale serve`"
        };
        tracing::info!(
            "also letting in, without the token, requests that {how} names as: {}",
            cfg.tailscale.allow.join(", ")
        );
        if !cfg.tailscale.whois && !addr.ip().is_loopback() {
            tracing::warn!(
                "[tailscale] allow is set but the server listens on {addr}: tailnet logins are \
                 believed only from loopback peers, that is through `tailscale serve`"
            );
        }
    }
    // Before the URL is printed, so whoever reads the URL finds them. An
    // embedding app has no use for them, and on iOS no runtime dir.
    // The provider socket (#983) opens first, so the info file names it,
    // and stays open until the server stops.
    #[cfg(unix)]
    let kernel_providers = crate::kernel_providers::start(
        cfg.kernel_providers.enabled,
        embedded,
        token.as_deref(),
        Default::default(),
        provider_kernels,
        &cfg.kernel_providers.reserve,
    );
    #[cfg(not(unix))]
    if cfg.kernel_providers.enabled {
        tracing::warn!("the kernel provider socket is Unix only; not opened");
    }
    let info_files = (!embedded).then(|| {
        let active_mounts = match &root_mode {
            RootMode::Single { .. } => None,
            RootMode::Multi { multi } => Some(multi.mounts()),
        };
        let mount_infos: Option<Vec<crate::server_info::MountInfo<'_>>> =
            active_mounts.as_ref().map(|mounts| {
                mounts
                    .iter()
                    .map(|m| crate::server_info::MountInfo {
                        name: m.name(),
                        path: m.root(),
                    })
                    .collect()
            });
        let info_root_dir = match &root_mode {
            RootMode::Single { root_dir } => Some(root_dir.as_path()),
            RootMode::Multi { .. } => None,
        };
        Arc::new(crate::server_info::ServerInfoFiles::write(
            &ganymede_kernel_host::kernelspec::jupyter_runtime_dir(),
            &crate::server_info::ServerInfo {
                ip: &cfg.ip,
                addr,
                base_url: &base_url,
                token: token.as_deref(),
                root_dir: info_root_dir,
                mounts: mount_infos.as_deref(),
                page,
                #[cfg(unix)]
                kernel_providers_socket: kernel_providers.as_ref().map(|l| l.path()),
                #[cfg(not(unix))]
                kernel_providers_socket: None,
                role: cfg.role.as_deref(),
                restart_in_place,
                started: &kernels.started,
            },
        ))
    });
    match &root_mode {
        RootMode::Single { .. } => mounts_registry.bind_single_root(),
        RootMode::Multi { multi } => mounts_registry.bind_multi_root(crate::mounts::LiveMounts {
            multi: multi.clone(),
            collab: state_collab.clone(),
            sessions: sessions.clone(),
            kernels: kernels.clone(),
            terminals: terminals.clone(),
            info_files: info_files.as_ref().map(Arc::downgrade),
            file_ids: Arc::new(file_ids),
            handle: tokio::runtime::Handle::current(),
        }),
    }
    // Before anything is served, and before anything starts a process:
    // the pipes kept across the `exec` are inherited until adopted.
    #[cfg(all(unix, feature = "subprocess"))]
    let resumed = match resume.take() {
        Some(resume) => {
            let kept = resume.adopt(&kernels, &sessions, &host_api, &served).await;
            tracing::info!("restarted in place: kept {kept} kernel(s)");
            true
        }
        None => false,
    };
    #[cfg(not(all(unix, feature = "subprocess")))]
    let resumed = false;
    // Whoever read the URL has it, and may have closed the pipe since.
    if !embedded && !resumed {
        println!("{url}");
    }
    if let Some(f) = startup.on_listening {
        f(&url);
    }
    if let Some(f) = startup.on_open_page {
        f(&url, info_files.as_ref().and_then(|f| f.open_html()));
    }

    // The update check (#956) starts once the server is up and is aborted
    // when it stops serving, so no new check starts after that. A request
    // already in flight runs on a blocking thread, which the runtime
    // waits for on exit; the `ganymede` binary's check is one attempt
    // with a twenty-second limit, so that wait is short.
    let update_task = update.start();

    let restart = serve_until(
        listener,
        app,
        &mut stop,
        &mut restarts,
        DRAIN_TIMEOUT,
        |restart| {
            before_drain(
                restart.map(|r| (r.kept, r.ended)),
                &conns,
                culling.as_ref(),
                &mut kept_listener,
                &kernels,
                embedded,
            )
        },
    )
    .await?;
    #[cfg_attr(
        not(all(unix, feature = "subprocess")),
        allow(unused_mut, unused_variables)
    )]
    let mut restart = restart;
    // The handlers write their close frames on their own tasks, and the
    // process may exit as soon as this returns: wait for them (a second
    // stop signal cuts it short, and makes a restart a stop).
    tokio::select! {
        () = conns.wait_closed(crate::connections::CLOSE_WAIT) => {}
        Some(()) = stop.recv() => restart = None,
    }
    mounts_registry.unbind();
    if let Some(task) = update_task {
        task.abort();
    }
    if let Some(culling) = culling {
        // A cull under way is not dropped part way for a restart, which
        // would kill a kernel without asking it to shut down.
        match restart {
            Some(_) => tokio::select! {
                () = culling.finished() => {}
                Some(()) = stop.recv() => restart = None,
            },
            None => culling.abort(),
        }
    }
    state_collab.flush_all().await;
    // For a restart, waited for: the `exec` would otherwise leave them
    // running, or unreaped.
    if let Some(t) = &terminals {
        match restart {
            Some(_) => t.shutdown_all_and_wait().await,
            None => t.shutdown_all(),
        }
    }
    if let Some(l) = &lsp {
        match restart {
            Some(_) => l.shutdown_all_and_wait().await,
            None => l.shutdown_all(),
        }
    }
    #[cfg(unix)]
    drop(kernel_providers);
    #[cfg(all(unix, feature = "subprocess"))]
    if let (Some(request), Some(program)) = (restart, &in_place) {
        // Returns only if the restart doesn't happen.
        crate::restart::hand_over(
            crate::restart::Handover {
                program,
                kernels: &kernels,
                sessions: &sessions,
                host: &host_api,
                token: generated_token,
                ip: &cfg.ip,
                port: cfg.port,
                listener: kept_listener.take(),
                info_files,
                collab: &state_collab,
                served: &served,
            },
            request,
            &mut stop,
        )
        .await?;
        if !embedded {
            eprintln!("Stopping instead of restarting.");
        }
    }
    #[cfg(all(unix, feature = "subprocess"))]
    drop(kept_listener);
    kernels.shutdown_all().await;
    drop(host);
    Ok(())
}

/// What [`run_with`] does as it stops serving, before anything is stopped:
/// the clients are told first, then the server drains, then the kernels go.
/// `restart` is how many kernels an accepted restart keeps and ends, or
/// `None` for a stop.
fn before_drain<L>(
    restart: Option<(usize, usize)>,
    conns: &crate::connections::Connections,
    culling: Option<&Rounds>,
    kept_listener: &mut Option<L>,
    kernels: &KernelManager,
    embedded: bool,
) {
    match restart {
        Some((kept, ended)) => {
            if !embedded {
                eprintln!(
                    "{}",
                    crate::connections::restarting_message(conns.open_count(), kept, ended)
                );
            }
            // Before the websockets close: that would leave their kernels
            // looking unused.
            if let Some(culling) = culling {
                culling.ask_to_stop();
            }
            conns.begin_restart();
        }
        None => {
            // Nothing is to go on listening.
            kept_listener.take();
            if !embedded {
                eprintln!(
                    "{}",
                    crate::connections::stopping_message(conns.open_count(), kernels.list().len())
                );
            }
            conns.begin_shutdown();
        }
    }
}

/// Culls idle kernels at once and then every `period`. Once asked to stop, a
/// round under way culls no further kernel.
fn culling_rounds(kernels: Arc<KernelManager>, period: Duration) -> Rounds {
    Rounds::start(period, move |stopping| {
        let kernels = kernels.clone();
        async move {
            kernels
                .cull_idle_unless(|| stopping.load(Ordering::SeqCst))
                .await;
        }
    })
}

/// Work done at once and then every `period`, such as culling idle kernels,
/// that can be stopped without being cut short.
struct Rounds {
    stopping: Arc<AtomicBool>,
    wake: Arc<tokio::sync::Notify>,
    task: tokio::task::JoinHandle<()>,
}

impl Rounds {
    /// `round` is given the flag [`Self::ask_to_stop`] sets.
    fn start<F: std::future::Future<Output = ()> + Send>(
        period: Duration,
        round: impl Fn(Arc<AtomicBool>) -> F + Send + 'static,
    ) -> Self {
        let stopping = Arc::new(AtomicBool::new(false));
        let wake = Arc::new(tokio::sync::Notify::new());
        let task = tokio::spawn({
            let (stopping, wake) = (stopping.clone(), wake.clone());
            async move {
                let mut tick = tokio::time::interval(period);
                loop {
                    tokio::select! {
                        _ = tick.tick() => {}
                        () = wake.notified() => {}
                    }
                    if stopping.load(Ordering::SeqCst) {
                        return;
                    }
                    round(stopping.clone()).await;
                }
            }
        });
        Rounds {
            stopping,
            wake,
            task,
        }
    }

    /// Start no more rounds.
    fn ask_to_stop(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        // Kept for a loop that isn't waiting yet.
        self.wake.notify_one();
    }

    /// Wait for the round under way, after [`Self::ask_to_stop`]. Dropping
    /// this future leaves it running.
    async fn finished(self) {
        let _ = self.task.await;
    }

    fn abort(self) {
        self.task.abort();
    }
}

/// The token the server asks for, and, again, when it made it up: the one
/// configured (an empty one turns auth off), else `kept` from before a
/// restart in place, else a new one.
fn server_token(
    configured: Option<&str>,
    kept: Option<String>,
) -> (Option<String>, Option<String>) {
    match configured {
        Some("") => (None, None),
        Some(t) => (Some(t.to_string()), None),
        None => {
            let made = kept.unwrap_or_else(|| uuid::Uuid::new_v4().simple().to_string());
            (Some(made.clone()), Some(made))
        }
    }
}

/// How long open requests get to finish after the first stop signal.
const DRAIN_TIMEOUT: Duration = Duration::from_secs(3);

/// Serves `app` until the first message on `stop`, then lets open requests
/// finish until `drain` passes or a second message arrives. axum's
/// graceful shutdown alone waits for every connection without limit, so
/// one unfinished request kept Ctrl-C from stopping the server (#125).
/// `on_stop` runs once, at the first message and before the server stops
/// taking connections: it tells the websocket clients (#1135).
///
/// A message on `restarts` stops the server the same way, is given to
/// `on_stop`, and is returned, unless one on `stop` follows while requests
/// finish. After a stop, `restarts` takes nothing.
async fn serve_until<R>(
    listener: tokio::net::TcpListener,
    app: axum::Router,
    stop: &mut tokio::sync::mpsc::Receiver<()>,
    restarts: &mut tokio::sync::mpsc::Receiver<R>,
    drain: Duration,
    on_stop: impl FnOnce(Option<&R>),
) -> std::io::Result<Option<R>> {
    let stopping = Arc::new(tokio::sync::Notify::new());
    let app = app.into_make_service_with_connect_info::<std::net::SocketAddr>();
    let server = axum::serve(listener, app)
        .with_graceful_shutdown({
            let stopping = stopping.clone();
            async move { stopping.notified().await }
        })
        .into_future();
    tokio::pin!(server);
    let mut restart = tokio::select! {
        r = &mut server => return r.map(|()| None),
        Some(()) = stop.recv() => None,
        Some(restart) = restarts.recv() => Some(restart),
    };
    match &restart {
        Some(_) => tracing::info!("restarting in place"),
        None => {
            restarts.close();
            tracing::info!("shutting down kernels");
        }
    }
    on_stop(restart.as_ref());
    stopping.notify_one();
    tokio::select! {
        r = server => r?,
        () = tokio::time::sleep(drain) => {
            tracing::info!("closing connections still open after {drain:?}");
        }
        Some(()) = stop.recv() => {
            tracing::info!("stopping without waiting for open connections");
            restart = None;
        }
    }
    Ok(restart)
}

/// A listener on `port`, or on the first free one of the `retries` after
/// it. Port 0 lets the OS choose.
async fn bind(ip: &str, port: u16, retries: u16) -> Result<tokio::net::TcpListener> {
    let mut port = port;
    let mut left = if port == 0 { 0 } else { retries };
    loop {
        match tokio::net::TcpListener::bind((ip, port)).await {
            Ok(l) => return Ok(l),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && left > 0 => {
                tracing::info!("port {port} is in use, trying {}", port + 1);
            }
            Err(e) => return Err(e).with_context(|| format!("binding {ip}:{port}")),
        }
        let Some(next) = port.checked_add(1) else {
            anyhow::bail!("no free port after {port}");
        };
        port = next;
        left -= 1;
    }
}

/// The static dir of the JupyterLab installed by `ganymede lab install`:
/// `version` if given, which must be installed, else the newest. `None`
/// when none is installed, so only the API is served.
fn installed_lab(version: Option<&str>) -> Result<Option<PathBuf>> {
    let installs = crate::lab::installs_dir()
        .map(|d| crate::lab::installed(&d))
        .unwrap_or_default();
    match version {
        Some(v) => match installs.iter().find(|i| i.version == v) {
            Some(i) => Ok(Some(i.static_dir())),
            None => anyhow::bail!(
                "JupyterLab {v} is not installed; run `ganymede lab install --version {v}`"
            ),
        },
        None => Ok(installs.first().map(crate::lab::Installed::static_dir)),
    }
}

/// A message per Ctrl-C, or SIGTERM where there is one, so a service
/// manager's stop also shuts kernels down. The handlers are installed
/// once, before serving, so no signal falls between them.
fn stop_signals() -> Result<tokio::sync::mpsc::Receiver<()>> {
    let (tx, rx) = tokio::sync::mpsc::channel(4);
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut int = signal(SignalKind::interrupt()).context("SIGINT handler")?;
        let mut term = signal(SignalKind::terminate()).context("SIGTERM handler")?;
        // One that came during a restart in place, before these handlers
        // were there.
        #[cfg(feature = "subprocess")]
        if ganymede_kernel_host::handoff::stop_signal_seen() {
            let _ = tx.try_send(());
        }
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    Some(()) = int.recv() => {}
                    Some(()) = term.recv() => {}
                    else => break,
                }
                if tx.send(()).await.is_err() {
                    break;
                }
            }
        });
    }
    #[cfg(not(unix))]
    tokio::spawn(async move {
        while tokio::signal::ctrl_c().await.is_ok() {
            if tx.send(()).await.is_err() {
                break;
            }
        }
    });
    Ok(rx)
}

#[cfg(test)]
mod tests {
    use super::{find_default_config, serve_until, DefaultConfig, ServeArgs, DEFAULT_CONFIG_FILE};
    use std::path::PathBuf;
    use std::time::Duration;
    use tokio::io::AsyncWriteExt;

    /// The restart check's look at the log file: it opens one that is there
    /// and creates nothing.
    #[cfg(unix)]
    #[test]
    fn the_log_file_check_opens_or_looks_and_creates_nothing() {
        use super::check_log_file;
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let why = |p: &std::path::Path| format!("{:#}", check_log_file(p, Some(d)).unwrap_err());

        let new = d.join("a/b/new.log");
        check_log_file(&new, None).unwrap();
        assert!(!d.join("a").exists(), "nothing is created");
        let there = d.join("there.log");
        std::fs::write(&there, "kept").unwrap();
        check_log_file(std::path::Path::new("~/there.log"), Some(d)).unwrap();
        assert_eq!(std::fs::read_to_string(&there).unwrap(), "kept");

        // Something that can't be opened for appending, a file where a
        // directory must be, and a directory nothing can be made in (which
        // root can, so that one is skipped for root).
        assert!(why(d).contains("log file"), "{}", why(d));
        assert!(why(&there.join("x.log")).contains("log file"));
        let shut = d.join("shut");
        std::fs::create_dir(&shut).unwrap();
        std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(0o500)).unwrap();
        if ganymede_kernel_host::handoff::user_id() != 0 {
            assert!(why(&shut.join("x.log")).contains("not writable"));
        }
        std::os::unix::fs::symlink(d.join("nowhere"), d.join("dangling")).unwrap();
        assert!(why(&d.join("dangling/x.log")).contains("not a directory"));
    }

    /// The restart check binds only an address the server doesn't have yet,
    /// and lets it go.
    #[test]
    fn the_bind_check_is_of_a_changed_address_only() {
        use super::check_bind;
        let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = taken.local_addr().unwrap().port();
        // The running server's own: not bound, so no quarrel with itself.
        check_bind("127.0.0.1", port, ("127.0.0.1", port)).unwrap();
        // Even one that has since left this machine: the socket is passed on.
        check_bind("192.0.2.1", 0, ("192.0.2.1", 0)).unwrap();
        // Someone else's.
        let e = check_bind("127.0.0.1", port, ("127.0.0.1", 0)).unwrap_err();
        assert!(format!("{e:#}").contains("binding 127.0.0.1"), "{e:#}");
        // The running server in its own way: another name or a wider address
        // on its port.
        check_bind("0.0.0.0", port, ("127.0.0.1", port)).unwrap();
        check_bind("localhost", port, ("127.0.0.1", port)).unwrap();
        // Not an address of this machine.
        assert!(check_bind("192.0.2.1", 0, ("127.0.0.1", 0)).is_err());
        // What it bound, it let go.
        drop(taken);
        check_bind("127.0.0.1", port, ("127.0.0.1", 0)).unwrap();
        std::net::TcpListener::bind(("127.0.0.1", port)).unwrap();
    }

    /// A round under way when the rounds are asked to stop runs to its
    /// end, and no other starts.
    #[tokio::test]
    async fn a_round_under_way_is_finished_and_no_other_starts() {
        let started = std::sync::Arc::new(tokio::sync::Semaphore::new(0));
        let go = std::sync::Arc::new(tokio::sync::Semaphore::new(0));
        let ran = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let rounds = super::Rounds::start(Duration::from_millis(1), {
            let (started, go, ran) = (started.clone(), go.clone(), ran.clone());
            move |_| {
                let (started, go, ran) = (started.clone(), go.clone(), ran.clone());
                async move {
                    started.add_permits(1);
                    go.acquire().await.unwrap().forget();
                    ran.lock().unwrap().push("done");
                }
            }
        });
        started.acquire().await.unwrap().forget();
        rounds.ask_to_stop();
        let finished = tokio::spawn(rounds.finished());
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!finished.is_finished(), "did not wait for the round");
        go.add_permits(10);
        finished.await.unwrap();
        assert_eq!(*ran.lock().unwrap(), ["done"]);
    }

    /// A restart, as it stops serving, lets a cull under way end the kernel
    /// it is on and no other.
    #[cfg(all(unix, feature = "subprocess"))]
    #[tokio::test]
    async fn a_restart_starts_no_further_cull() {
        let dir = tempfile::tempdir().unwrap();
        let fake = crate::restart::testing::Fake::new(dir.path());
        let kernels = &fake.state.kernels;
        for _ in 0..2 {
            let id = kernels.start(Some("fake"), None).await.unwrap().id;
            kernels.wait_started(&id).await.unwrap();
        }
        // Longer than `cull_idle`.
        tokio::time::sleep(Duration::from_millis(20)).await;
        // The first cull stays under way.
        let ends = &fake.kernels.ends;
        ends.forget_permits(100);
        let culling = super::culling_rounds(kernels.clone(), Duration::from_secs(3600));
        let ending = &fake.kernels.ending;
        crate::restart::testing::until(|| ending.load(std::sync::atomic::Ordering::SeqCst) == 1)
            .await;
        let conns = crate::connections::Connections::default();
        let mut listener = Some(());
        let restart = Some((2, 0));
        super::before_drain(
            restart,
            &conns,
            Some(&culling),
            &mut listener,
            kernels,
            true,
        );
        assert!(listener.is_some(), "the listener goes on for a restart");
        ends.add_permits(100);
        tokio::time::timeout(Duration::from_secs(10), culling.finished())
            .await
            .expect("the rounds were asked to stop");
        assert_eq!(kernels.list().len(), 1, "the other was not culled");
    }

    /// A stop closes the listener kept for a restart before it drains, so
    /// no connection queues on it.
    #[cfg(all(unix, feature = "subprocess"))]
    #[tokio::test]
    async fn a_stop_closes_the_kept_listener() {
        let dir = tempfile::tempdir().unwrap();
        let fake = crate::restart::testing::Fake::new(dir.path());
        let conns = crate::connections::Connections::default();
        let kept = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = kept.local_addr().unwrap();
        let mut kept = Some(kept);
        super::before_drain(None, &conns, None, &mut kept, &fake.state.kernels, true);
        assert!(kept.is_none());
        std::net::TcpListener::bind(addr).unwrap();
    }

    /// The check refuses a gateway URL the server couldn't start with.
    #[cfg(feature = "gateway")]
    #[test]
    fn a_bad_gateway_url_fails_the_startup_check() {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = super::Config {
            root_dir: dir.path().into(),
            ..Default::default()
        };
        super::check_startup(&cfg).unwrap();
        cfg.gateway_url = Some("not a url".into());
        assert!(super::check_startup(&cfg).is_err());
    }

    /// A restart in place keeps what is served: a mount renamed, moved,
    /// added or removed needs a full restart.
    #[test]
    fn a_takeover_needs_the_same_mounts() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["a", "b"] {
            std::fs::create_dir(dir.path().join(name)).unwrap();
        }
        let takeover = |mounts: &[(&str, &str)], serving: &crate::restart::Served| {
            let cfg = super::Config {
                mounts: Some(
                    mounts
                        .iter()
                        .map(|(name, path)| super::MountSpec {
                            name: name.to_string(),
                            path: dir.path().join(path),
                            read_only: false,
                        })
                        .collect(),
                ),
                ..Default::default()
            };
            let args = super::ServeArgs::default();
            super::check_takeover(&cfg, &args, (&cfg.ip, cfg.port), serving)
        };
        let at = |path: &str| dir.path().join(path).canonicalize().unwrap();
        let serving: crate::restart::Served =
            vec![(Some("x".into()), at("a")), (Some("y".into()), at("b"))];
        // In any order.
        takeover(&[("y", "b"), ("x", "a")], &serving).unwrap();
        for other in [
            &[("x", "a")][..],
            &[("x", "a"), ("z", "b")],
            &[("x", "b"), ("y", "a")],
        ] {
            let why = takeover(other, &serving).unwrap_err().to_string();
            assert!(why.contains("a full restart"), "{why}");
        }
    }

    /// A server that is never restarted.
    fn no_restarts() -> tokio::sync::mpsc::Receiver<()> {
        tokio::sync::mpsc::channel(1).1
    }

    #[test]
    fn a_configured_token_wins_over_the_one_kept_across_a_restart() {
        let kept = Some("kept".to_string());
        let token = |configured, kept| super::server_token(configured, kept);
        let given = |t: &str| Some(t.to_string());
        assert_eq!(token(Some("set"), kept.clone()), (given("set"), None));
        assert_eq!(token(Some(""), kept.clone()), (None, None));
        assert_eq!(token(None, kept), (given("kept"), given("kept")));
        let (made, generated) = token(None, None);
        assert_eq!(made, generated);
        assert_eq!(made.map(|t| t.len()), Some(32));
    }

    /// A restart stops serving and is returned; a stop signal while
    /// requests finish makes it a stop; after a stop none is taken.
    #[tokio::test]
    async fn a_restart_is_returned_unless_a_stop_follows() {
        use tokio::sync::mpsc;
        for stop_too in [false, true] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let (stop_tx, mut stop) = mpsc::channel(4);
            let (restart_tx, mut restarts) = mpsc::channel(1);
            let (told_tx, told) = tokio::sync::oneshot::channel();
            let server = tokio::spawn(async move {
                let app = axum::Router::new().route("/", axum::routing::get(|| async { "ok" }));
                serve_until(
                    listener,
                    app,
                    &mut stop,
                    &mut restarts,
                    Duration::from_millis(500),
                    |r| told_tx.send(r.copied()).unwrap(),
                )
                .await
            });
            // A request left unfinished keeps the drain open.
            let mut conn = tokio::net::TcpStream::connect(addr).await.unwrap();
            conn.write_all(b"GET / HTTP/1.1\r\n").await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            restart_tx.send(7).await.unwrap();
            assert_eq!(told.await.unwrap(), Some(7));
            if stop_too {
                stop_tx.send(()).await.unwrap();
            }
            let got = server.await.unwrap().unwrap();
            assert_eq!(got, (!stop_too).then_some(7));
        }
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (stop_tx, mut stop) = mpsc::channel(4);
        let (restart_tx, mut restarts) = mpsc::channel::<u8>(1);
        stop_tx.send(()).await.unwrap();
        let got = serve_until(
            listener,
            axum::Router::new(),
            &mut stop,
            &mut restarts,
            Duration::from_millis(100),
            |r| assert!(r.is_none()),
        )
        .await
        .unwrap();
        assert_eq!(got, None);
        assert!(restart_tx.try_send(1).is_err(), "closed once stopping");
    }

    fn config_file(text: &str) -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("ganymede.toml");
        std::fs::write(&path, text).unwrap();
        (dir, path)
    }

    #[test]
    fn no_file_and_no_flags_is_the_default() {
        let cfg = ServeArgs::default().into_config_with(None).unwrap();
        assert_eq!((cfg.ip.as_str(), cfg.port), ("127.0.0.1", 8888));
        assert_eq!(cfg.token, None);
    }

    #[test]
    fn check_for_updates_is_off_by_default_and_the_flag_or_the_file_sets_it() {
        let cfg = ServeArgs::default().into_config_with(None).unwrap();
        assert!(!cfg.check_for_updates, "off by default");

        let cfg = ServeArgs {
            check_for_updates: true,
            ..Default::default()
        }
        .into_config_with(None)
        .unwrap();
        assert!(cfg.check_for_updates, "the flag sets it");

        let (_d, path) = config_file("check_for_updates = true\n");
        let cfg = ServeArgs::default().into_config_with(Some(path)).unwrap();
        assert!(cfg.check_for_updates, "the file's key sets it");
        let (_d, path) = config_file("check_for_updates = false\n");
        let cfg = ServeArgs::default().into_config_with(Some(path)).unwrap();
        assert!(!cfg.check_for_updates);
    }

    #[test]
    fn path_from_login_shell_is_off_by_default_and_the_flag_or_the_file_sets_it() {
        let cfg = ServeArgs::default().into_config_with(None).unwrap();
        assert!(!cfg.path_from_login_shell, "off by default");

        let cfg = ServeArgs {
            path_from_login_shell: true,
            ..Default::default()
        }
        .into_config_with(None)
        .unwrap();
        assert!(cfg.path_from_login_shell, "the flag sets it");

        let (_d, path) = config_file("path_from_login_shell = true\n");
        let cfg = ServeArgs::default().into_config_with(Some(path)).unwrap();
        assert!(cfg.path_from_login_shell, "the file's key sets it");

        let (_d, path) = config_file("path_from_login_shell = false\n");
        let cfg = ServeArgs::default().into_config_with(Some(path)).unwrap();
        assert!(!cfg.path_from_login_shell);
    }

    #[test]
    fn root_dir_is_the_home_default_and_the_config_and_flag_override_it() {
        use crate::config::default_root_dir;
        let home = default_root_dir().expect("a usable home directory here");
        let cfg = ServeArgs::default().into_config_with(None).unwrap();
        assert_eq!(cfg.root_dir, home);

        // A config file without `root_dir` gets the default too.
        let (_d, bare) = config_file("port = 0\n");
        let cfg = ServeArgs::default().into_config_with(Some(bare)).unwrap();
        assert_eq!(cfg.root_dir, home);

        let (_d, path) = config_file("root_dir = \"/x\"\n");
        let cfg = ServeArgs::default()
            .into_config_with(Some(path.clone()))
            .unwrap();
        assert_eq!(cfg.root_dir, PathBuf::from("/x"));

        let cfg = ServeArgs {
            root_dir: Some("/y".into()),
            ..Default::default()
        }
        .into_config_with(Some(path))
        .unwrap();
        assert_eq!(cfg.root_dir, PathBuf::from("/y"));
        assert!(cfg.root_dir_explicit);
    }

    #[test]
    fn mount_args_and_multi_root_flag_parse_and_validate_conflicts() {
        use super::parse_mount_arg;
        use ganymede_contents::MountSpec;

        assert_eq!(
            parse_mount_arg("Work=/srv/work").unwrap(),
            MountSpec {
                name: "Work".into(),
                path: PathBuf::from("/srv/work"),
                read_only: false,
            }
        );
        // Paths containing '=' stay intact.
        assert_eq!(
            parse_mount_arg("Eq=/srv/a=b").unwrap().path,
            PathBuf::from("/srv/a=b")
        );
        assert!(parse_mount_arg("no_equals").is_err());
        assert!(parse_mount_arg("Work=").is_err());
        assert!(parse_mount_arg(".hidden=/srv/x").is_err());
        assert!(parse_mount_arg("a/b=/srv/x").is_err());

        // --multi-root with no mounts sets Some(vec![]).
        let cfg = ServeArgs {
            multi_root: true,
            ..Default::default()
        }
        .into_config_with(None)
        .unwrap();
        assert_eq!(cfg.mounts, Some(vec![]));

        // --mount extends [[mounts]] from config file.
        let (_d, mounts_file) =
            config_file("[[mounts]]\nname = \"Alpha\"\npath = \"/srv/alpha\"\n");
        let cfg = ServeArgs {
            mount: vec![MountSpec {
                name: "Beta".into(),
                path: "/srv/beta".into(),
                read_only: false,
            }],
            ..Default::default()
        }
        .into_config_with(Some(mounts_file.clone()))
        .unwrap();
        let mounts = cfg.mounts.unwrap();
        assert_eq!(mounts.len(), 2);
        assert_eq!(mounts[0].name, "Alpha");
        assert_eq!(mounts[1].name, "Beta");

        // Case-colliding --mount with config file [[mounts]] fails.
        let err = ServeArgs {
            mount: vec![MountSpec {
                name: "alpha".into(),
                path: "/srv/other".into(),
                read_only: false,
            }],
            ..Default::default()
        }
        .into_config_with(Some(mounts_file.clone()))
        .unwrap_err();
        assert!(format!("{err:#}").contains("collides"), "{err:#}");

        // Explicit root_dir in config file + --mount or --multi-root fails.
        let (_d, root_file) = config_file("root_dir = \"/srv/nb\"\n");
        let err = ServeArgs {
            multi_root: true,
            ..Default::default()
        }
        .into_config_with(Some(root_file.clone()))
        .unwrap_err();
        assert!(format!("{err:#}").contains("cannot combine"), "{err:#}");

        let err = ServeArgs {
            mount: vec![MountSpec {
                name: "Work".into(),
                path: "/srv/work".into(),
                read_only: false,
            }],
            ..Default::default()
        }
        .into_config_with(Some(root_file))
        .unwrap_err();
        assert!(format!("{err:#}").contains("cannot combine"), "{err:#}");

        // [[mounts]] in config file + --root-dir fails.
        let err = ServeArgs {
            root_dir: Some("/srv/nb".into()),
            ..Default::default()
        }
        .into_config_with(Some(mounts_file))
        .unwrap_err();
        assert!(format!("{err:#}").contains("cannot combine"), "{err:#}");

        // --root-dir + --mount or --multi-root fails.
        let err = ServeArgs {
            root_dir: Some("/srv/nb".into()),
            multi_root: true,
            ..Default::default()
        }
        .into_config_with(None)
        .unwrap_err();
        assert!(format!("{err:#}").contains("cannot combine"), "{err:#}");
    }

    /// `--base-url jupyter` panicked at startup: the router was nested
    /// at a path without a leading slash.
    #[test]
    fn a_base_url_gets_a_leading_slash() {
        use super::normalize_base_url;
        for (given, want) in [
            ("jupyter", "/jupyter"),
            ("jupyter/", "/jupyter"),
            ("/jupyter/", "/jupyter"),
            ("/a/b", "/a/b"),
            ("/", ""),
            ("", ""),
        ] {
            assert_eq!(normalize_base_url(given), want, "{given:?}");
        }
    }

    #[test]
    fn flags_override_the_file_and_lists_extend_it() {
        let (_dir, path) = config_file(
            "port = 9000\ntoken = \"file\"\nbase_url = \"/a/\"\ncull_idle_secs = 30\n\
             allow_origins = [\"https://a\"]\nkernelspec_roots = [\"/k1\"]\n",
        );
        let cfg = ServeArgs {
            config: Some(path),
            port: Some(0),
            token: Some(String::new()),
            base_url: Some("/b/".into()),
            checkpoint_dir: Some("/cp".into()),
            cookie_secret_file: Some("/secret".into()),
            allow_origin: vec!["https://b".into()],
            kernelspec_root: vec!["/k2".into()],
            allow_remote_access: true,
            ..Default::default()
        }
        .into_config()
        .unwrap();
        assert_eq!(cfg.port, 0);
        assert_eq!(cfg.token.as_deref(), Some(""));
        assert_eq!(cfg.base_url, "/b/");
        assert_eq!(cfg.cull_idle_secs, 30);
        assert_eq!(cfg.checkpoint_dir, Some("/cp".into()));
        assert_eq!(cfg.cookie_secret_file, Some("/secret".into()));
        assert_eq!(cfg.allow_origins, ["https://a", "https://b"]);
        assert_eq!(
            cfg.kernelspec_roots,
            [PathBuf::from("/k1"), PathBuf::from("/k2")]
        );
        assert_eq!(cfg.allow_remote_access, Some(true));
    }

    #[test]
    fn the_default_file_is_read_from_the_config_dir() {
        let (dir, path) = config_file("port = 9001\n");
        let cfg = ServeArgs::default()
            .into_config_with(Some(path.clone()))
            .unwrap();
        assert_eq!(cfg.port, 9001);

        // --config wins over the default file.
        let (_other, other) = config_file("port = 9002\n");
        let cfg = ServeArgs {
            config: Some(other),
            ..Default::default()
        }
        .into_config_with(Some(path))
        .unwrap();
        assert_eq!(cfg.port, 9002);

        // No file is the default config.
        let cfg = ServeArgs::default().into_config_with(None).unwrap();
        assert_eq!(cfg.port, 8888);
        drop(dir);
    }

    #[test]
    fn the_default_file_falls_back_to_the_jupyter_config_dir() {
        let new = tempfile::tempdir().unwrap();
        let old = tempfile::tempdir().unwrap();
        let file = |d: &tempfile::TempDir| d.path().join(DEFAULT_CONFIG_FILE);
        let find = || find_default_config(Some(new.path()), Some(old.path()));

        // Neither: no file, no warning.
        assert_eq!(find(), DefaultConfig::default());

        // Only the old one: read it, and say where it goes now.
        std::fs::write(file(&old), "").unwrap();
        let d = find();
        assert_eq!(d.path, Some(file(&old)));
        let w = d.warning.unwrap();
        assert!(w.contains(&file(&new).display().to_string()), "{w}");

        // Both: the new one, and the old one is named as ignored.
        std::fs::write(file(&new), "").unwrap();
        let d = find();
        assert_eq!(d.path, Some(file(&new)));
        assert!(d.warning.unwrap().starts_with("ignoring "));

        // Only the new one: no warning.
        std::fs::remove_file(file(&old)).unwrap();
        assert_eq!(
            find(),
            DefaultConfig {
                path: Some(file(&new)),
                warning: None
            }
        );

        // The same dir twice (JUPYTER_CONFIG_DIR pointed at it) is no
        // fallback.
        assert_eq!(
            find_default_config(Some(new.path()), Some(new.path())).warning,
            None
        );
    }

    #[test]
    fn the_config_dir_follows_ganymede_then_xdg_then_home() {
        use super::config_dir_from;
        let home = Some(PathBuf::from("/home/u"));
        let at = |g: Option<&str>, x: Option<&str>, p: Option<&str>| {
            config_dir_from(
                g.map(Into::into),
                x.map(Into::into),
                home.clone(),
                p.map(Into::into),
            )
        };
        let p = |s: &str| Some(PathBuf::from(s));
        assert_eq!(at(None, None, None), p("/home/u/.config/ganymede"));
        assert_eq!(at(None, Some("/x"), None), p("/x/ganymede"));
        // A relative or empty XDG_CONFIG_HOME is ignored, as the spec says.
        assert_eq!(at(None, Some("rel"), None), p("/home/u/.config/ganymede"));
        assert_eq!(at(None, Some(""), None), p("/home/u/.config/ganymede"));
        // GANYMEDE_CONFIG_DIR wins, unless empty.
        assert_eq!(at(Some("/g"), Some("/x"), Some("/w")), p("/g"));
        assert_eq!(at(Some(""), Some("/x"), None), p("/x/ganymede"));
        // Windows: %APPDATA%, not XDG.
        assert_eq!(at(None, Some("/x"), Some("/w")), p("/w/ganymede"));
    }

    #[cfg(unix)]
    #[test]
    fn a_symlinked_jupyter_dir_is_one_file() {
        let new = tempfile::tempdir().unwrap();
        std::fs::write(new.path().join(DEFAULT_CONFIG_FILE), "").unwrap();
        let link = tempfile::tempdir().unwrap();
        let old = link.path().join("jupyter");
        std::os::unix::fs::symlink(new.path(), &old).unwrap();
        let d = find_default_config(Some(new.path()), Some(&old));
        assert_eq!(d.warning, None);
    }

    #[test]
    fn log_levels_take_jupyter_names() {
        use tracing::Level;
        for (s, level) in [
            ("DEBUG", Level::DEBUG),
            ("info", Level::INFO),
            ("WARN", Level::WARN),
            ("WARNING", Level::WARN),
            ("error", Level::ERROR),
            ("CRITICAL", Level::ERROR),
            ("trace", Level::TRACE),
        ] {
            assert_eq!(super::parse_log_level(s), Ok(level), "{s}");
        }
        assert!(super::parse_log_level("loud").is_err());
        assert_eq!(super::log_filter(Level::WARN), "warn,zeromq=error");
        assert!(super::log_filter(Level::DEBUG).starts_with("debug,"));
    }

    #[test]
    fn expand_home_expands_leading_tilde_only() {
        use super::expand_home;
        use std::path::Path;
        let home = Path::new("/Users/alice");
        assert_eq!(
            expand_home(Path::new("~/Library/Logs/Ganymede/server.log"), Some(home)).unwrap(),
            PathBuf::from("/Users/alice/Library/Logs/Ganymede/server.log")
        );
        assert_eq!(
            expand_home(Path::new("~"), Some(home)).unwrap(),
            PathBuf::from("/Users/alice")
        );
        assert_eq!(
            expand_home(Path::new("~bob/server.log"), Some(home)).unwrap(),
            PathBuf::from("~bob/server.log")
        );
        assert_eq!(
            expand_home(Path::new("/var/log/~/server.log"), Some(home)).unwrap(),
            PathBuf::from("/var/log/~/server.log")
        );
        assert_eq!(
            expand_home(Path::new("logs/server.log"), Some(home)).unwrap(),
            PathBuf::from("logs/server.log")
        );
        let err = expand_home(Path::new("~/server.log"), None).unwrap_err();
        assert!(err.to_string().contains("no home directory"), "{err:#}");
        let err = expand_home(Path::new("~/server.log"), Some(Path::new(""))).unwrap_err();
        assert!(err.to_string().contains("no home directory"), "{err:#}");
    }

    #[test]
    fn open_log_file_creates_private_parent_and_appends() {
        use super::open_log_file;
        use std::io::Write;

        let home = tempfile::tempdir().unwrap();
        let rel = std::path::Path::new("~/Library/Logs/Ganymede/server.log");
        let mut f = open_log_file(rel, Some(home.path())).unwrap();
        writeln!(f, "first line").unwrap();
        drop(f);

        let dir = home.path().join("Library/Logs/Ganymede");
        let file = dir.join("server.log");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir_mode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            let file_mode = std::fs::metadata(&file).unwrap().permissions().mode() & 0o777;
            assert_eq!(dir_mode, 0o700, "created log dir mode");
            assert_eq!(file_mode, 0o600, "created log file mode");
        }

        // Opening again appends rather than truncating.
        let mut f = open_log_file(rel, Some(home.path())).unwrap();
        writeln!(f, "second line").unwrap();
        drop(f);
        assert_eq!(
            std::fs::read_to_string(&file).unwrap(),
            "first line\nsecond line\n"
        );
    }

    #[test]
    fn resolve_log_file_uses_flag_then_config_and_empty_flag_disables() {
        use super::resolve_log_file;

        let (_dir, path) = config_file("log_file = \"~/Library/Logs/Ganymede/server.log\"\n");
        let args = ServeArgs::default();
        assert_eq!(
            resolve_log_file(&args, Some(&path)),
            Some(PathBuf::from("~/Library/Logs/Ganymede/server.log"))
        );

        let args = ServeArgs {
            config: Some(path.clone()),
            ..Default::default()
        };
        assert_eq!(
            resolve_log_file(&args, None),
            Some(PathBuf::from("~/Library/Logs/Ganymede/server.log"))
        );

        let args = ServeArgs {
            config: Some(path.clone()),
            log_file: Some(PathBuf::from("/tmp/cli.log")),
            ..Default::default()
        };
        assert_eq!(
            resolve_log_file(&args, None),
            Some(PathBuf::from("/tmp/cli.log"))
        );

        // An empty `--log-file ""` overrides the config key back to stderr.
        let args = ServeArgs {
            config: Some(path.clone()),
            log_file: Some(PathBuf::new()),
            ..Default::default()
        };
        assert_eq!(resolve_log_file(&args, None), None);
        let cfg = args.into_config().unwrap();
        assert_eq!(cfg.log_file, None);

        // A config with an invalid syntax yields None here so `into_config`
        // reports the parse error cleanly.
        let (_bad_dir, bad) = config_file("log_file = [broken\n");
        let args = ServeArgs {
            config: Some(bad),
            ..Default::default()
        };
        assert_eq!(resolve_log_file(&args, None), None);
    }

    #[test]
    fn unknown_keys_in_the_file_fail() {
        let (_dir, path) = config_file("port = 0\ntokn = \"x\"\n");
        let err = ServeArgs {
            config: Some(path),
            ..Default::default()
        }
        .into_config()
        .unwrap_err();
        assert!(format!("{err:#}").contains("tokn"), "{err:#}");
    }

    #[test]
    fn a_missing_file_fails() {
        let err = ServeArgs {
            config: Some("/nonexistent/ganymede.toml".into()),
            ..Default::default()
        }
        .into_config()
        .unwrap_err();
        assert!(format!("{err:#}").contains("reading"), "{err:#}");
    }

    /// A server with one connection stuck mid-request, and the sender of
    /// its stop signals.
    async fn stuck_server(
        drain: Duration,
    ) -> (
        tokio::task::JoinHandle<std::io::Result<Option<()>>>,
        tokio::sync::mpsc::Sender<()>,
        tokio::net::TcpStream,
    ) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = axum::Router::new().route("/", axum::routing::get(|| async { "ok" }));
        let (tx, rx) = tokio::sync::mpsc::channel(4);
        let server = tokio::spawn(async move {
            let mut rx = rx;
            serve_until(listener, app, &mut rx, &mut no_restarts(), drain, |_| {}).await
        });
        let mut conn = tokio::net::TcpStream::connect(addr).await.unwrap();
        // Headers without the blank line that ends them.
        conn.write_all(b"GET / HTTP/1.1\r\nHost: x\r\n")
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        (server, tx, conn)
    }

    /// Handlers see the peer address, which tailnet identity needs (#816).
    #[tokio::test]
    async fn requests_carry_the_peer_address() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = axum::Router::new().route(
            "/",
            axum::routing::get(
                |axum::extract::ConnectInfo(peer): axum::extract::ConnectInfo<
                    std::net::SocketAddr,
                >| async move { peer.ip().to_string() },
            ),
        );
        let (tx, rx) = tokio::sync::mpsc::channel(4);
        let server = tokio::spawn(async move {
            let mut rx = rx;
            serve_until(
                listener,
                app,
                &mut rx,
                &mut no_restarts(),
                Duration::from_millis(100),
                |_| {},
            )
            .await
        });
        let mut conn = tokio::net::TcpStream::connect(addr).await.unwrap();
        conn.write_all(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        tokio::io::AsyncReadExt::read_to_string(&mut conn, &mut resp)
            .await
            .unwrap();
        assert!(resp.starts_with("HTTP/1.1 200"), "{resp}");
        assert!(resp.ends_with("127.0.0.1"), "{resp}");
        tx.send(()).await.unwrap();
        server.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn an_unfinished_request_does_not_hold_shutdown_past_the_drain() {
        let (server, tx, _conn) = stuck_server(Duration::from_millis(200)).await;
        tx.send(()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .expect("server stopped after the drain")
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn a_second_signal_stops_without_waiting() {
        let (server, tx, _conn) = stuck_server(Duration::from_secs(3600)).await;
        tx.send(()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(!server.is_finished(), "still draining");
        tx.send(()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .expect("server stopped on the second signal")
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn idle_connections_close_at_once() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = tokio::sync::mpsc::channel(4);
        let server = tokio::spawn(async move {
            let mut rx = rx;
            serve_until(
                listener,
                axum::Router::new(),
                &mut rx,
                &mut no_restarts(),
                Duration::from_secs(3600),
                |_| {},
            )
            .await
        });
        let _conn = tokio::net::TcpStream::connect(addr).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        tx.send(()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .expect("graceful shutdown closed the idle connection")
            .unwrap()
            .unwrap();
    }

    #[test]
    fn parse_role_accepts_safe_tags_and_rejects_invalid_or_toml_role() {
        use super::{parse_role, Config};
        assert_eq!(parse_role("background").unwrap(), "background");
        assert_eq!(parse_role("launchd_bg-1").unwrap(), "launchd_bg-1");
        let max_len = "a".repeat(64);
        assert_eq!(parse_role(&max_len).unwrap(), max_len);
        assert!(parse_role("").is_err());
        assert!(parse_role("bad/slash").is_err());
        assert!(parse_role("bad space").is_err());
        assert!(parse_role("café").is_err());
        assert!(parse_role("日本語").is_err());
        assert!(parse_role(&"x".repeat(65)).is_err());
        assert!(
            Config::from_toml("role = \"background\"\n").is_err(),
            "role is CLI-only and must be rejected in ganymede.toml"
        );
    }
}
