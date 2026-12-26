//! `ganymede`: the command line for the engine. Every subcommand is a thin
//! layer over `ganymede-engine` (or `ganymede-server` for `serve`).

mod attach;
mod console;
mod crash;
mod grant;
mod help;
mod info;
mod lab;
mod lab_start;
mod mcp;
#[cfg(test)]
mod reference;
mod render;
mod restart;
mod ui;
mod update;

use anyhow::{bail, Context, Result};
use clap::{Args, Parser, Subcommand};
use ganymede_engine::host::in_process_pair;
use ganymede_engine::host::kernelspec as ks;
use ganymede_engine::host::testing::{FakeKernel, ReplyOrder};
use ganymede_engine::nbformat::{Cell, Notebook};
use ganymede_engine::{Engine, ExecuteOptions, Kernel, StartOptions};
use render::Terminal;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

#[derive(Parser)]
#[command(
    name = "ganymede",
    version = env!("GANYMEDE_VERSION"),
    about = "Language-agnostic Jupyter engine: kernels, notebooks, and a server",
    styles = help::STYLES
)]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
    /// Search this kernelspec root (a dir holding kernels/) first
    #[arg(long, global = true, value_name = "DIR")]
    kernelspec_root: Vec<PathBuf>,
    /// Discard kernel processes' own stdout and stderr, not cell output
    #[arg(long, short, global = true)]
    quiet: bool,
    /// Report kernel and cell status on stderr; servers log at debug
    #[arg(long, short, global = true)]
    verbose: bool,
    /// Seconds for a new kernel to answer; default 60 or config file
    #[arg(long, global = true, value_name = "SECS", alias = "startup_timeout")]
    startup_timeout: Option<u64>,
}

impl Cli {
    /// Whether this runs a server, which logs at info level by default.
    fn serves(&self) -> bool {
        matches!(
            self.cmd,
            Cmd::Serve(_) | Cmd::Lab { cmd: None, .. } | Cmd::Ui { cmd: None, .. }
        )
    }

    /// The server flags, for `serve` and `lab`: `--log-level` and
    /// `--log-file` apply before the server starts.
    fn serve_args(&self) -> Option<&ganymede_server::serve::ServeArgs> {
        match &self.cmd {
            Cmd::Serve(a) => Some(&a.serve),
            Cmd::Lab {
                cmd: None, start, ..
            }
            | Cmd::Ui {
                cmd: None, start, ..
            } => Some(&start.serve),
            _ => None,
        }
    }

    /// The default log filter when `RUST_LOG` is unset.
    fn log_filter(&self) -> &'static str {
        match (self.serves(), self.verbose) {
            (true, false) => "info,zeromq=error",
            (true, true) => "debug,zeromq=error,hyper=info,h2=info",
            (false, _) => "warn,zeromq=error",
        }
    }
}

/// A server's config from its flags, with the global flags that apply
/// to it on top: kernelspec roots, `--startup-timeout` and `-q`.
fn server_config(
    args: ganymede_server::serve::ServeArgs,
    kernelspec_roots: &[PathBuf],
    startup_timeout: Option<u64>,
    quiet: bool,
) -> Result<ganymede_server::config::Config> {
    let mut cfg = args.into_config()?;
    // `serve`'s own `--kernelspec-root` shares the global's name, so clap
    // can hand the same roots to both.
    for r in kernelspec_roots {
        if !cfg.kernelspec_roots.contains(r) {
            cfg.kernelspec_roots.push(r.clone());
        }
    }
    if let Some(t) = startup_timeout {
        cfg.startup_timeout_secs = t;
    }
    cfg.quiet |= quiet;
    Ok(cfg)
}

#[derive(Subcommand)]
enum Cmd {
    /// List, install, and remove kernelspecs.
    Kernelspec {
        #[command(subcommand)]
        cmd: KernelspecCmd,
    },
    /// Run code on a kernel and print its output.
    ///
    /// Each CODE argument and each --file is one cell, run in order. With
    /// neither, stdin is read as one cell. Exits 1 if a cell fails.
    Run(RunArgs),
    /// Interactive console on a kernel.
    ///
    /// Reads stdin as a script when it is not a terminal.
    Console {
        #[command(flatten)]
        target: Target,
    },
    /// Execute notebooks, as jupyter execute does.
    ///
    /// Outputs, execution counts, timings, and `language_info` are written
    /// as nbclient writes them. Without --output or --inplace the result
    /// is not saved, which checks that the notebook runs.
    #[command(alias = "exec")]
    Execute(ExecuteArgs),
    /// Start a kernel for other clients, as jupyter kernel does.
    ///
    /// The kernel keeps running until Ctrl-C. Other clients attach to it by
    /// the connection file this prints.
    Kernel {
        /// Kernelspec name, as `ganymede kernelspec list` shows it.
        #[arg(long, short)]
        kernel: String,
        /// Working directory for the kernel.
        #[arg(long)]
        cwd: Option<PathBuf>,
    },
    /// Run code on a kernel that is already running.
    ///
    /// The same as `run --existing CONNECTION_FILE CODE...`, but waiting at
    /// most 60 seconds per cell by default. The kernel keeps running
    /// afterwards.
    Attach {
        /// The kernel's connection file, such as the path `ganymede kernel`
        /// printed.
        connection_file: PathBuf,
        /// Code to run; one cell per argument. With none, stdin is one cell.
        code: Vec<String>,
        /// Seconds to wait for each cell. 0 waits forever.
        #[arg(long, default_value_t = 60)]
        timeout: u64,
    },
    /// Print a shell completion script.
    #[command(after_long_help = "Examples:\n  \
        ganymede completions bash > ~/.local/share/bash-completion/completions/ganymede\n  \
        ganymede completions zsh > ~/.zfunc/_ganymede")]
    Completions {
        /// The shell to complete for.
        shell: clap_complete::Shell,
    },
    /// Notebook file utilities that need no kernel.
    Nb {
        #[command(subcommand)]
        cmd: NbCmd,
    },
    /// Grant a notebook more or less of the host API than the defaults.
    ///
    /// What a notebook's cells may ask the server for through
    /// `jupyter.host()`: `read=PATH` (other notebooks it may read),
    /// `run=PATH` (notebooks it may run) and `edit_self` (its own cells). Kept by file id beside the server's
    /// file id database in the Jupyter data dir; a running server sees a
    /// change on the next call. A grant is dropped when its file is
    /// replaced outside Ganymede.
    Grant(grant::GrantArgs),
    /// Trust notebooks' HTML and JavaScript, as jupyter trust does.
    ///
    /// Records each notebook's signature with the key and database Jupyter
    /// uses (`notebook_secret` and `nbsignatures.db` in the Jupyter data
    /// dir), so the server and Jupyter render its outputs unsanitized. With
    /// no NOTEBOOK, one is read from stdin.
    Trust {
        /// Notebooks to sign. With none, one is read from stdin.
        notebooks: Vec<PathBuf>,
        /// Delete the trusted signatures and generate a new key. Every
        /// notebook becomes untrusted.
        #[arg(long)]
        reset: bool,
        /// Directory with the key and signatures instead of the Jupyter
        /// data dir.
        #[arg(long, value_name = "DIR")]
        notary_dir: Option<PathBuf>,
    },
    /// Serve JupyterLab and open it; install and remove its builds.
    ///
    /// With no subcommand, serves your home directory (or --root-dir) with
    /// JupyterLab and opens it in the browser. The subcommands install, list, and
    /// remove JupyterLab's frontend and its extensions.
    #[command(args_conflicts_with_subcommands = true)]
    Lab {
        #[command(subcommand)]
        cmd: Option<lab::LabCmd>,
        #[command(flatten)]
        start: Box<lab_start::StartArgs>,
    },
    /// Serve ganymede-ui and open it; install and remove its builds.
    ///
    /// ganymede-ui is Ganymede's own notebook app. With no subcommand,
    /// attaches to a running Ganymede server whose root holds the folder,
    /// or serves your home directory (or --root-dir) with it and opens it
    /// in the browser.
    /// The subcommands install, list, and remove it.
    #[command(args_conflicts_with_subcommands = true)]
    Ui {
        #[command(subcommand)]
        cmd: Option<ui::UiCmd>,
        /// Start a dedicated server even when a running Ganymede server covers the target folder.
        #[arg(long)]
        own_server: bool,
        #[command(flatten)]
        start: Box<lab_start::StartArgs>,
    },
    /// Serve notebook tools to an agent over MCP on stdio.
    ///
    /// Agents that start MCP servers as subprocesses (Claude Code, Codex,
    /// Cursor) run this to open, edit and run notebooks. It uses a running
    /// `ganymede serve --mcp` whose root holds the current directory, so
    /// the agent's edits show live in JupyterLab or ganymede-ui, else
    /// starts a server of its own.
    Mcp(mcp::McpArgs),
    /// Serve the Jupyter REST and websocket API.
    ///
    /// Clients such as JupyterLab and VS Code connect to it as a Jupyter
    /// server. If a running Ganymede server of the same version already
    /// covers the target folder, reports it instead of starting another
    /// unless `--own-server` is passed.
    Serve(Box<ServeCmdArgs>),
    /// Restart a running `ganymede serve` in place, keeping its kernels.
    ///
    /// The server runs its program again, so an update or a change to its
    /// config takes effect, while notebooks keep their kernels and state.
    /// It refuses while a cell runs. Terminals and language servers stop.
    /// Linux and macOS only.
    Restart(restart::RestartArgs),
    /// Check that this program can take over from a server.
    ///
    /// What the server asks it before a restart in place.
    #[command(name = "restart-check", hide = true)]
    RestartCheck {
        /// The state file format the server writes.
        #[arg(long)]
        format: u32,
        /// The server's `--ip` and `--port`.
        #[arg(long)]
        ip: String,
        #[arg(long)]
        port: u16,
        /// The root directory the server serves, canonical.
        #[arg(long, allow_hyphen_values = true)]
        running_root: Option<PathBuf>,
        /// Or each mount it serves: its name and canonical path.
        #[arg(long, num_args = 2, allow_hyphen_values = true)]
        running_mount: Vec<std::ffi::OsString>,
        /// The server's arguments.
        #[arg(last = true)]
        args: Vec<std::ffi::OsString>,
    },
    /// Show versions and every directory Ganymede uses.
    ///
    /// Prints build details; Jupyter's runtime, config, and data dirs;
    /// Ganymede's data dir with its JupyterLab installs and extensions;
    /// kernelspec roots; and where notebook trust and console history are
    /// kept.
    Info {
        /// Print one JSON object instead.
        #[arg(long)]
        json: bool,
    },
    /// Replace this binary with the latest release, as install.sh does.
    ///
    /// Downloads this platform's archive over HTTPS, checks its SHA-256,
    /// runs the new binary before it replaces anything, and leaves
    /// cdp-kernel, JupyterLab and ganymede-ui as they are.
    /// `GANYMEDE_DOWNLOAD_BASE` points at a mirror of the release downloads.
    Update(update::UpdateArgs),
    /// Panic, to check crash reporting. Debug builds only.
    #[cfg(debug_assertions)]
    #[command(hide = true)]
    DebugPanic,
}

