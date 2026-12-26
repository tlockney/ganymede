# Other kernels

Ganymede has no language of its own. It starts whatever kernels are
installed, from the same kernelspecs `jupyter_server` reads, so any
Jupyter kernel works once its kernelspec is where Ganymede looks.
[Install](install.md) sets up cdp-kernel for TypeScript; this page covers
Python through ipykernel, then other kernels in brief.

Ganymede itself stays Python-free. Python is a kernel you choose to
install, in an environment you manage, and nothing else on this page
needs it.

For Python with nothing to install, the Mac, iPad and iPhone apps and
the browser web app (ganymede-ui, not Ganymede) run a Pyodide kernel in
the app or page:
[Python in the apps (Pyodide)](ganymede-ui/python.md) covers its
packages, magic commands and limits. Use ipykernel, below, when you need
your own environment, native packages, threads or subprocesses.

## Python (ipykernel)

ipykernel is the Python kernel JupyterLab and VS Code use. CI runs
Ganymede's end-to-end suite against it (ipykernel 7.4) on Linux and
macOS, alongside cdp-kernel.

The steps below set up one Python kernel for everything you open: a
virtual environment kept only for the kernel, in a place you won't move
or clean up, registered as `python3`. That name is the one most
notebooks from elsewhere record, so they open on it without asking.
[A kernel per project](#a-kernel-per-project) covers kernels tied to one
project's environment.

[The Python client](python-client.md) gives this kernel run parameters,
named results and paged tables.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

### 1. Make an environment for the kernel

Either way below makes the same environment at
`~/.local/share/venvs/python3`. Install the packages you want in every
notebook the same way as ipykernel, now or later.

#### With uv (recommended)

[uv](https://docs.astral.sh/uv/) manages Python environments and the
Pythons they run on. If you don't have it,
[install uv](https://docs.astral.sh/uv/getting-started/installation/)
first.

```sh
uv venv --managed-python ~/.local/share/venvs/python3
uv pip install --python ~/.local/share/venvs/python3 ipykernel
uv pip install --python ~/.local/share/venvs/python3 numpy pandas   # optional
```

`--managed-python` makes the environment use a Python that uv installs
and keeps under its own data directory (`~/.local/share/uv/python`),
downloading one the first time. Without it, `uv venv` takes the first
Python it finds, which may be the system's or Homebrew's, and an OS or
Homebrew upgrade can then remove that Python and break the kernel (see
[If the environment moves](#if-the-environment-moves)). uv's own Pythons
change only when you ask:

- `uv python upgrade` installs the latest patch release (3.14.6 to
  3.14.7, say). The environment points at uv's directory for the minor
  version, so it picks up the patch without being made again.
- A new minor version (3.15) is a separate install. The environment
  stays on the one it was made with until you make it again with
  `--python 3.15`.
- `uv python uninstall` of the version the environment uses breaks it,
  as deleting any Python would.

To choose the version, add `--python 3.13` (or another) to `uv venv`.

uv's environments have no `pip` of their own, so add packages with `uv
pip install --python ...` as above.

#### With an existing Python and pip

```sh
python3 -m venv ~/.local/share/venvs/python3
~/.local/share/venvs/python3/bin/pip install ipykernel
~/.local/share/venvs/python3/bin/pip install numpy pandas   # optional
```

Jupyter itself (`jupyter`, `notebook`, `jupyterlab`) isn't needed; only
`ipykernel` and what your code imports.

Don't install ipykernel into the system Python or Homebrew's. Most
current systems refuse `pip install` there (PEP 668's "externally
managed environment" error), and an OS or Homebrew upgrade can replace
that Python under the kernel.

### 2. Register the kernelspec

Run `ipykernel install` with that environment's Python:

```sh
~/.local/share/venvs/python3/bin/python -m ipykernel install --user \
  --name python3 --display-name "Python 3"
```

`--user` writes `kernels/python3/kernel.json` into your user data
directory (see [How Ganymede finds kernels](#how-ganymede-finds-kernels)).
Its `argv` names the environment's Python by absolute path, so the kernel
runs in that environment from any directory, whatever is on `PATH`:

```json
{
  "argv": ["/home/you/.local/share/venvs/python3/bin/python", "-Xfrozen_modules=off",
           "-m", "ipykernel_launcher", "-f", "{connection_file}"],
  "display_name": "Python 3",
  "language": "python",
  "metadata": { "debugger": true, "supported_encryption": ["curve"] },
  "kernel_protocol_version": "5.5"
}
```

`--name` is the name you pass to `-k` and the one notebooks record in
`metadata.kernelspec.name`; it must match `[a-z0-9._-]+`.

### 3. Check that it runs

```sh
ganymede kernelspec list
ganymede run -k python3 'import sys; print(sys.executable); 6 * 7'
```

The list has a `python3` line, and `run` prints the environment's
Python path and `42`. The kernel then shows in JupyterLab's launcher, VS
Code's kernel picker, and the Mac app, as with any other kernelspec.

ipykernel 7 prints a warning on start that it is "running over TCP
without encryption". Ganymede binds kernels to `127.0.0.1` and doesn't
yet set up CurveZMQ ([Known gaps](known-gaps.md)); `-q` hides kernel
stderr from `ganymede run`.

On Windows, interrupting an ipykernel cell doesn't work yet: ipykernel
there waits for an event that `jupyter_client` sets up, and Ganymede
supports signal and message interrupts only
([Replacing Python](python-free.md)).

### If the environment moves

The kernelspec holds a path, not a copy of Python. If the environment is
moved, renamed, or deleted, the kernel is still listed but won't start:

```text
ganymede: starting kernel python3: io: kernelspec python3 (/home/you/.local/share/jupyter/kernels/python3/kernel.json) runs /home/you/.local/share/venvs/python3/bin/python, which doesn't exist; reinstall the kernel or fix argv in kernel.json
```

A virtual environment also links to the Python it was made from, so
removing or upgrading that Python (say, Homebrew moving from 3.13 to
3.14) breaks it the same way. Either way, make the environment again
(step 1) and register it again (step 2); `ipykernel install` replaces
the old spec of the same name.

### A kernel per project

A project with its own environment, and package versions that should
stay with it, can have its own kernel next to the global one. Register
it from that environment under the project's name:

```sh
~/code/myproject/.venv/bin/python -m ipykernel install --user \
  --name myproject --display-name "Python (myproject)"
```

With conda, activate the environment first (`conda activate myproject`)
and run `python -m ipykernel install --user ...` the same way.

Give each environment its own name. Without `--name` it is `python3`,
and registering a project that way replaces the global kernel. The
kernel lasts as long as the project's environment does, so remove it
(below) when you delete the project.

### For every user on the machine

Put the environment somewhere shared and register it under
`/usr/local`, which Ganymede searches for every user:

```sh
sudo python3 -m venv /opt/venvs/python3
sudo /opt/venvs/python3/bin/pip install ipykernel
sudo /opt/venvs/python3/bin/python -m ipykernel install \
  --prefix /usr/local --name python3 --display-name "Python 3"
```

That writes `/usr/local/share/jupyter/kernels/python3`. A user's own
`python3` in their user data directory comes first and hides it.

### A virtual environment's own kernelspec

`pip install ipykernel` also drops a `python3` kernelspec inside the
environment, at `<venv>/share/jupyter/kernels/python3`. `jupyter_client`
finds it because it searches Python's `sys.prefix`; Ganymede doesn't,
since it has no Python to ask. That spec's `argv` starts with plain
`python`, which `jupyter_client` swaps for its own interpreter and
Ganymede runs from `PATH`.

To use it anyway, add the directory as a root and put the environment's
`bin` first on `PATH`, for example by activating it:

```sh
source ~/code/myproject/.venv/bin/activate
ganymede --kernelspec-root "$VIRTUAL_ENV/share/jupyter" run -k python3 '1 + 1'
```

With the environment inactive, `python` is whatever else is on `PATH`,
and the kernel fails with `No module named ipykernel_launcher`. The
`ipykernel install --user` steps above avoid both.

### Remove it

```sh
ganymede kernelspec remove myproject
```

This deletes the kernelspec directory, not the environment.

## How Ganymede finds kernels

![Where Ganymede looks for kernelspecs. It searches roots in order and the first spec with a given name wins: roots given with --kernelspec-root or kernelspec_roots, then each $JUPYTER_PATH entry, then the user data dir ($JUPYTER_DATA_DIR, ~/.local/share/jupyter on Linux, ~/Library/Jupyter on macOS), where python -m ipykernel install --user writes a spec whose argv is the environment's python by absolute path, then /usr/local/share/jupyter and /usr/share/jupyter, where ipykernel install --prefix /usr/local and distro packages write. A virtual environment's own share/jupyter, where pip install ipykernel drops a python3 spec whose argv is plain python, is not searched unless it is added as a root.](images/kernels/discovery.svg)

A kernelspec is a directory holding `kernel.json` (and optional logos).
Ganymede reads `<root>/kernels/<name>/kernel.json` under each root, in
this order:

1. Each `--kernelspec-root DIR`, or `kernelspec_roots` in
   [`ganymede.toml`](reference.md) for the server.
2. Each entry of `$JUPYTER_PATH`.
3. The user data directory: `$JUPYTER_DATA_DIR` when set, otherwise
   `~/.local/share/jupyter` (or `$XDG_DATA_HOME/jupyter`) on Linux,
   `~/Library/Jupyter` on macOS, `%APPDATA%\jupyter` on Windows.
4. `/usr/local/share/jupyter` and `/usr/share/jupyter`
   (`%PROGRAMDATA%\jupyter` on Windows).

This is `jupyter_client`'s order without its `sys.prefix` root. Names are
compared case-insensitively, and the first root with a name wins, so a
`python3` under `--kernelspec-root` hides one in the user directory.
`ganymede kernelspec paths` prints the directories searched, and `ganymede
kernelspec list` shows where each spec came from.

In each `argv`, Ganymede replaces `{connection_file}` with the file it
writes for the kernel and `{resource_dir}` with the kernelspec's
directory, and adds the spec's `env` to the kernel's environment. A bare
command such as `python` or `R` is looked up on `PATH`, which for the Mac
app is your login shell's.

In `env` values, `$NAME` and `${NAME}` are replaced from Ganymede's
environment, as `jupyter_server` does, so `"PATH": "/opt/env/bin:${PATH}"`
puts a directory in front of `PATH`. `$$` is a `$`, and a name that isn't
set stays as written.

To install a kernelspec directory by hand, without the kernel's own
installer:

```sh
ganymede kernelspec install path/to/spec --name NAME
```

It copies the directory into the user data directory (`--prefix PREFIX`
puts it under `PREFIX/share/jupyter` instead).

## Kernels on another server

With `--gateway-url` (`gateway_url` in
[`ganymede.toml`](reference.md#gateway)), kernels run on another Jupyter or
Ganymede server while notebooks and files stay on this machine. This
machine's own kernelspecs are listed beside that server's, so a kernel
installed here runs here and the rest run there:

```sh
ganymede serve --root-dir . --gateway-url https://kernels.example.org
```

The gateway's specs come first, then every local spec whose name (compared
case-insensitively) the gateway doesn't have, so a name both have is the
gateway's and its kernel runs there. A spec's `"gateway": true` in
[`/api/kernelspecs`](api.md#list-kernelspecs) says the same thing to a
client, which can show the two groups apart. A kernel stays on the side it
started on, so a restart doesn't move it to the other machine when the
gateway's list has changed since.

Without `--default-kernel` (`default_kernel` in
[`ganymede.toml`](reference.md#config-file)), the default kernel is the
first in that order: this machine's first until the gateway first
answers with specs, and the gateway's first by name after that. Set
`default_kernel` to pin it.

A gateway that is asleep or off the network doesn't empty the list: the
local kernels stay, and the `gateway` object `/api/kernelspecs` carries
whenever a gateway is set says it isn't answering, with the reason and without the URL's path or token.
Starting a kernel from the remote list fails while it is out; the local
kernels still start. The server retries every 15 seconds while the
gateway is down, so the remote kernels come back on their own once it
answers again.

## Restart the server and keep kernels

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

An update or a change to `ganymede.toml` takes effect only when the server
starts again, and a stop ends every kernel. On Linux and macOS, `ganymede
serve` can instead run its program again in the same process and keep its
kernels, with their variables:

```sh
ganymede update
ganymede restart
```

`ganymede restart` asks the running server, waits until it is back and
says how many kernels it kept. With several servers running it lists them;
name one with `--pid`. It finds only servers reachable on loopback: one that
listens on another address alone is restarted through
[`POST /api/server/restart`](api.md#restart-the-server), which it uses.
When the restart itself moves the server off loopback, the command reports
the new address and exits without asking it what it kept.

The server starts again with the arguments it was started with, at the
same path, so it runs whatever program is there now. Kernel and session
ids, the port and the token stay, unless the config file changes the
address or the token. Before it stops anything, it asks that program
whether it can start with those arguments and the config as it is now,
open its log file and, for a changed `ip` or `port`, listen there; if not,
nothing changes. Clients' websockets close and they connect again, and
open rooms are saved first. A cell sent on a websocket still open just
after the restart is accepted isn't refused: the server waits up to 5
seconds for it, then restarts, and output it sends meanwhile may be lost.

- It is refused while a cell is running, a kernel is starting, or cells are
  queued or a run is under way (run all, `notebooks.run`,
  `POST /api/notebooks/run`, an agent's run). Once it is accepted, new
  runs are refused.
- The root directory, or the mounts with their names and folders, stay as
  they are: sessions and grants are paths under them. A config that changes
  them is refused, and takes effect with a full restart (stop the server,
  then start it). If the config changes between that check and the restart
  itself, the kernels are kept but lose their sessions, their notebook and
  every [host API grant](reference.md#the-host-api), for as long as they
  run.
- Crash reporting follows the config as it is now; a kept kernel follows a
  change once it is restarted ([Privacy](privacy.md#cdp-kernel)).
- `path_from_login_shell` is not read again: the server keeps the `PATH` it
  has, so turning it on or off takes a full restart.
- Terminals and language servers stop.
- A kernel that notebooks share keeps the [grant](reference.md#the-host-api)
  it had.
- Kernels on a [gateway](#kernels-on-another-server) or a kernel provider
  can't be carried over: it is refused unless you pass `--end-kernels`.
- A cell's `jupyter.host()` client from before the restart is closed; call
  `jupyter.host()` again.
- Only `ganymede serve` does this, not `lab`, `ui`, `mcp` or the apps, and
  not on Windows.

A Ctrl-C or SIGTERM during a restart stops the server, kernels and all. If
the new server can't start after all, its kernels end with it.

## More kernels

Each kernel below ships its own kernelspec. Ganymede is tested on
cdp-kernel and ipykernel only; the others speak the same protocol and
should work, and a difference from `jupyter_server` is a bug worth
[reporting](https://github.com/tlockney/ganymede/issues). Where an
installer calls the `jupyter` command, which Ganymede doesn't need, use
`ganymede kernelspec install` on the spec directory instead.

| Language | Kernel | Install the kernelspec |
| --- | --- | --- |
| TypeScript, JavaScript | [cdp-kernel](https://cdp-kernel.org) | `cdp-kernel install --runtime node` ([Install](install.md#_2-install-node-and-cdp-kernel)) |
| TypeScript, JavaScript | [Deno](https://docs.deno.com/runtime/reference/cli/jupyter/) | `deno jupyter --install` |
| R | [IRkernel](https://irkernel.github.io) | `IRkernel::installspec()` calls `jupyter`; without it, `ganymede kernelspec install "$(Rscript -e 'cat(system.file("kernelspec", package = "IRkernel"))')" --name ir` |
| Julia | [IJulia](https://github.com/JuliaLang/IJulia.jl) | `using Pkg; Pkg.add("IJulia")` writes a spec per Julia version |
| Rust | [evcxr](https://github.com/evcxr/evcxr) | `cargo install --locked evcxr_jupyter && evcxr_jupyter --install` |
| Go | [gophernotes](https://github.com/gopherdata/gophernotes) | `go install`, then copy its `kernel` directory in with `ganymede kernelspec install` |
| C++ | [xeus-cpp](https://github.com/compiler-research/xeus-cpp) | Conda package; its specs land in `$CONDA_PREFIX/share/jupyter`, so pass that as `--kernelspec-root` |
| Scala | [Almond](https://almond.sh) | The Almond launcher's `--install` |

The Jupyter project keeps a longer
[list of kernels](https://github.com/jupyter/jupyter/wiki/Jupyter-kernels).

If a kernel doesn't appear in `ganymede kernelspec list`, see
[Kernel not listed](install.md#kernel-not-listed).
