# Roadmap

What is done, and what comes next, in order. Each step lands as its own
pull request with a GitHub issue, and records what it learned in the
[development log](notes.md).

## Done

- **Core crates.** Protocol, kernel host, nbformat, executor, contents,
  API, and server, with the `ganymede` CLI and the embeddable
  `ganymede-engine`.
- **Parity with Jupyter.** An end-to-end suite runs cdp-kernel and
  ipykernel through Ganymede and compares the results with
  `jupyter execute` and `jupyter server`.
- **Existing frontends.** The VS Code Jupyter extension's remote-server
  flow passes. JupyterLab's own bundle is served at `/lab` with its
  `/lab/api/*` endpoints and runs notebooks in a browser, with cookie
  login as `jupyter_server` does it.
- **Portability.** The engine builds for iOS, Android, and wasm, and runs
  a notebook inside wasm under WASI.
- **Kernel conformance.** cdp-kernel (Node 24) and ipykernel run the same
  scenarios in CI: launch, execute, interrupt, restart, comms with binary
  buffers, stdin, aborted queues, history, display updates, the runtime
  exiting mid-cell, parallel starts, the debugger over control, and a
  malformed stdin frame, with kernelspec metadata and `kernel_info_reply`
  extras passed through untouched. Through `serve`, parallel starts, a crash,
  and a restart that fails are run on real kernels, and a weekly job runs the
  scenarios against cdp-kernel's `main`.
- **Kernel lifetime.** Kernels survive websocket drops, and a client that
  reconnects with the same `session_id` gets the output it missed, as
  `jupyter_server` buffers it. Idle culling is configurable. A kernel that
  crashes is restarted under the same id, as `jupyter_server`'s restarter
  does, and reported `dead` and removed after five crashes in a row; an
  attached one is watched by heartbeat. A start or restart whose kernel dies or doesn't
  answer is relaunched on fresh ports, up to three tries. Shutdown sends
  `shutdown_request`, then SIGTERM, then SIGKILL, and kernels die with the
  host.