#[derive(Args)]
struct ServeCmdArgs {
    /// Start a dedicated server even when a running Ganymede server covers the target folder.
    #[arg(long)]
    own_server: bool,
    #[command(flatten)]
    serve: ganymede_server::serve::ServeArgs,
}

#[derive(Subcommand)]
enum KernelspecCmd {
    /// List installed kernelspecs.
    List {
        /// JSON in `jupyter kernelspec list --json`'s shape.
        #[arg(long)]
        json: bool,
    },
    /// Print the directories searched, in order.
    Paths,
    /// Install a kernelspec directory (one holding kernel.json).
    Install {
        /// Directory holding `kernel.json` (and any logos or resources).
        source: PathBuf,
        /// Name to install as. Defaults to the directory's name.
        #[arg(long)]
        name: Option<String>,
        /// Install under PREFIX/share/jupyter instead of the user data dir.
        #[arg(long)]
        prefix: Option<PathBuf>,
        /// Overwrite an existing kernelspec of the same name.
        #[arg(long)]
        replace: bool,
    },
    /// Remove kernelspecs by name.
    Remove {
        /// Kernelspec names, as `ganymede kernelspec list` shows them.
        #[arg(required = true)]
        names: Vec<String>,
        /// Do not ask first. Without a terminal on stdin nothing is asked.
        #[arg(long, short = 'f', visible_short_alias = 'y')]
        force: bool,
    },
}

#[derive(Subcommand)]
enum NbCmd {
    /// Remove outputs, execution counts, and execution timings.
    Clear {
        /// The notebook to clear. Overwritten unless --output is given.
        notebook: PathBuf,
        #[command(flatten)]
        dest: Dest,
    },
    /// Write the notebook as one self-contained HTML page to share.
    ///
    /// Prose, charts and tables, with the code folded under each result.
    /// The page makes no network requests and runs no script from the
    /// notebook. Your home directory and the notebook's directory are
    /// replaced by `~` and `.` wherever they appear. Unless the code is
    /// hidden, the page carries a copy of the notebook to download, with
    /// the same replacements and without metadata or recorded parameters.
    Publish {
        /// The notebook to publish.
        notebook: PathBuf,
        /// Where to write the page; `-` is stdout. Default: the
        /// notebook's path with `.html`.
        #[arg(long, short)]
        output: Option<String>,
        /// How code shows: `folded` under a toggle, `shown`, or `hidden`.
        #[arg(long, default_value = "folded")]
        code: ganymede_engine::nbformat::CodeMode,
        /// A line under the title, such as the date.
        #[arg(long)]
        byline: Option<String>,
        /// Leave the notebook copy and its Download button out.
        #[arg(long, conflicts_with = "download")]
        no_download: bool,
        /// Put the notebook copy in even with `--code hidden`.
        #[arg(long)]
        download: bool,
    },
}

/// Which kernel to talk to: a kernelspec to launch, or a running kernel.
#[derive(Args, Clone)]
struct Target {
    /// Kernelspec name, or `fake`.
    #[arg(long, short, required_unless_present = "existing")]
    kernel: Option<String>,
    /// Connection file of a running kernel instead of launching one. A
    /// bare name such as `kernel-<id>.json` or `<id>` is also looked for
    /// in the Jupyter runtime dir; with no value, the newest kernel there.
    #[arg(
        long,
        conflicts_with = "kernel",
        value_name = "CONNECTION_FILE",
        num_args = 0..=1,
        default_missing_value = "",
        // Allows the empty value that means "newest".
        value_parser = clap::builder::TypedValueParser::map(
            clap::builder::OsStringValueParser::new(),
            PathBuf::from
        )
    )]
    existing: Option<PathBuf>,
    /// Working directory for a launched kernel.
    #[arg(long)]
    cwd: Option<PathBuf>,
    /// Added to a launched kernel's environment (`execute -p`).
    #[arg(skip)]
    env: Vec<(String, String)>,
}

#[derive(Args)]
struct RunArgs {
    #[command(flatten)]
    target: Target,
    /// Code to run; one cell per argument.
    code: Vec<String>,
    /// File whose contents are one cell. Repeatable; runs after CODE.
    #[arg(long, short)]
    file: Vec<PathBuf>,
    /// Print one JSON object per cell (status, count, nbformat outputs)
    /// instead of rendering output. A cell that could not finish (a
    /// timeout, a dead kernel) gets `"status": "incomplete"` and an
    /// `error`. The kernel's input requests get an empty reply.
    #[arg(long)]
    json: bool,
    /// Seconds to wait for each cell. 0 waits forever.
    #[arg(long, default_value_t = 0)]
    timeout: u64,
    /// Interrupt each cell after this many milliseconds, to check how a
    /// kernel handles an interrupt.
    #[arg(long, value_name = "MS")]
    interrupt_after_ms: Option<u64>,
    /// Keep running cells after one fails.
    #[arg(long)]
    keep_going: bool,
}

#[derive(Args)]
struct ExecuteArgs {
    /// Notebooks to execute, each on its own kernel, in order.
    #[arg(required = true)]
    notebooks: Vec<PathBuf>,
    #[command(flatten)]
    dest: Dest,
    /// Kernelspec name. Defaults to each notebook's
    /// `metadata.kernelspec.name`.
    #[arg(long, short, alias = "kernel_name")]
    kernel: Option<String>,
    /// Record errors and keep going.
    #[arg(long)]
    allow_errors: bool,
    /// Error names that do not stop execution. Repeatable.
    #[arg(long, value_name = "ENAME", alias = "allow-error-names")]
    allow_error_name: Vec<String>,
    /// Stop on every error, overriding the allowances and
    /// `raises-exception` tags.
    #[arg(long)]
    force_raise_errors: bool,
    /// Seconds per cell. 0 waits forever.
    #[arg(long, default_value_t = 0)]
    timeout: u64,
    /// Cells with this tag are skipped.
    #[arg(
        long,
        default_value = "skip-execution",
        aliases = ["skip-cells-with-tag", "skip_cells_with_tag"]
    )]
    skip_tag: String,
    /// Merge each cell's streams and resolve carriage returns.
    #[arg(long)]
    coalesce_streams: bool,
    /// Do not record `metadata.execution` timings.
    #[arg(long)]
    no_timing: bool,
    /// Do not save widget state in `metadata.widgets`.
    #[arg(long)]
    no_widget_state: bool,
    /// A parameter for the run, `NAME=VALUE`. Repeatable. VALUE is read
    /// as JSON when it parses (`7`, `true`, `[1,2]`), else as a string.
    /// The kernel gets them as a JSON object in `GANYMEDE_PARAMS`.
    #[arg(long = "param", short = 'p', value_name = "NAME=VALUE")]
    params: Vec<String>,
    /// Parameters from a file holding a JSON object; `-p` wins.
    #[arg(long, value_name = "FILE")]
    params_file: Option<PathBuf>,
    /// Print each notebook's named results on stdout, as one JSON line:
    /// `{"path", "status", "results"}`.
    #[arg(long)]
    results: bool,
    /// Check the named results against the expected values in FILE (a
    /// JSON object with `results` and an optional `tolerance`; the file
    /// format is under Expected results). Implies `--results`: the line gains `checks`.
    /// Exits 1 when a check fails. Takes one notebook.
    #[arg(long, value_name = "FILE", conflicts_with = "expect_from")]
    expect: Option<PathBuf>,
    /// Take the expected values from SOURCE instead of an `--expect` file.
    /// A `.ipynb` is run first (same parameters, grants and
    /// timeout, on its own kernelspec, not `--kernel`, and never saved) and its named results are the expected
    /// values; if that run fails, the target does not run and the exit
    /// status is 1. Any other SOURCE is a saved `--results` line (one
    /// line, `status` ok, with `results`). Every result the reference has
    /// is checked; the target's other results are ignored. Same rules as
    /// `--expect`: implies `--results`, takes one notebook, exits 1 when a
    /// check fails.
    #[arg(long, value_name = "SOURCE")]
    expect_from: Option<PathBuf>,
    /// The tolerance for every result checked by `--expect-from`:
    /// `rel=X`, `abs=Y` or `rel=X,abs=Y` (finite, not negative). Without
    /// it the defaults of `--expect` apply (`rel` 1e-9, `abs` 0).
    #[arg(
        long,
        value_name = "rel=X,abs=Y",
        requires = "expect_from",
        value_parser = parse_tolerance
    )]
    tolerance: Option<Tolerance>,
    /// A host API grant for the notebooks' kernels (docs/host-api.md):
    /// `read=PATH` a path they may read, `run=PATH` a notebook they may
    /// run. Repeatable. A key given replaces the config file's `[host]`
    /// default; PATH is relative to the current directory, `""` is all
    /// of it.
    #[arg(long = "grant", value_name = "KEY=PATH")]
    grants: Vec<String>,
}

/// The host API grants for `ganymede execute`: `base`, the config file's
/// `[host]`, with each key `grants` names replaced. Its kernels have no
/// `self.*` calls: the run writes the notebook itself when it ends.
fn execute_grants(
    base: ganymede_server::host::HostConfig,
    grants: &[String],
) -> Result<ganymede_server::host::HostConfig> {
    let mut read: Option<Vec<String>> = None;
    let mut run: Option<Vec<String>> = None;
    for g in grants {
        let Some((key, path)) = g.split_once('=') else {
            return Err(Usage(format!("--grant {g:?}: use read=PATH or run=PATH")).into());
        };
        let list = match key {
            "read" => &mut read,
            "run" => &mut run,
            _ => {
                return Err(Usage(format!(
                    "--grant {g:?}: use read=PATH or run=PATH (execute has no edit_self)"
                ))
                .into())
            }
        };
        let path = grant::grant_path(key, path).map_err(|e| Usage(format!("--grant: {e}")))?;
        let list = list.get_or_insert_with(Vec::new);
        if !list.contains(&path) {
            list.push(path);
        }
    }
    Ok(ganymede_server::host::HostConfig {
        read: read.unwrap_or(base.read),
        run: run.unwrap_or(base.run),
        edit_self: false,
    })
}

