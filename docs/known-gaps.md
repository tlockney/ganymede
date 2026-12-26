# Known gaps

What Ganymede doesn't do yet, or won't do, in one place. Each item links
to the page with the details. The [roadmap](roadmap.md) says what comes
next, and the troubleshooting step of [Install](install.md)
covers problems with the install itself.

## Platforms

- **Windows** binaries are built and released as a best effort, but not
  tested end to end, and there are no plans for Windows CI
  ([install them](install.md#on-windows)).
  Signal interrupts are not implemented there, so `interrupt_mode:
  signal` kernels can't be interrupted. A kernel runs in a job object,
  so shutdown kills it and every process it started, and they die with
  the server.

- **Linux** binaries need glibc 2.35 or newer. There is no musl build for
  Alpine; [install from source](install.md#from-source) there.
- **macOS** binaries are not signed or notarized. A browser download is
  quarantined; [Install](install.md#macos-blocks-the-binary) has the
  `xattr` fix.

## Frontends

- JupyterLab **server extensions**, which are Python, don't run. Prebuilt
  frontend extensions do; see [JupyterLab and VS Code](frontends.md#extensions).
- Export covers script, Markdown, and Ganymede's self-contained HTML
  page; nbconvert's Python template exports (custom HTML templates, PDF,
  LaTeX, and slides) aren't offered ([Export](frontends.md#export)).
- No JupyterHub single-user mode.
- **Widgets** work in JupyterLab: `ganymede lab install` adds the
  frontends of `jupyterlab_widgets` and [`anywidget`](https://github.com/manzt/anywidget), so ipywidgets from
  ipykernel and cdp-kernel's widgets both render. Widget libraries with
  their own JupyterLab extension need it installed with
  `ganymede lab extension install`.
- **Large output** isn't truncated or rate-limited by the kernel's
  message rate. A client that falls 10,000 output messages behind loses
  the rest of that output and is told, as `jupyter_server`'s rate limit
  does; replies are never dropped.
- **Language servers (`jupyterlab-lsp`) in multi-root mode** are disabled:
  the virtual root `/` has no single filesystem path for `.virtual_documents`
  or `rootUri`, so `LspManager` is turned off and `Lab::page_config` omits
  `rootUri` / `virtualDocumentsUri` when `mounts` is configured. Single-root
  servers keep full LSP support.

## Kernels

- Kernels are found only in the platform Jupyter directories and
  `$JUPYTER_PATH`, not under a Python `sys.prefix`. For a kernel installed
  into a conda or virtual environment, add its prefix with
  `--kernelspec-root`; see [Protocol and kernel host](protocol.md).
- The **in-app Python (Pyodide) kernel** has subshells but only one
  event loop: comm messages, such as a host API reply or a widget's
  callback, reach a cell only while it waits, and a cell run on a subshell
  queues behind the running one. A cell calls the host API over the comm
  itself
  ([Python](https://ganymede-server.com/docs/ganymede-ui/python#while-a-cell-is-awaiting)).

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, where this kernel has no subshells, so it gets no
  > host API.
- The **debugger** (`debug_request` on the control channel) is passed
  through to the kernel untouched. A conformance test stops at a
  breakpoint on kernels that announce one, but JupyterLab's debugger
  panel itself is untested.
- [The Python client](python-client.md) has no host API and no device
  API: a Python cell can't ask the server or the app for anything
  ([tlockney/ganymede#1097](https://github.com/tlockney/ganymede/issues/1097)).
  The apps' Python kernel (Pyodide) doesn't bundle the client
  ([tlockney/ganymede#1096](https://github.com/tlockney/ganymede/issues/1096)).

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

## Notebooks

- nbformat 1 and 2 notebooks can't be read. nbformat 3 notebooks are
  upgraded to 4.5 when opened and saved as 4.5, as Jupyter does.
- A notebook changed on disk while it is open is not reloaded into the
  frontend, unless the frontend opened it through a document room
  (Ganymede's apps do, and JupyterLab does with the collaboration
  extensions; see [Live editing and document rooms](rooms.md)).
  Other frontends see the change on the next open.

## The app

- The Mac app is released, signed and notarized, but not in the Mac App
  Store. The iPad and iPhone app is on TestFlight for internal testers
  only; anyone else builds it from source. See
  [Ganymede's app](app.md#the-mac-ipad-and-iphone-app).
- The iPad and iPhone run only cdp-kernel's TypeScript kernel and Pyodide's
  Python kernel on the device; other kernels need a kernel server.

## Embedding

- `ganymede-engine` builds for iOS, Android, and wasm (WASI), but there is
  no runtime seam for running it in a browser page yet.
- The ZeroMQ transport has no CurveZMQ encryption; see
  [Security](security.md) for exposing a server beyond your machine.