- **JupyterLab without Python.** `ganymede lab install` fetches
  JupyterLab's prebuilt bundle from PyPI, `ganymede lab extension install`
  the prebuilt extensions (the widget manager and [anywidget](https://github.com/manzt/anywidget) by default),
  and `ganymede lab` serves and opens it.
- **Releases and install.** A `vX.Y.Z` tag builds and publishes binaries
  for Linux, macOS, and Windows (the Windows build is not tested beyond
  compiling). `install.sh` installs a release and cdp-kernel. CI's
  `workstation` job runs the documented install on a machine with no
  Python and drives JupyterLab with Playwright.
- **Notebook trust.** Notebooks are signed on save and marked `trusted`
  on read as `jupyter_server` does, with Jupyter's key and signature
  database, and `ganymede trust` signs one by hand.
- **A UI of our own.** The [web app](https://github.com/tlockney/ganymede/tree/main/apps/web)
  is a notebook app built on JupyterLab's packages, outside the core. It
  runs in a browser against Ganymede or with kernels in the page, and in
  a Mac, iPad and iPhone app that runs the core in-process through
  `ganymede-ffi`.
- **Remote kernels.** `--gateway-url` runs kernels on another Jupyter or
  Ganymede server while files stay local, which is how the iPad app gets
  kernels it can't launch.
- **nbformat 3.** Older notebooks are upgraded to 4.5 on read.
- **Terminals and language servers.** `/api/terminals` over a
  pseudo-terminal, and `jupyter-lsp`'s relay to language servers from the
  config file, both with no Python
  ([JupyterLab and VS Code](frontends.md#terminals)).
- **Document rooms.** The file is the source of truth: a room holds the
  live notebook as a `yrs` document, reloads it when the file changes on
  disk, merges outside changes cell by cell, and runs cells into it
  through the execute endpoint
  ([Live editing and document rooms](rooms.md)).
- **Agents.** `ganymede mcp` gives coding agents notebook tools, and the
  ganymede-journal plugin for Claude Code keeps an analysis as a notebook
  while the agent works ([Agents over MCP](mcp.md)).
- **Observability.** A kernel's log (`/api/kernels/{id}/log`),
  `jupyter-resource-usage`'s memory and CPU metrics, and opt-in crash
  reports with no notebook content ([Privacy](privacy.md)).
- **Signed apps.** The Mac app is signed and notarized in each ganymede-ui
  release, and the iPad and iPhone app is on TestFlight for internal
  testers.
- **Parameters on app links.** `ganymede://run` links and Shortcuts pass
  parameters to a run (ganymede-ui 0.7.0)
  ([ganymede-ui#303](https://github.com/tlockney/ganymede-ui/issues/303)).
- **Parameters and named results.** `ganymede execute -p` and
  `--params-file` pass parameters, `--results` prints the named results,
  and `POST /api/notebooks/run` does the same over HTTP
  ([Parameters and named results](reference.md#parameters-and-named-results)).
- **Host API.** Cells read, search and run notebooks, and edit their
  own, through the host comm: `notebooks.list`, `read`, `search`,
  `results` and `run`, and `self.*`, under per-notebook grants set with
  `ganymede grant`, the grants route, or the apps' Notebook Access sheet
  ([A host API for kernels](host-api.md)).
- **In-app kernels as server kernels.** Ganymede's C functions let an
  app register its own kernels with the embedded server
  ([In-app kernels as server kernels](in-app-kernel.md)).
- **Host API under `ganymede execute`.** Its kernels read, search and
  run notebooks under `[host]`, with `--grant` in place of a key
  ([Reference](reference.md#under-ganymede-execute)).
- **Run copies.** `save: "copy"` on a run keeps the executed notebook
  under `runs/` ([Run copies](reference.md#run-copies)).
- **Live notebooks in the apps.** The apps open notebooks through rooms
  on a Ganymede server, their own included, so edits from an agent,
  another window or another device arrive live (ganymede-ui 0.10.0)
  ([ganymede-ui#510](https://github.com/tlockney/ganymede-ui/pull/510)).
- **Share extension.** Run a Notebook in the share sheet runs a chosen
  notebook on what another app shares (experimental, off by default
  behind a Settings switch)
  ([ganymede-ui#477](https://github.com/tlockney/ganymede-ui/pull/477)).
- **Notebook widgets.** Widgets show what a notebook's run published
  (experimental, off by default behind a Settings switch; ganymede-ui
  0.11.0) ([ganymede-ui#495](https://github.com/tlockney/ganymede-ui/pull/495)).
- **An agent that hears your edits.** `ganymede mcp` tells the agent who
  changed a cell and which cells others changed or ran since its read,
  refuses edits to cells changed since then, and reports `@agent`
  request cells; `ganymede mcp watch` and the journal plugin wake the
  agent for a request, and pass a person's changes to it mid-turn
  ([Changes by others](mcp.md#changes-by-others),
  [An agent that responds to your edits](live-agent-edits.md)).
- **Tables, charts and SQL in TypeScript notebooks.** cdp-kernel's
  `jupyter.table`, `jupyter.sql` over DuckDB and `jupyter.chart` show as
  a table and one SVG in the apps, JupyterLab, published pages and
  snapshots; the apps sort and page the table, run charts and SQL
  offline, and load local CSV/TSV/JSON/Parquet files in `jupyter.sql` on
  in-app and browser kernels (cdp-kernel 0.11.0 to 0.12.1, ganymede-ui
  0.11.0 to 0.19.0)
  ([Tables and charts for TypeScript notebooks](data-output.md)).
- **Connected machines and journal view.** Other computers' files, rooms,
  terminals, file editor, device bridge, Notebook Access and kernels in
  the same windows (`/machines/{id}/`,
  [Embedding](embedding.md#connected-machines); ganymede-ui 0.14.0 to
  0.19.0, including per-remote start folders), alongside the journal view
  with its fingerprinted "Ran from a fresh kernel" badge and
  `execution_by` runner line (ganymede 0.15.0 to 0.19.0, ganymede-ui
  0.14.0 to 0.19.0).
- **Room recovery copies and local recovery.** Rooms save recovery copies
  of edits they couldn't write to disk (`/api/collaboration/recovery`,
  ganymede 0.17.0), and the apps surface them alongside bounded IndexedDB
  local recovery copies (ganymede-ui 0.19.0)
  ([Saving and recovery](rooms.md#saving-and-recovery)).
- **One server per Mac and background server.** Shared `ganymede.toml`
  edited by both the Mac app and `ganymede serve`
  (`ganymede_config_read`/`ganymede_config_set`, ganymede 0.19.0,
  ganymede-ui 0.19.0), an optional background `ganymede serve`
  LaunchAgent that routes local notebooks and tailnet sharing, a Mac menu
  bar extra with kernel controls and recent executions
  (`/api/executions`, `/api/kernels/{id}/executions`), the kernel provider
  Unix socket (`[kernel_providers]`, with macOS code-signature
  reservations and the Mac app registering its in-app TypeScript kernel
  (and from 0.20.0 Python) over it), write events on `/api/events/subscribe` and pending write
  callbacks, and `ganymede serve`/`ui`/`mcp` attaching to a running
  server covering the target folder
  ([Kernel providers](kernel-provider.md),
  [Attaching to a running server](reference.md#attaching-to-a-running-server)).
  Code work under [#965](https://github.com/tlockney/ganymede/issues/965)
  is merged; signed-build by-hand checks remain in
  [ganymede-ui#399](https://github.com/tlockney/ganymede-ui/issues/399).
- **Multi-root named mounts (server side).** One server serving several
  folders under a virtual read-only `/` with per-mount rooms, file IDs,
  recovery, grants, kernels, terminals, MCP discovery, `GET /api/mounts`,
  and runtime `ganymede_server_add_mount`/`remove_mount`/`mounts`
  (ganymede 0.19.0) ([Multi-root named mounts](multi-root.md)).
- **Visual redesign and editing in the apps.** Native macOS 26 chrome and
  touch redesign (custom Mac tab strip with drag/detach/dock and Show All
  Tabs, unified Find tab, status bar, recessed code/output well, expanded
  views for long code and tables), type errors as you type, signature
  help, go to definition and rename on Node/Deno and in-app/browser
  kernels (including fetched and cached package types in cdp-kernel
  0.17.0), table and tree views for data files, live Markdown preview,
  and a DuckDB console (cdp-kernel 0.13.0 to 0.17.0, ganymede-ui 0.13.0
  to 0.19.0).
- **Updates.** Opt-in server update check (`GET /api/update`, ganymede
  0.19.0), and hourly Sparkle checks with a Bleeding edge channel in the
  Mac app (ganymede-ui 0.19.0).
- **Multi-folder sidebar on the iPad and iPhone.** The sidebar shows the
  app's Documents folder with any folders you add, built on Ganymede
  0.19.0's multi-root named mounts (ganymede-ui 0.20.0)
  ([ganymede-ui#465](https://github.com/tlockney/ganymede-ui/issues/465)).

## Next

In order of priority.

1. **The notebook as a program.** A notebook takes parameters, returns
   named results, and runs from the CLI, the server API, app links,
   Shortcuts and other notebooks, through one run contract. Grants are
   per notebook and only narrow; `ganymede execute --grant` and
   `save: "copy"` are done. Later, on the same channel and grants: a run
   ledger, a secrets store, and editing other notebooks
   ([What this leaves out](host-api.md#what-this-leaves-out)).
2. **The apps as a full runtime.** The apps run notebooks in-process
   (or, on the Mac, optionally through the background `ganymede serve`),
   with no external server. The in-app kernel stays on the web view's
   Worker: jitless V8 was measured in `spikes/v8-engine/` and not adopted
   ([ganymede-ui#765](https://github.com/tlockney/ganymede-ui/issues/765)).
   Python runs in the apps through Pyodide, a kernel the page loads, so
   Python stays out of the product (ganymede-ui 0.20.0,
   [ganymede-ui#258](https://github.com/tlockney/ganymede-ui/issues/258)).
   Next:
   - device APIs ([`apps/web/packages/device`](https://github.com/tlockney/ganymede/tree/main/apps/web/packages/device));
   - automation: Shortcuts, links, MCP from the Mac app, Spotlight
     ([ganymede-ui#301](https://github.com/tlockney/ganymede-ui/issues/301));
   - remaining iPad/iPhone unsaved-edit and backgrounding follow-ups
     ([ganymede-ui#808](https://github.com/tlockney/ganymede-ui/issues/808))
     and signed-build by-hand checks for the background server
     ([#965](https://github.com/tlockney/ganymede/issues/965),
     [ganymede-ui#399](https://github.com/tlockney/ganymede-ui/issues/399)).
3. **A person and an agent in one live notebook.** Rooms in the apps,
   the journal view and connected machines have shipped (done, above),
   with follow-ups tracked in
   [ganymede-ui#697](https://github.com/tlockney/ganymede-ui/issues/697)
   (connecting to standard Jupyter servers and SSH tunnels, offline
   behavior). Journal sessions get evals
   ([#316](https://github.com/tlockney/ganymede/issues/316)). The agent
   learns of a person's edits and requests (done, above); whether
   `ganymede mcp watch --edits` stays a spike, becomes the default or
   goes is [#795](https://github.com/tlockney/ganymede/issues/795).
4. **TypeScript notebooks for TypeScript developers.**
   [cdp-kernel](https://github.com/tlockney/cdp-kernel) is the
   first-class kernel, on Node and Deno first. Tables, charts, SQL,
   data-file loading in the in-app and browser kernels, and TypeScript
   language help (including package types in the browser kernel,
   cdp-kernel 0.17.0) have shipped (done, above). Remaining editing
   follow-ups: live Markdown preview edge cases
   ([ganymede-ui#673](https://github.com/tlockney/ganymede-ui/issues/673)),
   connecting the Mac text editor and non-TypeScript notebooks to
   Ganymede's LSP relay
   ([ganymede-ui#663](https://github.com/tlockney/ganymede-ui/issues/663)),
   and remaining data-view follow-ups
   ([ganymede-ui#678](https://github.com/tlockney/ganymede-ui/issues/678)).

## Not now

Wanted eventually, but not being worked on:

- MCP Apps: a read-only notebook view for chat hosts
  ([#643](https://github.com/tlockney/ganymede/issues/643)).
- A native kernel for a language other than JavaScript.
- CurveZMQ for the ZeroMQ transport. ipykernel 7 already advertises it.

## Open

- A Linux build for musl (Alpine).
- Distributing the iPad and iPhone app beyond internal TestFlight
  testers, which needs App Review (rule 2.5.2, apps that run code). The
  Mac app is released, signed and notarized.
- A runtime seam for the browser (timers and `spawn` on
  `wasm-bindgen-futures`) and a websocket or `postMessage` transport, so
  the engine runs in a page and not only under WASI.
- Windows interrupts, which ipykernel does through a named event rather
  than a signal.

Tailscale-aware Ganymede
([#816](https://github.com/tlockney/ganymede/issues/816)): listed
logins behind `tailscale serve`, logins and tags from `tailscale whois`
for a server on its tailnet address, the identity in rooms and the log,
the Mac app sharing its server on the tailnet, remotes with no token,
and Tailscale SSH on iPad and iPhone are done. Left: an embedded tailnet
node through tailscale-rs, once it has certificates and `whois`.

## Not planned

JupyterLab server extensions and `jupyter_server` extensions (prebuilt
JupyterLab frontend extensions do work), nbconvert's Python template
exports (custom HTML templates, PDF, LaTeX, slides; script, Markdown,
and Ganymede's self-contained HTML page do work), and the
JupyterHub single-user contract. See [Replacing Python](python-free.md)
for why.