/// What `ganymede execute` answers its kernels' host calls with, rooted
/// at the current directory. `None`, with a warning, when it can't start:
/// the notebooks still run, with no host comm.
fn execute_host(
    grants: &[String],
    kernelspec_roots: &[PathBuf],
    startup_timeout: Option<u64>,
    quiet: bool,
) -> Result<Option<ganymede_server::serve::LocalHost>> {
    // A config file that doesn't parse leaves the run without a host comm,
    // as a host that can't start does: `execute` worked without one before.
    let default = ganymede_server::serve::default_config();
    if let Some(w) = &default.warning {
        tracing::warn!("{w}");
    }
    let mut cfg = match default
        .path
        .and_then(|p| std::fs::read_to_string(p).ok())
        .map(|text| ganymede_server::config::Config::from_toml(&text))
    {
        None => Default::default(),
        Some(Ok(cfg)) => cfg,
        Some(Err(e)) => {
            execute_grants(Default::default(), grants)?;
            eprintln!("ganymede: no host API for this run: the config file: {e}");
            return Ok(None);
        }
    };
    cfg.host = execute_grants(cfg.host, grants)?;
    // As `serve` takes them: the config's roots, then the flags'.
    for r in kernelspec_roots {
        if !cfg.kernelspec_roots.contains(r) {
            cfg.kernelspec_roots.push(r.clone());
        }
    }
    if let Some(t) = startup_timeout {
        cfg.startup_timeout_secs = t;
    }
    cfg.quiet |= quiet;
    let root = std::env::current_dir().context("the current directory")?;
    match ganymede_server::serve::LocalHost::new(&cfg, &root) {
        Ok(h) => Ok(Some(h)),
        Err(e) => {
            eprintln!("ganymede: no host API for this run: {}", error_chain(&e));
            Ok(None)
        }
    }
}

/// `path`'s API path under the current directory, as `ganymede grant`
/// finds it, if it is under it.
fn api_path_of(path: &Path) -> Option<String> {
    let root = std::env::current_dir().ok()?.canonicalize().ok()?;
    grant::api_path(&root, path).ok()
}

#[derive(Args, Clone)]
struct Dest {
    /// Where to write the result. `-` is stdout. `{notebook_name}` is
    /// replaced by the input's name without extension.
    #[arg(long, short, conflicts_with = "inplace")]
    output: Option<String>,
    /// Overwrite the input.
    #[arg(long)]
    inplace: bool,
}

impl Dest {
    /// `None`: do not save. `Some(None)`: stdout.
    fn resolve(&self, input: &Path) -> Option<Option<PathBuf>> {
        if self.inplace {
            return Some(Some(input.to_path_buf()));
        }
        let out = self.output.as_ref()?;
        if out == "-" {
            return Some(None);
        }
        let stem = input
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_default();
        Some(Some(PathBuf::from(out.replace("{notebook_name}", &stem))))
    }
}

fn main() -> ExitCode {
    // First, before any thread starts: it reads and removes a variable no
    // kernel may inherit. Dropped on any way out below, it ends the kernels
    // a restart in place handed on.
    #[cfg(unix)]
    let resume = match ganymede_server::restart::resume_from_env() {
        Ok(resume) => resume,
        Err(e) => {
            eprintln!("ganymede: {}", error_chain(&e));
            return ExitCode::FAILURE;
        }
    };
    #[cfg(unix)]
    let resuming = resume.is_some();
    #[cfg(not(unix))]
    let resuming = false;
    let cli = {
        use clap::FromArgMatches;
        let parsed = help::command()
            .try_get_matches()
            .and_then(|m| Cli::from_arg_matches(&m));
        match parsed {
            Ok(cli) => cli,
            Err(e) => {
                // `exit` runs no destructors.
                #[cfg(unix)]
                drop(resume);
                e.exit()
            }
        }
    };
    // Fixed now, before the login shell's `PATH` can change what a bare
    // name finds.
    let mut in_place = match &cli.cmd {
        Cmd::Serve(_) => in_place(),
        _ => None,
    };
    let config = crash::config_text(cli.serve_args().and_then(|a| a.config.as_deref()));
    let opted_in = crash::opted_in(std::env::var_os(crash::ENV).as_deref(), config.as_deref());
    // Before any thread starts, and any kernel: kernels the server launches
    // inherit this, and cdp-kernel reports its own crashes only when it is
    // set. After a restart in place the server's own setting is inherited,
    // and is taken back when the user no longer opts in.
    #[cfg(unix)]
    let carried = resume.as_ref().and_then(|r| r.kernel_env());
    #[cfg(not(unix))]
    let carried = None;
    let (change, replaced) =
        crash::kernel_env(opted_in, carried, std::env::var_os(crash::KERNEL_ENV));
    match change {
        Some(Some(value)) => std::env::set_var(crash::KERNEL_ENV, value),
        Some(None) => std::env::remove_var(crash::KERNEL_ENV),
        None => {}
    }
    if let Some(in_place) = &mut in_place {
        in_place.kernel_env = replaced;
    }
    // Before any thread starts (including Sentry's transport thread and
    // Tokio's worker pool): adopt the login shell's PATH (#999) while the
    // process is single-threaded, and log the outcome once tracing is up.
    // A restart in place has the `PATH` the server took already, and may
    // start no process before it has its kernels back.
    let login_path = cli.serve_args().filter(|_| !resuming).map(|args| {
        ganymede_server::login_path::adopt_login_shell_path(login_shell_path_enabled(
            args,
            config.as_deref(),
        ))
    });
    #[cfg(feature = "crash-reporting")]
    let (_reporting, extra) = crash::maybe_start(opted_in, crash::DSN).unzip();
    #[cfg(not(feature = "crash-reporting"))]
    let extra = None;
    if let Err(e) =
        ganymede_server::serve::init_logging_with(cli.log_filter(), cli.serve_args(), extra)
    {
        eprintln!("ganymede: {}", error_chain(&e));
        return ExitCode::FAILURE;
    }
    if opted_in && !cfg!(feature = "crash-reporting") {
        tracing::warn!(
            "crash reporting is on, but this build can't send reports (built without the crash-reporting feature)"
        );
    }
    let server_cfg = match cli.serve_args() {
        Some(args) => match server_config(
            args.clone(),
            &cli.kernelspec_root,
            cli.startup_timeout,
            cli.quiet,
        ) {
            Ok(cfg) => {
                if let Some(outcome) = login_path {
                    outcome.log();
                }
                Some(cfg)
            }
            Err(e) => {
                eprintln!("ganymede: {}", error_chain(&e));
                return ExitCode::FAILURE;
            }
        },
        None => None,
    };
    #[cfg(unix)]
    let serves_in_place = matches!(cli.cmd, Cmd::Serve(_));
    let serve = Serving {
        in_place,
        #[cfg(unix)]
        resume,
    };
    let run = move || {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("tokio runtime");
        match rt.block_on(dispatch(cli, server_cfg, serve)) {
            Ok(code) => code,
            Err(e) => {
                eprintln!("ganymede: {}", error_chain(&e));
                if e.is::<Usage>() {
                    ExitCode::from(2)
                } else {
                    ExitCode::FAILURE
                }
            }
        }
    };
    // A server that can restart in place forks its kernels from this
    // thread, so on Linux they live through every `exec` it makes.
    #[cfg(unix)]
    if serves_in_place {
        return match ganymede_engine::host::handoff::host_kernels_on_this_thread(run) {
            Ok(code) => code,
            Err(e) => {
                eprintln!("ganymede: {e}");
                ExitCode::FAILURE
            }
        };
    }
    run()
}

/// What only `ganymede serve` gives the server.
struct Serving {
    in_place: Option<ganymede_server::restart::InPlace>,
    /// What a restart in place handed on.
    #[cfg(unix)]
    resume: Option<ganymede_server::restart::Resume>,
}

/// How this process would be run again. `None`, with a note on stderr, when
/// its program can't be told, and on Windows, which has no `exec`.
fn in_place() -> Option<ganymede_server::restart::InPlace> {
    if !cfg!(unix) {
        return None;
    }
    let mut args = std::env::args_os();
    let argv0 = args.next();
    match ganymede_server::restart::program_path(argv0.as_deref()) {
        Ok(program) => Some(ganymede_server::restart::InPlace {
            program,
            args: args.collect(),
            kernel_env: None,
        }),
        Err(e) => {
            eprintln!("ganymede: can't restart in place: {e}");
            None
        }
    }
}

/// The hidden `restart-check`: fails when this build can't take over from a
/// server that writes state `format` and was started with `args`. It changes
/// nothing.
fn restart_check(
    format: u32,
    running: (&str, u16),
    serving: &ganymede_server::restart::Served,
    args: &[std::ffi::OsString],
) -> Result<()> {
    use clap::FromArgMatches;
    let reads = ganymede_server::restart::STATE_FORMAT;
    if format != reads {
        bail!("the server writes state format {format}, and this build reads {reads}");
    }
    let argv = std::iter::once(std::ffi::OsString::from("ganymede")).chain(args.iter().cloned());
    let matches = help::command().try_get_matches_from(argv)?;
    let cli = Cli::from_arg_matches(&matches)?;
    let Cmd::Serve(serve) = &cli.cmd else {
        bail!("the server's arguments don't run `serve`");
    };
    let cfg = server_config(
        serve.serve.clone(),
        &cli.kernelspec_root,
        cli.startup_timeout,
        cli.quiet,
    )?;
    ganymede_server::serve::check_takeover(&cfg, &serve.serve, running, serving)
}

/// Whether the pre-runtime login-shell PATH step should run: the CLI flag
/// or `path_from_login_shell = true` in the config file's text. A config
/// file that doesn't parse counts as false here; `server_config` reports
/// the parse error right after logging is set up.
fn login_shell_path_enabled(
    args: &ganymede_server::serve::ServeArgs,
    config: Option<&str>,
) -> bool {
    args.path_from_login_shell
        || config
            .and_then(|text| ganymede_server::config::Config::from_toml(text).ok())
            .is_some_and(|c| c.path_from_login_shell)
}

/// A usage error found after parsing, which exits 2 as clap's own do.
#[derive(Debug)]
struct Usage(String);

impl std::fmt::Display for Usage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Usage {}

/// The error and its causes joined by `: `, skipping a cause whose text
/// its parent already includes (many errors print their source in their
/// own message, so `{:#}` would show it twice).
fn error_chain(e: &anyhow::Error) -> String {
    let mut parts: Vec<String> = Vec::new();
    for cause in e.chain() {
        let s = cause.to_string();
        if parts.last().is_some_and(|prev| prev.contains(&s)) {
            continue;
        }
        parts.push(s);
    }
    parts.join(": ")
}

async fn dispatch(
    cli: Cli,
    server_cfg: Option<ganymede_server::config::Config>,
    serving: Serving,
) -> Result<ExitCode> {
    let mut b = Engine::builder()
        .quiet(cli.quiet)
        .startup_timeout(Duration::from_secs(cli.startup_timeout.unwrap_or(60)));
    for r in &cli.kernelspec_root {
        b = b.kernelspec_root(r);
    }
    let engine = b.build();
    let verbose = cli.verbose;
    match cli.cmd {
        Cmd::Kernelspec { cmd } => kernelspec(&engine, &cli.kernelspec_root, cmd),
        Cmd::Run(args) => run(&engine, args, verbose).await,
        Cmd::Console { target } => {
            let mut stop = StopSignals::new()?;
            let kernel = Arc::new(open(&engine, &target, verbose).await?);
            let r = tokio::select! {
                r = console::run(kernel.clone()) => r,
                sig = stop.recv() => {
                    stop_kernel(&kernel, &target).await;
                    // The line editor holds a blocking thread on stdin,
                    // which would keep the runtime from shutting down.
                    std::process::exit(128 + sig);
                }
            };
            close(&kernel, &target).await?;
            r.map(|()| ExitCode::SUCCESS)
        }
        Cmd::Execute(args) => {
            let host = execute_host(
                &args.grants,
                &cli.kernelspec_root,
                cli.startup_timeout,
                cli.quiet,
            )?;
            let r = execute(&engine, args, verbose, host.as_ref()).await;
            if let Some(h) = &host {
                h.shutdown().await;
            }
            r
        }
        Cmd::Kernel { kernel, cwd } => standalone_kernel(&engine, &kernel, cwd).await,
        Cmd::Attach {
            connection_file,
            code,
            timeout,
        } => {
            let args = RunArgs {
                target: Target {
                    kernel: None,
                    existing: Some(connection_file),
                    cwd: None,
                    env: vec![],
                },
                code,
                file: vec![],
                json: false,
                timeout,
                interrupt_after_ms: None,
                keep_going: false,
            };
            run(&engine, args, verbose).await
        }
        Cmd::Nb {
            cmd: NbCmd::Clear { notebook, dest },
        } => {
            let mut nb = ganymede_engine::nbformat::read_file(&notebook)
                .with_context(|| format!("reading {}", notebook.display()))?;
            clear_outputs(&mut nb);
            let dest = dest.resolve(&notebook).unwrap_or(Some(notebook.clone()));
            write_notebook(&nb, dest.as_deref())?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Nb {
            cmd:
                NbCmd::Publish {
                    notebook,
                    output,
                    code,
                    byline,
                    no_download,
                    download,
                },
        } => {
            let download =
                download || (!no_download && code != ganymede_engine::nbformat::CodeMode::Hidden);
            publish(&notebook, output.as_deref(), code, byline, download)?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Completions { shell } => {
            use clap::CommandFactory;
            clap_complete::generate(
                shell,
                &mut Cli::command(),
                "ganymede",
                &mut std::io::stdout(),
            );
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Trust {
            notebooks,
            reset,
            notary_dir,
        } => trust(&notebooks, reset, notary_dir),
        Cmd::Grant(args) => tokio::task::spawn_blocking(move || grant::run(args)).await?,
        // Blocking HTTP and file I/O, off the async workers.
        Cmd::Lab { cmd: Some(cmd), .. } => {
            tokio::task::spawn_blocking(move || lab::run(cmd)).await?
        }
        Cmd::Lab { cmd: None, start } => {
            let lab_start::StartArgs {
                no_browser,
                no_redirect_file,
                ..
            } = *start;
            let browser = lab_start::Browser {
                no_browser,
                no_redirect_file,
            };
            let cfg = server_cfg.expect("server config prepared for lab");
            lab_start::run(cfg, browser, true).await?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Ui { cmd: Some(cmd), .. } => tokio::task::spawn_blocking(move || ui::run(cmd)).await?,
        Cmd::Ui {
            cmd: None,
            own_server,
            start,
        } => {
            let lab_start::StartArgs {
                no_browser,
                no_redirect_file,
                ..
            } = *start;
            let browser = lab_start::Browser {
                no_browser,
                no_redirect_file,
            };
            let mut cfg = server_cfg.expect("server config prepared for ui");
            if !own_server && cfg.mounts.is_none() {
                if let Ok(target) = cfg.root_dir.canonicalize() {
                    match tokio::task::spawn_blocking(move || attach::discover_api(&target, false))
                        .await?
                    {
                        attach::DiscoverOutcome::Attach(server) => {
                            let (display_url, open_url) = attach::ui_urls(&server);
                            eprintln!("{}", attach::attached_message("ui", &server));
                            println!("{display_url}");
                            if !browser.no_browser {
                                let redirect = (!browser.no_redirect_file
                                    && server.token.is_some())
                                .then(|| attach::write_attach_redirect(server.pid, &open_url))
                                .flatten();
                                lab_start::open_browser(&open_url, redirect.as_deref());
                            }
                            return Ok(ExitCode::SUCCESS);
                        }
                        attach::DiscoverOutcome::None {
                            mismatched,
                            mcp_unavailable,
                        } => {
                            attach::warn_not_attached("ui", &mismatched, &mcp_unavailable);
                        }
                    }
                }
            }
            if cfg.static_dir.is_none() {
                cfg.static_dir = Some(ui::newest()?);
            }
            lab_start::run(cfg, browser, false).await?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Serve(args) => {
            let own_server = args.own_server;
            let cfg = server_cfg.expect("server config prepared for serve");
            let require_mcp = cfg.mcp_enabled;
            #[cfg(unix)]
            let resuming = serving.resume.is_some();
            #[cfg(not(unix))]
            let resuming = false;
            // Not after a restart in place: another server covering the
            // folder may have started since, and attaching to it would end
            // this one, and its kernels.
            if !own_server && !resuming && cfg.mounts.is_none() {
                if let Ok(target) = cfg.root_dir.canonicalize() {
                    match tokio::task::spawn_blocking(move || {
                        attach::discover_api(&target, require_mcp)
                    })
                    .await?
                    {
                        attach::DiscoverOutcome::Attach(server) => {
                            eprintln!("{}", attach::attached_message("serve", &server));
                            println!("{}", server.url);
                            return Ok(ExitCode::SUCCESS);
                        }
                        attach::DiscoverOutcome::None {
                            mismatched,
                            mcp_unavailable,
                        } => {
                            attach::warn_not_attached("serve", &mismatched, &mcp_unavailable);
                        }
                    }
                }
            }
            // The update check is `check_for_updates`' to turn on (#956);
            // the server only gets a way to make it.
            let startup = ganymede_server::serve::Startup {
                restart: serving.in_place,
                #[cfg(unix)]
                resume: serving.resume,
                ..update::server_startup()
            };
            ganymede_server::serve::run_with(cfg, startup).await?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Restart(args) => tokio::task::spawn_blocking(move || restart::run(args)).await?,
        Cmd::RestartCheck {
            format,
            ip,
            port,
            running_root,
            running_mount,
            args,
        } => {
            let serving = match running_root {
                Some(root) => vec![(None, root)],
                None => running_mount
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|[name, path]| (Some(name.to_string_lossy().into_owned()), path.into()))
                    .collect(),
            };
            restart_check(format, (&ip, port), &serving, &args)?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Mcp(args) => {
            mcp::run(args, &cli.kernelspec_root, cli.startup_timeout).await?;
            Ok(ExitCode::SUCCESS)
        }
        Cmd::Info { json } => info::run(&engine, &cli.kernelspec_root, json),
        Cmd::Update(args) => tokio::task::spawn_blocking(move || update::run(args)).await?,
        #[cfg(debug_assertions)]
        Cmd::DebugPanic => panic!("ganymede debug-panic: a test crash"),
    }
}

// ----- kernels -------------------------------------------------------------

async fn open(engine: &Engine, t: &Target, verbose: bool) -> Result<Kernel> {
    let kernel = if let Some(cf) = &t.existing {
        engine.attach(cf).await.with_context(|| {
            if cf.as_os_str().is_empty() {
                "attaching to the newest kernel".to_string()
            } else {
                format!("attaching to {}", cf.display())
            }
        })?
    } else {
        let name = t.kernel.as_deref().expect("clap requires a kernel");
        if name == "fake" {
            let (host, side) = in_process_pair(64);
            FakeKernel::spawn(side, ReplyOrder::ReplyThenIdle);
            engine.adopt(host).await?
        } else {
            engine
                .start_with(
                    name,
                    StartOptions {
                        cwd: t.cwd.clone(),
                        env: t.env.clone(),
                    },
                )
                .await
                .with_context(|| format!("starting kernel {name}"))?
        }
    };
    if verbose {
        let info = kernel.info();
        eprintln!(
            "kernel: {} {} (protocol {}, language {})",
            info.implementation,
            info.implementation_version,
            info.protocol_version,
            info.language_info.name
        );
    }
    Ok(kernel)
}

/// Shut down kernels we launched; leave attached ones running.
async fn close(kernel: &Kernel, t: &Target) -> Result<()> {
    if t.existing.is_none() {
        kernel.shutdown().await?;
    }
    Ok(())
}

/// Interrupt the kernel on Ctrl-C until the returned guard is dropped. A
/// second Ctrl-C within [`ESCALATE_WINDOW`] goes to `stop` as SIGINT, so
/// a kernel that ignores interrupts can still be stopped, as with
/// `jupyter console`.
fn interrupt_on_ctrl_c(kernel: &Arc<Kernel>, stop: &StopSignals) -> AbortOnDrop {
    let k = kernel.clone();
    let escalate = stop.escalate.clone();
    AbortOnDrop(tokio::spawn(async move {
        let mut last: Option<tokio::time::Instant> = None;
        while tokio::signal::ctrl_c().await.is_ok() {
            let now = tokio::time::Instant::now();
            if last.is_some_and(|t| now - t < ESCALATE_WINDOW) {
                let _ = escalate.send(libc_sig::INT).await;
                return;
            }
            last = Some(now);
            eprintln!("interrupting (Ctrl-C again to stop)");
            if let Err(e) = k.interrupt().await {
                eprintln!("interrupt failed: {e}");
            }
        }
    }))
}

const ESCALATE_WINDOW: Duration = Duration::from_secs(2);

/// SIGTERM and SIGHUP, for commands that hold a kernel. The kernel runs
/// in its own process group, so a terminal hangup or `timeout(1)` reaches
/// only us; without a handler it would outlive us. Registered before the
/// kernel starts so no signal falls between handlers.
struct StopSignals {
    #[cfg(unix)]
    term: tokio::signal::unix::Signal,
    #[cfg(unix)]
    hup: tokio::signal::unix::Signal,
    /// A repeated Ctrl-C, from [`interrupt_on_ctrl_c`].
    escalate: tokio::sync::mpsc::Sender<i32>,
    escalated: tokio::sync::mpsc::Receiver<i32>,
}

impl StopSignals {
    fn new() -> Result<Self> {
        let (escalate, escalated) = tokio::sync::mpsc::channel(1);
        #[cfg(unix)]
        {
            use tokio::signal::unix::{signal, SignalKind};
            Ok(StopSignals {
                term: signal(SignalKind::terminate()).context("SIGTERM handler")?,
                hup: signal(SignalKind::hangup()).context("SIGHUP handler")?,
                escalate,
                escalated,
            })
        }
        #[cfg(not(unix))]
        {
            Ok(StopSignals {
                escalate,
                escalated,
            })
        }
    }

    /// Resolves with the signal number.
    async fn recv(&mut self) -> i32 {
        #[cfg(unix)]
        {
            tokio::select! {
                _ = self.term.recv() => libc_sig::TERM,
                _ = self.hup.recv() => libc_sig::HUP,
                Some(sig) = self.escalated.recv() => sig,
            }
        }
        #[cfg(not(unix))]
        {
            match self.escalated.recv().await {
                Some(sig) => sig,
                None => std::future::pending().await,
            }
        }
    }
}

mod libc_sig {
    pub const INT: i32 = 2;
    #[cfg(unix)]
    pub const TERM: i32 = 15;
    #[cfg(unix)]
    pub const HUP: i32 = 1;
}

/// On a stop signal: shut down a kernel we launched; interrupt an attached
/// one so it is not left busy with our cell.
async fn stop_kernel(kernel: &Kernel, t: &Target) {
    eprintln!("ganymede: stopping kernel");
    let r = if t.existing.is_some() {
        kernel.interrupt().await
    } else {
        kernel.shutdown().await
    };
    if let Err(e) = r {
        eprintln!("ganymede: {e}");
    }
}

fn exit_on_signal(sig: i32) -> ExitCode {
    ExitCode::from((128 + sig) as u8)
}

struct AbortOnDrop(tokio::task::JoinHandle<()>);
impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn run(engine: &Engine, args: RunArgs, verbose: bool) -> Result<ExitCode> {
    let mut cells = args.code.clone();
    for f in &args.file {
        cells.push(std::fs::read_to_string(f).with_context(|| format!("reading {}", f.display()))?);
    }
    let stdin_is_code = cells.is_empty();
    if stdin_is_code {
        let mut code = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut code).context("reading stdin")?;
        if code.trim().is_empty() {
            return Err(Usage("no code: pass CODE or --file, or pipe code on stdin".into()).into());
        }
        cells.push(code);
    }
    let mut stop = StopSignals::new()?;
    let kernel = Arc::new(open(engine, &args.target, verbose).await?);
    let _guard = interrupt_on_ctrl_c(&kernel, &stop);
    let opts = ExecuteOptions {
        // Input comes from the terminal only when stdin is not the code.
        allow_stdin: !stdin_is_code && !args.json,
        stop_on_error: !args.keep_going,
        timeout: (args.timeout > 0).then(|| Duration::from_secs(args.timeout)),
        ..Default::default()
    };
    let r = tokio::select! {
        r = run_cells(&kernel, &args, &cells, &opts, verbose) => r,
        sig = stop.recv() => {
            stop_kernel(&kernel, &args.target).await;
            return Ok(exit_on_signal(sig));
        }
    };
    close(&kernel, &args.target).await?;
    Ok(if r? {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    })
}

/// Run each cell; `Ok(true)` when a cell failed.
async fn run_cells(
    kernel: &Arc<Kernel>,
    args: &RunArgs,
    cells: &[String],
    opts: &ExecuteOptions,
    verbose: bool,
) -> Result<bool> {
    let mut failed = false;
    for (i, code) in cells.iter().enumerate() {
        let interrupter = args.interrupt_after_ms.map(|ms| {
            let k = kernel.clone();
            AbortOnDrop(tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(ms)).await;
                let _ = k.interrupt().await;
            }))
        });
        let r = if args.json {
            kernel
                .execute_with(code, opts, &mut ganymede_engine::NoHandler)
                .await
        } else {
            let mut term = Terminal {
                stdin_allowed: opts.allow_stdin,
            };
            kernel.execute_with(code, opts, &mut term).await
        };
        drop(interrupter);
        let r = match r {
            Ok(r) => r,
            Err(e) => {
                let e = anyhow::Error::from(e).context(format!("cell {i}"));
                if args.json {
                    // So a consumer can tell "stopped here" from "ended".
                    println!(
                        "{}",
                        serde_json::json!({
                            "cell": i,
                            "status": "incomplete",
                            "error": error_chain(&e),
                        })
                    );
                }
                return Err(e);
            }
        };
        if args.json {
            println!("{}", render::json_line(i, &r));
        }
        if verbose {
            eprintln!(
                "[{}] {}",
                r.execution_count.map(|n| n.to_string()).unwrap_or_default(),
                r.reply["status"].as_str().unwrap_or("?")
            );
        }
        if !r.is_ok() {
            failed = true;
            if !args.keep_going {
                break;
            }
        }
    }
    Ok(failed)
}

/// Refuse, before running anything, notebooks that `--output` would save
/// to one file, such as `a/x.ipynb` and `b/x.ipynb` with
/// `{notebook_name}-out.ipynb`: each would overwrite the one before.
fn same_output(dest: &Dest, notebooks: &[PathBuf]) -> Result<()> {
    if dest.inplace {
        return Ok(());
    }
    let mut seen: std::collections::HashMap<PathBuf, &Path> = Default::default();
    for input in notebooks {
        let Some(Some(out)) = dest.resolve(input) else {
            continue;
        };
        let key = std::path::absolute(&out).unwrap_or(out.clone());
        if let Some(first) = seen.insert(key, input) {
            bail!(
                "{} and {} would both be saved to {}",
                first.display(),
                input.display(),
                out.display()
            );
        }
    }
    Ok(())
}

async fn execute(
    engine: &Engine,
    args: ExecuteArgs,
    verbose: bool,
    host: Option<&ganymede_server::serve::LocalHost>,
) -> Result<ExitCode> {
    if args.notebooks.len() > 1 {
        if let Some(o) = &args.dest.output {
            if !o.contains("{notebook_name}") {
                bail!("with several notebooks, --output must contain {{notebook_name}}");
            }
        }
    }
    same_output(&args.dest, &args.notebooks)?;
    let mut expect = match &args.expect {
        Some(file) => {
            if args.notebooks.len() > 1 {
                return Err(Usage("--expect takes one notebook".into()).into());
            }
            Some(read_expect(file)?)
        }
        None => None,
    };
    // A reference notebook is run below, once the options are built; a
    // saved line is read now, so a mistake in it is found before anything
    // runs.
    let mut reference_nb = None;
    if let Some(source) = &args.expect_from {
        if args.notebooks.len() > 1 {
            return Err(Usage("--expect-from takes one notebook".into()).into());
        }
        if is_notebook_file(source) {
            reference_nb = Some(source);
        } else {
            let results = read_saved_results(source)?;
            expect = Some(expectation_from(&results, args.tolerance)?);
        }
    }
    // `--expect` and `--expect-from` print the results line, with its checks.
    let print = args.results || expect.is_some() || args.expect_from.is_some();
    if print && args.dest.output.as_deref() == Some("-") {
        let flag = if args.results {
            "--results"
        } else if args.expect_from.is_some() {
            "--expect-from"
        } else {
            "--expect"
        };
        return Err(Usage(format!("{flag} and --output - both write to stdout")).into());
    }
    let params = run_params(&args.params, args.params_file.as_deref())?;
    // Always set, `{}` without parameters, so a kernel never inherits a
    // parent run's GANYMEDE_PARAMS (a notebook that runs another).
    let env = vec![(
        ganymede_engine::nbformat::PARAMS_ENV.to_string(),
        params_env(params.as_ref().unwrap_or(&Default::default()))?,
    )];
    let opts = ganymede_engine::NotebookOptions {
        timeout: (args.timeout > 0).then(|| Duration::from_secs(args.timeout)),
        allow_errors: args.allow_errors,
        allow_error_names: args.allow_error_name.clone(),
        force_raise_errors: args.force_raise_errors,
        skip_cells_with_tag: args.skip_tag.clone(),
        coalesce_streams: args.coalesce_streams,
        record_timing: !args.no_timing,
        store_widget_state: !args.no_widget_state,
        // As `jupyter execute`: a cell that asks for input fails.
        allow_stdin: false,
        store_history: true,
        // As `jupyter execute`: no run key is recorded; a stale one on a
        // cell this run executes is removed.
        record_source_hash: false,
    };
    let mut stop = StopSignals::new()?;
    let mut status = ExitCode::SUCCESS;
    if let Some(reference) = reference_nb {
        let target = &args.notebooks[0];
        let run = run_reference(engine, reference, &opts, &env, verbose, host, &mut stop).await;
        match run {
            Reference::Results(results) => {
                expect = Some(expectation_from(&results, args.tolerance)?);
            }
            Reference::Signal(sig) => {
                print_results(
                    print,
                    None,
                    target,
                    None,
                    Some(&anyhow::anyhow!("stopped by a signal")),
                );
                return Ok(exit_on_signal(sig));
            }
            Reference::Failed(e) => {
                // Reported as any failed run is; the target never runs.
                let e = e.context(format!("reference {}", reference.display()));
                eprintln!("ganymede: {}", error_chain(&e));
                print_results(print, None, target, None, Some(&e));
                return Ok(ExitCode::FAILURE);
            }
        }
    }
    // Like a failing notebook, one that can't be read or started is
    // reported and the rest still run; the exit status says so.
    for path in &args.notebooks {
        let mut nb = match ganymede_engine::nbformat::read_file(path)
            .with_context(|| format!("reading {}", path.display()))
        {
            Ok(nb) => nb,
            Err(e) => {
                eprintln!("ganymede: {}", error_chain(&e));
                print_results(print, expect.as_ref(), path, None, Some(&e));
                status = ExitCode::FAILURE;
                continue;
            }
        };
        ganymede_engine::nbformat::record_params(&mut nb, params.as_ref());
        let name = match &args.kernel {
            Some(k) => k.clone(),
            None => match ganymede_engine::notebook_kernel_name(&nb) {
                Some(n) => n,
                None => {
                    let e = anyhow::anyhow!(
                        "{} has no metadata.kernelspec.name; pass --kernel",
                        path.display()
                    );
                    eprintln!("ganymede: {e}");
                    print_results(print, expect.as_ref(), path, None, Some(&e));
                    status = ExitCode::FAILURE;
                    continue;
                }
            },
        };
        let cwd = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf);
        let target = Target {
            kernel: Some(name),
            existing: None,
            cwd,
            env: env.clone(),
        };
        eprintln!("executing {}", path.display());
        let kernel = match open(engine, &target, verbose).await {
            Ok(k) => Arc::new(k),
            Err(e) => {
                eprintln!("  {}", error_chain(&e));
                print_results(print, expect.as_ref(), path, None, Some(&e));
                status = ExitCode::FAILURE;
                continue;
            }
        };
        let _guard = interrupt_on_ctrl_c(&kernel, &stop);
        let _host = host.map(|h| h.attach(&kernel.session(), api_path_of(path)));
        // Cells this run started: only their outputs are this run's
        // results. A cell after a failure, or one skipped by tag, still
        // holds what an earlier run saved.
        let mut ran = std::collections::BTreeSet::new();
        let mut on_event = |e: ganymede_engine::exec::Event<'_>| {
            if let ganymede_engine::exec::Event::CellStarted { index, .. } = e {
                ran.insert(index);
            }
            if let (true, ganymede_engine::exec::Event::CellFinished { index, cell, ok }) =
                (verbose, e)
            {
                eprintln!(
                    "  cell {index} [{}] {}",
                    cell.execution_count.unwrap_or_default(),
                    if ok { "ok" } else { "error" }
                );
            }
        };
        let result = tokio::select! {
            r = kernel.run_notebook_with(&mut nb, &opts, &mut on_event) => r,
            sig = stop.recv() => {
                stop_kernel(&kernel, &target).await;
                print_results(print, expect.as_ref(), path, None, Some(&anyhow::anyhow!("stopped by a signal")));
                return Ok(exit_on_signal(sig));
            }
        };
        if let Err(e) = close(&kernel, &target).await {
            print_results(print, expect.as_ref(), path, None, Some(&e));
            return Err(e);
        }
        // Like nbclient, a failed run is not saved: the notebook would
        // look executed when it was not.
        match result {
            Ok(report) => {
                eprintln!(
                    "  {} cells executed, {} errored",
                    report.executed,
                    report.errored.len()
                );
                if let Some(dest) = args.dest.resolve(path) {
                    if let Err(e) = write_notebook(&nb, dest.as_deref()) {
                        print_results(print, expect.as_ref(), path, Some((&nb, &ran)), Some(&e));
                        return Err(e);
                    }
                }
                // A failed check fails the run's exit status, not its line's
                // `status`: the notebook itself ran.
                if !print_results(print, expect.as_ref(), path, Some((&nb, &ran)), None) {
                    status = ExitCode::FAILURE;
                }
            }
            Err(e) => {
                eprintln!("  {e}");
                print_cell_traceback(&nb, &e);
                // The results published before the failure still count.
                print_results(
                    print,
                    expect.as_ref(),
                    path,
                    Some((&nb, &ran)),
                    Some(&anyhow::Error::from(e)),
                );
                status = ExitCode::FAILURE;
            }
        }
    }
    Ok(status)
}

/// The failed cell's traceback, ANSI-stripped, on stderr.
fn print_cell_traceback(
    nb: &ganymede_engine::nbformat::Notebook,
    e: &ganymede_engine::exec::Error,
) {
    if let ganymede_engine::exec::Error::CellFailed { index, .. } = e {
        if let Some(Cell::Code(c)) = nb.cells.get(*index) {
            for o in &c.outputs {
                if let ganymede_engine::nbformat::Output::Error(err) = o {
                    for line in &err.traceback {
                        eprintln!("{}", ganymede_engine::nbformat::strip_ansi(line));
                    }
                }
            }
        }
    }
}

/// How `--expect-from NOTEBOOK`'s reference run ended.
enum Reference {
    /// The named results the run published.
    Results(serde_json::Map<String, serde_json::Value>),
    /// The run failed, or published no results.
    Failed(anyhow::Error),
    /// A stop signal arrived; the kernel is stopped.
    Signal(i32),
}

/// Runs the `--expect-from` notebook as the target would run (same
/// parameters, timeout and grants; its own kernelspec, not `--kernel`), without saving it: the
/// file is never written, whatever `--output` or `--inplace` say.
#[allow(clippy::too_many_arguments)]
async fn run_reference(
    engine: &Engine,
    path: &Path,
    opts: &ganymede_engine::NotebookOptions,
    env: &[(String, String)],
    verbose: bool,
    host: Option<&ganymede_server::serve::LocalHost>,
    stop: &mut StopSignals,
) -> Reference {
    let mut nb = match ganymede_engine::nbformat::read_file(path)
        .with_context(|| format!("reading {}", path.display()))
    {
        Ok(nb) => nb,
        Err(e) => return Reference::Failed(e),
    };
    // `--kernel` is the target's; the reference runs on its own kernel.
    let Some(name) = ganymede_engine::notebook_kernel_name(&nb) else {
        return Reference::Failed(anyhow::anyhow!(
            "{} has no metadata.kernelspec.name (--kernel applies only to the notebook being run)",
            path.display()
        ));
    };
    let cwd = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(Path::to_path_buf);
    let target = Target {
        kernel: Some(name),
        existing: None,
        cwd,
        env: env.to_vec(),
    };
    eprintln!("executing reference {}", path.display());
    let kernel = match open(engine, &target, verbose).await {
        Ok(k) => Arc::new(k),
        Err(e) => return Reference::Failed(e),
    };
    let _guard = interrupt_on_ctrl_c(&kernel, stop);
    let _host = host.map(|h| h.attach(&kernel.session(), api_path_of(path)));
    let mut ran = std::collections::BTreeSet::new();
    let mut on_event = |e: ganymede_engine::exec::Event<'_>| {
        if let ganymede_engine::exec::Event::CellStarted { index, .. } = e {
            ran.insert(index);
        }
        if let (true, ganymede_engine::exec::Event::CellFinished { index, cell, ok }) = (verbose, e)
        {
            eprintln!(
                "  reference cell {index} [{}] {}",
                cell.execution_count.unwrap_or_default(),
                if ok { "ok" } else { "error" }
            );
        }
    };
    // The allow-error flags are the target's: any erroring reference cell
    // fails the reference run, so a result it never computed is not
    // silently left out of what is expected.
    let opts = ganymede_engine::NotebookOptions {
        allow_errors: false,
        allow_error_names: Vec::new(),
        ..opts.clone()
    };
    let result = tokio::select! {
        r = kernel.run_notebook_with(&mut nb, &opts, &mut on_event) => r,
        sig = stop.recv() => {
            stop_kernel(&kernel, &target).await;
            return Reference::Signal(sig);
        }
    };
    if let Err(e) = close(&kernel, &target).await {
        return Reference::Failed(e);
    }
    match result {
        Ok(report) => eprintln!(
            "  reference: {} cells executed, {} errored",
            report.executed,
            report.errored.len()
        ),
        Err(e) => {
            eprintln!("  {e}");
            print_cell_traceback(&nb, &e);
            return Reference::Failed(anyhow::Error::from(e));
        }
    }
    let results =
        ganymede_engine::nbformat::named_results_of(ran.iter().flat_map(
            |&i| match nb.cells.get(i) {
                Some(Cell::Code(c)) => c.outputs.as_slice(),
                _ => &[],
            },
        ));
    if results.is_empty() {
        return Reference::Failed(anyhow::anyhow!(
            "{} published no named results",
            path.display()
        ));
    }
    Reference::Results(results)
}

async fn standalone_kernel(engine: &Engine, name: &str, cwd: Option<PathBuf>) -> Result<ExitCode> {
    let kernel = engine
        .start_with(name, StartOptions { cwd, env: vec![] })
        .await
        .with_context(|| format!("starting kernel {name}"))?;
    let file = kernel
        .connection_file()
        .context("kernel has no connection file")?;
    eprintln!("kernel {name} running; Ctrl-C to stop. Attach with:");
    eprintln!("  ganymede console --existing {}", file.display());
    println!("{}", file.display());
    wait_for_stop().await;
    kernel.shutdown().await?;
    Ok(ExitCode::SUCCESS)
}

async fn wait_for_stop() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut term = signal(SignalKind::terminate()).expect("SIGTERM handler");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

// ----- files -----------------------------------------------------------------

/// `--params-file`, then each `-p NAME=VALUE` over it. `None` when neither
/// was given: `execute` then passes `{}` and removes an earlier run's
/// `metadata.ganymede.params`.
fn run_params(
    pairs: &[String],
    file: Option<&Path>,
) -> Result<Option<serde_json::Map<String, serde_json::Value>>> {
    if pairs.is_empty() && file.is_none() {
        return Ok(None);
    }
    let mut params = match file {
        Some(f) => {
            let text =
                std::fs::read_to_string(f).with_context(|| format!("reading {}", f.display()))?;
            match serde_json::from_str(&text) {
                Ok(serde_json::Value::Object(m)) => m,
                Ok(_) => bail!("{} must hold a JSON object", f.display()),
                Err(e) => bail!("{} is not JSON: {e}", f.display()),
            }
        }
        None => serde_json::Map::new(),
    };
    for pair in pairs {
        let Some((name, value)) = pair.split_once('=').filter(|(n, _)| !n.is_empty()) else {
            return Err(Usage(format!("-p {pair}: expected NAME=VALUE")).into());
        };
        let value = serde_json::from_str(value)
            .unwrap_or_else(|_| serde_json::Value::String(value.to_string()));
        params.insert(name.to_string(), value);
    }
    Ok(Some(params))
}

fn params_env(params: &serde_json::Map<String, serde_json::Value>) -> Result<String> {
    ganymede_engine::nbformat::params_env(params).map_err(anyhow::Error::msg)
}

/// Reads and parses the `--expect` file. Either failing is a usage error,
/// before anything runs.
fn read_expect(file: &Path) -> Result<ganymede_engine::nbformat::Expectation> {
    let text = std::fs::read_to_string(file)
        .map_err(|e| Usage(format!("--expect {}: {e}", file.display())))?;
    let value: serde_json::Value = serde_json::from_str(&text)
        .map_err(|e| Usage(format!("--expect {}: not JSON: {e}", file.display())))?;
    ganymede_engine::nbformat::parse_expect(&value)
        .map_err(|e| Usage(format!("--expect {}: {e}", file.display())).into())
}

/// A `--tolerance`: either key may be absent, which leaves the default.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Tolerance {
    rel: Option<f64>,
    abs: Option<f64>,
}

/// Parses `--tolerance rel=X,abs=Y`: each key at most once, each value a
/// finite, non-negative number.
fn parse_tolerance(text: &str) -> std::result::Result<Tolerance, String> {
    let mut tol = Tolerance {
        rel: None,
        abs: None,
    };
    for part in text.split(',') {
        let (key, value) = part
            .split_once('=')
            .filter(|(_, v)| !v.is_empty())
            .ok_or_else(|| format!("{part:?}: expected rel=X or abs=Y"))?;
        let slot = match key {
            "rel" => &mut tol.rel,
            "abs" => &mut tol.abs,
            _ => return Err(format!("unknown key {key:?}: use rel and abs")),
        };
        if slot.is_some() {
            return Err(format!("{key} is given twice"));
        }
        let n: f64 = value
            .parse()
            .map_err(|_| format!("{key}={value}: not a number"))?;
        if !n.is_finite() || n < 0.0 {
            return Err(format!("{key}={value}: must be finite and not negative"));
        }
        *slot = Some(n);
    }
    Ok(tol)
}

/// Whether `--expect-from SOURCE` names a notebook to run.
fn is_notebook_file(path: &Path) -> bool {
    path.extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("ipynb"))
}

/// The `results` of a saved `--results` line, read from `file`: one
/// non-empty line, a JSON object with `status` ok (or none) and a
/// non-empty `results` object. Any other is a usage error.
fn read_saved_results(file: &Path) -> Result<serde_json::Map<String, serde_json::Value>> {
    let text = std::fs::read_to_string(file)
        .map_err(|e| Usage(format!("--expect-from {}: {e}", file.display())))?;
    saved_results(&text).map_err(|e| Usage(format!("--expect-from {}: {e}", file.display())).into())
}

fn saved_results(
    text: &str,
) -> std::result::Result<serde_json::Map<String, serde_json::Value>, String> {
    let mut lines = text.lines().filter(|l| !l.trim().is_empty());
    let line = lines.next().ok_or("no results line")?;
    if lines.next().is_some() {
        return Err("holds several lines; expected one `--results` line".into());
    }
    let value: serde_json::Value =
        serde_json::from_str(line).map_err(|e| format!("not JSON: {e}"))?;
    let obj = value.as_object().ok_or("the line is not a JSON object")?;
    match obj.get("status") {
        None => {}
        Some(serde_json::Value::String(s)) if s == "ok" => {}
        Some(s) => return Err(format!("the saved run's status is {s}, not \"ok\"")),
    }
    match obj.get("results") {
        Some(serde_json::Value::Object(r)) if !r.is_empty() => Ok(r.clone()),
        Some(serde_json::Value::Object(_)) => Err("\"results\" is empty".into()),
        _ => Err("\"results\" must be an object".into()),
    }
}

/// An expectation for every one of `results`, each within `tolerance`,
/// built as an `--expect` file would be and read by the same parser. Each
/// value is wrapped as `{"value": ..}`, so a result that is itself an
/// object is not read as a spec.
fn expectation_from(
    results: &serde_json::Map<String, serde_json::Value>,
    tolerance: Option<Tolerance>,
) -> Result<ganymede_engine::nbformat::Expectation> {
    let mut tol = serde_json::Map::new();
    if let Some(t) = tolerance {
        if let Some(rel) = t.rel {
            tol.insert("rel".into(), rel.into());
        }
        if let Some(abs) = t.abs {
            tol.insert("abs".into(), abs.into());
        }
    }
    let wrapped: serde_json::Map<_, _> = results
        .iter()
        .map(|(k, v)| (k.clone(), serde_json::json!({ "value": v })))
        .collect();
    let doc = serde_json::json!({ "tolerance": tol, "results": wrapped });
    ganymede_engine::nbformat::parse_expect(&doc).map_err(|e| anyhow::anyhow!("--expect-from: {e}"))
}

/// `--results`: one JSON line per notebook, with the named results that
/// the cells this run started published (#650), also when a later cell
/// failed. With `expect`, the line also holds `checks` (#1161), computed
/// from the same results, so a run that errored still reports which
/// listed results it did not produce. Returns false when a check failed.
fn print_results(
    on: bool,
    expect: Option<&ganymede_engine::nbformat::Expectation>,
    path: &Path,
    run: Option<(&Notebook, &std::collections::BTreeSet<usize>)>,
    error: Option<&anyhow::Error>,
) -> bool {
    if !on {
        return true;
    }
    let results = run
        .map(|(nb, ran)| {
            ganymede_engine::nbformat::named_results_of(ran.iter().flat_map(|&i| {
                match nb.cells.get(i) {
                    Some(Cell::Code(c)) => c.outputs.as_slice(),
                    _ => &[],
                }
            }))
        })
        .unwrap_or_default();
    let checks = expect.map(|e| ganymede_engine::nbformat::check_results(&results, e));
    let mut line = serde_json::json!({
        "path": path.to_string_lossy(),
        "status": if error.is_some() { "error" } else { "ok" },
        "results": results,
    });
    if let Some(e) = error {
        line["error"] = error_chain(e).into();
    }
    let passed = checks.as_ref().is_none_or(|c| c.passed);
    if let Some(c) = checks {
        line["checks"] = c.json;
    }
    println!("{line}");
    passed
}

/// Writes `nb` to `dest`, or stdout. A file written is the program's own
/// write, so a notebook's host grant, under whichever root holds it, keeps
/// matching it; one whose file was replaced outside is dropped first, so
/// this write doesn't bless it (#767).
fn write_notebook(nb: &Notebook, dest: Option<&Path>) -> Result<()> {
    match dest {
        Some(p) => {
            let held = grant::check_held(p);
            ganymede_engine::nbformat::write_file(nb, p)
                .with_context(|| format!("writing {}", p.display()))?;
            if let Err(e) = grant::restamp_held(&held) {
                eprintln!("ganymede: {}", error_chain(&e));
            }
            eprintln!("  wrote {}", p.display());
        }
        None => print!("{}", nb.to_file_string()),
    }
    Ok(())
}

/// `jupyter trust`: the same messages, the same exit status.
fn trust(notebooks: &[PathBuf], reset: bool, dir: Option<PathBuf>) -> Result<ExitCode> {
    use ganymede_contents::trust::{self, Notary, DB_FILE, SECRET_FILE};
    let dir = match dir {
        Some(d) => d,
        None => ks::jupyter_user_data_dir().context("no Jupyter data directory")?,
    };
    if reset {
        let db = dir.join(DB_FILE);
        if db.exists() {
            println!("Removing trusted signature cache: {}", db.display());
            std::fs::remove_file(&db).with_context(|| format!("removing {}", db.display()))?;
        }
        let secret = dir.join(SECRET_FILE);
        println!("Generating new notebook key: {}", secret.display());
        trust::write_secret(&secret, &trust::generate_secret()?)
            .with_context(|| format!("writing {}", secret.display()))?;
        return Ok(ExitCode::SUCCESS);
    }
    let notary = Notary::open(&dir).with_context(|| format!("notary in {}", dir.display()))?;
    let sign = |nb: &Notebook, label: &str| -> Result<()> {
        let nb = serde_json::to_value(nb)?;
        if notary.check_signature(&nb) {
            println!("Notebook already signed: {label}");
        } else {
            println!("Signing notebook: {label}");
            notary.sign(&nb)?;
        }
        Ok(())
    };
    if notebooks.is_empty() {
        let nb = Notebook::from_reader(std::io::stdin().lock()).context("reading stdin")?;
        sign(&nb, "<stdin>")?;
    }
    for path in notebooks {
        if !path.exists() {
            eprintln!("Notebook missing: {}", path.display());
            return Ok(ExitCode::FAILURE);
        }
        let nb = ganymede_engine::nbformat::read_file(path)
            .with_context(|| format!("reading {}", path.display()))?;
        sign(&nb, &path.display().to_string())?;
    }
    Ok(ExitCode::SUCCESS)
}

/// `ganymede nb publish`: the notebook as an HTML page.
fn publish(
    notebook: &Path,
    output: Option<&str>,
    code: ganymede_engine::nbformat::CodeMode,
    byline: Option<String>,
    download: bool,
) -> Result<()> {
    use ganymede_engine::nbformat::{to_html, HtmlOptions};
    let nb = ganymede_engine::nbformat::read_file(notebook)
        .with_context(|| format!("reading {}", notebook.display()))?;
    let name = notebook
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| "notebook".to_owned());
    let dir = std::path::absolute(notebook)
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    let redact = ganymede_server::routes::publish_redactions(dir.as_deref(), None);
    let export = to_html(
        &nb,
        &name,
        &HtmlOptions {
            code,
            byline,
            redact,
            download,
        },
    );
    for skipped in &export.skipped {
        eprintln!("leaving out {skipped}: bad base64");
    }
    if let Some(o) = output.filter(|o| *o != "-") {
        let lower = o.to_ascii_lowercase();
        if !lower.ends_with(".html") && !lower.ends_with(".htm") {
            bail!("the page is HTML: give -o a name ending in .html, not {o}");
        }
    }
    match output {
        Some("-") => {
            use std::io::Write as _;
            std::io::stdout().write_all(export.body.as_bytes())?;
        }
        _ => {
            let dest = match output {
                Some(o) => PathBuf::from(o),
                None => notebook.with_extension("html"),
            };
            std::fs::write(&dest, export.body)
                .with_context(|| format!("writing {}", dest.display()))?;
            eprintln!("Published {}", dest.display());
        }
    }
    Ok(())
}

/// What `jupyter nbconvert --clear-output` removes.
fn clear_outputs(nb: &mut Notebook) {
    for cell in &mut nb.cells {
        if let Cell::Code(c) = cell {
            c.outputs.clear();
            c.execution_count = None;
            for key in ["collapsed", "scrolled", "execution"] {
                c.metadata.remove(key);
            }
        }
    }
}

// ----- kernelspecs ------------------------------------------------

fn kernelspec(engine: &Engine, extra_roots: &[PathBuf], cmd: KernelspecCmd) -> Result<ExitCode> {
    match cmd {
        KernelspecCmd::List { json } => {
            let specs = engine.kernelspecs()?;
            if json {
                let mut map = serde_json::Map::new();
                for s in specs {
                    map.insert(
                        s.name.clone(),
                        serde_json::json!({
                            "resource_dir": s.resource_dir,
                            "spec": serde_json::to_value(&s)?,
                        }),
                    );
                }
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({ "kernelspecs": map }))?
                );
            } else if specs.is_empty() {
                eprintln!("no kernelspecs found; `ganymede kernelspec paths` lists where they are looked for");
            } else {
                let w = specs.iter().map(|s| s.name.len()).max().unwrap_or(0);
                let wd = specs
                    .iter()
                    .map(|s| s.display_name.len())
                    .max()
                    .unwrap_or(0);
                for s in specs {
                    println!(
                        "{:<w$}  {:<wd$}  {:<12}  {}",
                        s.name,
                        s.display_name,
                        s.language,
                        s.resource_dir.display()
                    );
                }
            }
        }
        KernelspecCmd::Paths => {
            for r in extra_roots.iter().cloned().chain(ks::jupyter_data_dirs()) {
                println!("{}", r.join("kernels").display());
            }
        }
        KernelspecCmd::Install {
            source,
            name,
            prefix,
            replace,
        } => {
            let data_dir = match prefix {
                Some(p) => p.join("share").join("jupyter"),
                None => ks::jupyter_user_data_dir().context("no user data directory")?,
            };
            let dest = ks::install(&source, name.as_deref(), &data_dir, replace)?;
            println!("{}", dest.display());
        }
        KernelspecCmd::Remove { names, force } => {
            if !force && std::io::IsTerminal::is_terminal(&std::io::stdin()) {
                eprintln!("Kernel specs to remove:");
                for n in &names {
                    eprintln!("  {n}");
                }
                eprint!("Remove {} kernel specs [y/N]: ", names.len());
                let mut answer = String::new();
                std::io::stdin().read_line(&mut answer)?;
                if !answer.trim().eq_ignore_ascii_case("y") {
                    eprintln!("not removed");
                    return Ok(ExitCode::FAILURE);
                }
            }
            for n in names {
                let dir = ks::remove(engine.kernelspec_source().as_ref(), &n)?;
                eprintln!("removed {n} from {}", dir.display());
            }
        }
    }
    Ok(ExitCode::SUCCESS)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tolerance_flag_parses_either_or_both_keys() {
        let t = |s| parse_tolerance(s);
        assert_eq!(
            t("rel=1e-6").unwrap(),
            Tolerance {
                rel: Some(1e-6),
                abs: None
            }
        );
        assert_eq!(
            t("abs=0").unwrap(),
            Tolerance {
                rel: None,
                abs: Some(0.0)
            }
        );
        assert_eq!(
            t("abs=1e-9,rel=0.5").unwrap(),
            Tolerance {
                rel: Some(0.5),
                abs: Some(1e-9)
            }
        );
    }

    #[test]
    fn tolerance_flag_rejects_mistakes() {
        for (bad, says) in [
            ("", "expected rel=X"),
            ("rel", "expected rel=X"),
            ("rel=", "expected rel=X"),
            ("rel=1,", "expected rel=X"),
            ("rel=-1", "not negative"),
            ("abs=NaN", "finite"),
            ("abs=inf", "finite"),
            ("rel=x", "not a number"),
            ("tol=1", "unknown key"),
            ("rel=1,rel=2", "given twice"),
        ] {
            let e = parse_tolerance(bad).unwrap_err();
            assert!(e.contains(says), "{bad:?}: {e}");
        }
    }

    #[test]
    fn saved_line_gives_its_results() {
        let line = r#"{"path":"a.ipynb","status":"ok","results":{"m":1.9}}"#;
        for text in [
            line.to_string(),
            format!("{line}\n"),
            format!("\n{line}\n\n  \n"),
        ] {
            assert_eq!(
                saved_results(&text).unwrap()["m"],
                serde_json::json!(1.9),
                "{text:?}"
            );
        }
    }

    #[test]
    fn saved_line_mistakes_are_refused() {
        for (bad, says) in [
            ("", "no results line"),
            ("\n\n", "no results line"),
            (
                "{\"status\":\"ok\",\"results\":{\"a\":1}}\n{\"status\":\"ok\",\"results\":{\"a\":1}}",
                "several lines",
            ),
            ("{\"status\":\"ok\"}", "must be an object"),
            ("{\"status\":\"ok\",\"results\":[1]}", "must be an object"),
            ("{\"status\":\"ok\",\"results\":{}}", "empty"),
            (
                "{\"status\":\"error\",\"results\":{\"a\":1}}",
                "not \"ok\"",
            ),
            ("[1]", "not a JSON object"),
            ("{", "not JSON"),
        ] {
            let e = saved_results(bad).unwrap_err();
            assert!(e.contains(says), "{bad:?}: {e}");
        }
    }

    #[test]
    fn reference_expectation_checks_every_value_with_the_tolerance() {
        use ganymede_engine::nbformat::check_results;
        let reference = serde_json::json!({"m": 1.0, "o": {"value": 5.0, "abs": 9}})
            .as_object()
            .unwrap()
            .clone();
        let run = |actual: serde_json::Value, tol: Option<Tolerance>| {
            let e = expectation_from(&reference, tol).unwrap();
            check_results(actual.as_object().unwrap(), &e).passed
        };
        let same = serde_json::json!({"m": 1.0, "o": {"value": 5.0, "abs": 9}, "extra": 1});
        // No tolerance: the defaults of --expect; extra results are ignored.
        assert!(run(same.clone(), None));
        let near = serde_json::json!({"m": 1.0001, "o": {"value": 5.0, "abs": 9}});
        assert!(!run(near.clone(), None));
        let rel = Some(Tolerance {
            rel: Some(1e-3),
            abs: None,
        });
        assert!(run(near.clone(), rel));
        let abs = Some(Tolerance {
            rel: None,
            abs: Some(1e-3),
        });
        assert!(run(near, abs));
        // Every reference name is checked.
        assert!(!run(serde_json::json!({"m": 1.0}), None));
    }

    #[test]
    fn execute_grants_replace_the_keys_they_name() {
        let base = ganymede_server::host::HostConfig {
            read: vec![String::new()],
            edit_self: true,
            run: vec!["reports".into()],
        };
        let g = execute_grants(base.clone(), &[]).unwrap();
        assert_eq!(
            (g.read, g.run, g.edit_self),
            (vec![String::new()], vec!["reports".into()], false)
        );
        let g = execute_grants(
            base.clone(),
            &[
                "read=docs/".into(),
                "read=./journal".into(),
                "read=docs".into(),
            ],
        )
        .unwrap();
        assert_eq!(g.read, ["docs", "journal"]);
        assert_eq!(g.run, ["reports"]);
        let g = execute_grants(base.clone(), &["run=".into()]).unwrap();
        assert_eq!(g.run, [""]);
        for bad in [
            "edit_self=true",
            "read",
            "write=x",
            "read=../up",
            "run=a/../../b",
        ] {
            assert!(
                execute_grants(base.clone(), &[bad.into()]).is_err(),
                "{bad}"
            );
        }
    }

    fn parse(args: &[&str]) -> Cli {
        Cli::try_parse_from(std::iter::once("ganymede").chain(args.iter().copied())).unwrap()
    }

    fn serve_config(cli: Cli) -> ganymede_server::config::Config {
        let args = match cli.cmd {
            Cmd::Serve(a) => a.serve,
            Cmd::Lab {
                cmd: None, start, ..
            }
            | Cmd::Ui {
                cmd: None, start, ..
            } => start.serve,
            _ => panic!("not a server command"),
        };
        server_config(args, &cli.kernelspec_root, cli.startup_timeout, cli.quiet).unwrap()
    }

    #[test]
    fn own_server_flag_parses_on_serve_ui_and_mcp() {
        assert!(matches!(
            parse(&["serve", "--own-server"]).cmd,
            Cmd::Serve(ref a) if a.own_server
        ));
        assert!(matches!(
            parse(&["ui", "--own-server"]).cmd,
            Cmd::Ui {
                own_server: true,
                cmd: None,
                ..
            }
        ));
        assert!(matches!(
            parse(&["mcp", "--own-server"]).cmd,
            Cmd::Mcp(ref a) if a.own_server
        ));
    }

    #[test]
    fn global_flags_reach_the_server_config() {
        let cfg = serve_config(parse(&[
            "serve",
            "--startup-timeout",
            "5",
            "-q",
            "--kernelspec-root",
            "/k",
            "--port",
            "0",
        ]));
        assert_eq!(cfg.startup_timeout_secs, 5);
        assert!(cfg.quiet);
        assert_eq!(cfg.kernelspec_roots, [PathBuf::from("/k")]);
        assert_eq!(cfg.port, 0);

        let cfg = serve_config(parse(&[
            "-q",
            "--startup-timeout",
            "7",
            "lab",
            "--no-browser",
        ]));
        assert_eq!((cfg.startup_timeout_secs, cfg.quiet), (7, true));
    }

    #[test]
    fn check_for_updates_reaches_the_server_config() {
        assert!(!serve_config(parse(&["serve"])).check_for_updates, "off");
        assert!(
            serve_config(parse(&["serve", "--check-for-updates"])).check_for_updates,
            "the flag turns the check on"
        );
        assert!(
            serve_config(parse(&["lab", "--check-for-updates"])).check_for_updates,
            "lab's server too"
        );
    }

    #[test]
    fn path_from_login_shell_reaches_the_server_config() {
        assert!(
            !serve_config(parse(&["serve"])).path_from_login_shell,
            "off by default"
        );
        assert!(
            serve_config(parse(&["serve", "--path-from-login-shell"])).path_from_login_shell,
            "serve flag"
        );
        assert!(
            serve_config(parse(&["lab", "--path-from-login-shell"])).path_from_login_shell,
            "lab flag"
        );
        assert!(
            serve_config(parse(&["ui", "--path-from-login-shell"])).path_from_login_shell,
            "ui flag"
        );

        let default_args = ganymede_server::serve::ServeArgs::default();
        assert!(!login_shell_path_enabled(&default_args, None));
        assert!(login_shell_path_enabled(
            &default_args,
            Some("path_from_login_shell = true\n")
        ));
        assert!(!login_shell_path_enabled(
            &default_args,
            Some("path_from_login_shell = false\n")
        ));
        assert!(!login_shell_path_enabled(
            &default_args,
            Some("not valid =")
        ));
        let flag_args = ganymede_server::serve::ServeArgs {
            path_from_login_shell: true,
            ..Default::default()
        };
        assert!(login_shell_path_enabled(
            &flag_args,
            Some("path_from_login_shell = false\n")
        ));
    }

    #[test]
    fn unset_globals_keep_the_config_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("g.toml");
        std::fs::write(&path, "startup_timeout_secs = 9\nquiet = true\n").unwrap();
        let cfg = serve_config(parse(&["serve", "--config", path.to_str().unwrap()]));
        assert_eq!((cfg.startup_timeout_secs, cfg.quiet), (9, true));
        let cfg = serve_config(parse(&["serve"]));
        assert_eq!((cfg.startup_timeout_secs, cfg.quiet), (60, false));
    }

    #[test]
    fn servers_log_at_info_by_default() {
        assert!(parse(&["serve"]).log_filter().starts_with("info"));
        assert!(parse(&["lab"]).log_filter().starts_with("info"));
        assert!(parse(&["serve", "-v"]).log_filter().starts_with("debug"));
        assert!(parse(&["lab", "list"]).log_filter().starts_with("warn"));
        assert!(parse(&["kernelspec", "list"])
            .log_filter()
            .starts_with("warn"));
    }

    #[test]
    fn log_level_and_file_reach_serve_and_lab() {
        let cli = parse(&["serve", "--log-level", "WARNING", "--log-file", "/l"]);
        let args = cli.serve_args().unwrap();
        assert_eq!(args.log_level, Some(tracing::Level::WARN));
        assert_eq!(args.log_file, Some(PathBuf::from("/l")));
        let cli = parse(&["lab", "--log-level", "debug"]);
        assert_eq!(
            cli.serve_args().unwrap().log_level,
            Some(tracing::Level::DEBUG)
        );
        assert!(parse(&["lab", "list"]).serve_args().is_none());
    }
}
