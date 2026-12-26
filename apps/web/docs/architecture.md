# Architecture

How ganymede-ui is put together: a web app built from JupyterLab's
notebook packages, a few ways to get kernels and notebooks, and a Mac and
iPad app that wrap it. This page describes `main`; the latest release may
not have all of it (see the [changelog](../CHANGELOG.md)).

ganymede-ui is a client of Ganymede's API, as the
[User interfaces](https://ganymede-server.com/docs/ui) page asks of any UI.
Nothing here is in Ganymede's Rust core, and the app runs against any
Jupyter server that speaks the same REST and websocket API.

## What it is built from

- **JupyterLab** is Jupyter's own web UI. Its features ship as npm
  packages: `@jupyterlab/notebook` (the notebook widget),
  `@jupyterlab/cells`, `@jupyterlab/rendermime` (output renderers),
  `@jupyterlab/codemirror` (the editor), and more. Inside JupyterLab they
  are loaded as plugins into an application built on **Lumino**,
  JupyterLab's toolkit for widgets, commands and plugins. ganymede-ui uses
  the packages as plain libraries instead, with no JupyterLab application:
  it renders the same notebook, and does by hand the wiring JupyterLab's
  plugins would do.
- **`@jupyterlab/services`** is the client half of the Jupyter server API
  (REST and websocket). Its `ServiceManager` bundles one manager each for
  contents (notebook files), kernels, sessions (which kernel belongs to
  which file) and kernelspecs (which kernels can be started). It is the
  only way ganymede-ui reaches notebooks and kernels.
- **JupyterLite** is Jupyter with no server: everything runs in the
  browser. Its `@jupyterlite/services` package answers the same server API
  from inside the page, stores files in the browser, and runs kernels in
  Web Workers, so `@jupyterlab/services` works against it unchanged.
  ganymede-ui uses only that package, not JupyterLite's application, to
  run kernels without a server: the rest of the app sees an ordinary
  `ServiceManager` and doesn't know the difference. This is how the
  browser mode works (see
  [In-page server and kernels](#in-page-server-and-kernels)).
- **cdp-kernel** ([tlockney/cdp-kernel](https://github.com/tlockney/cdp-kernel))
  is a TypeScript and JavaScript kernel. Its browser build runs the kernel
  in the page with no Node or Deno, and is the default in-page kernel.
- **React** draws the app around the notebook (sidebar, toolbar, sheets),
  **Vite** builds it, and **Workbox**, a service-worker library, makes it
  an installable app that works offline (a PWA).

## The parts

![The shell and notebook use one ServiceManager, built by one of three backends](images/backends.svg)

| Part                             | Where                                                                                                                                                                                                                  |
| -------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Backends                         | [`src/lib/backends.ts`](../src/lib/backends.ts)                                                                                                                                                                        |
| In-page server and kernels       | [`src/lib/lite.ts`](../src/lib/lite.ts), [`src/lib/cdp-kernel.ts`](../src/lib/cdp-kernel.ts), [`src/lib/pyodide-kernel.ts`](../src/lib/pyodide-kernel.ts), [`scripts/pyodide-assets.ts`](../scripts/pyodide-assets.ts) |
| Service-worker relay             | [`src/lib/lite-sw.ts`](../src/lib/lite-sw.ts), [`public/lite-service-worker.js`](../public/lite-service-worker.js)                                                                                                     |
| Notebook                         | [`src/components/NotebookPane.tsx`](../src/components/NotebookPane.tsx), [`src/lib/jupyterlab.ts`](../src/lib/jupyterlab.ts), [`src/lib/widgets.ts`](../src/lib/widgets.ts)                                            |
| Shell                            | [`src/App.tsx`](../src/App.tsx), [`src/components/`](../src/components/), [`src/styles/`](../src/styles/)                                                                                                              |
| Build and PWA                    | [`vite.config.ts`](../vite.config.ts)                                                                                                                                                                                  |
| Agent (optional, off by default) | [`packages/agent/`](../packages/agent/), [`src/components/SettingsSheet.tsx`](../src/components/SettingsSheet.tsx)                                                                                                     |
| Mac and iPad app                 | [`apple/`](../../apple/README.md)                                                                                                                                                                                      |

## Backends

The UI talks to one object, a `ServiceManager.IManager` from
`@jupyterlab/services`: contents, kernels, sessions and kernelspecs.
Anything that can build one is a backend. `connect(config)` in
`backends.ts` builds it from a `BackendConfig`:

- **`ganymede`**: the stock `ServiceManager` over REST and websocket, at
  `url` with `token`. An empty `url` means this page's origin, which is how
  the app runs when Ganymede serves it (`ganymede serve --static-dir`,
  `ganymede ui`) and under `npm run dev`, whose proxy forwards `/api`.
  `connect` asks `api/status` first, so a wrong token fails with a message
  instead of a hung kernel list.
- **`ganymede` with `kernels: 'page'`**: notebooks on the server, kernels
  in this page. It builds the in-page server below with a `ContentsManager`
  pointed at the server. This is for a server that has no kernels of its
  own.
- **`browser`**: everything in the page. Notebooks are stored in IndexedDB,
  kernels run in Web Workers. Nothing is sent anywhere.

Where the app connects is decided in this order (`App.tsx`):

1. `?token=` or `?kernels=page|both|server` in the URL, as `ganymede serve`
   prints it and the Apple apps pass on every launch. They are removed from
   the address bar once read.
2. The connection saved in `localStorage` (`ganymede-ui:backend`), with
   its token from `sessionStorage` (`ganymede-ui:token`); the token never
   goes in `localStorage`.
3. A login cookie for this page's server: when `api/status` answers, the
   app connects to its own origin with no token.
4. Otherwise the start screen (`StartScreen`, shown by `EmptyState`) offers
   Try a Notebook, Open a Notebook… and Connect to a Server…; only the last
   opens the connect sheet. The first two set a pending start in `App`
   (the sample, or the picked file), connect the browser backend, and run it
   once that backend is up; the sheet picking a backend, or a failed
   connection, drops it. The Apple apps always arrive with a config, so
   they never show it.

The URL can also say what to open, as an Apple app window opened on one
file does: `?open=<path>` opens that notebook once connected, with the
sidebar closed, and `?dir=<path>` is the folder the sidebar lists on that
first connection (by default the notebook's folder, or the server's root).
Paths are relative to the server's root; leading, trailing and repeated
`/` are dropped, so an absolute path works against a server rooted at `/`.
`readLaunch` (`src/lib/launch.ts`) reads both once. Both then stay in the
URL, kept in step with the open notebook and the folder the sidebar shows
(`dir` is left out when the page would start there anyway), so a reload
comes back to both. New notebooks go in the sidebar's folder. Picking
another backend in the connect sheet drops both; retrying the same server
there (say with a corrected token) keeps them. The page title is the open notebook's name.

Before the connect sheet switches backends, it saves the open notebook
(#792): it connects only once the save went through, and says "Saving…"
meanwhile. A save that fails (the pane says why), or that the server
doesn't answer within `SERVER_TIMEOUT_MS` (the sheet says so), stops the
switch, and the sheet, its fields fixed, offers Keep Editing, Download a
Copy (the controller's `download`) and Switch Without Saving (its
`discard`, so the pane's teardown doesn't save). Cancel during the save
drops the switch.

Closing or replacing a dirty notebook in the page (opening another
file, creating a new notebook, opening examples, or opening a DuckDB
console in the page) also awaits its save first (#808): when the save
fails or times out, `UnsavedSheet` (`UnsavedChoice`) asks whether to
Keep Editing, Download a Copy, or Switch Without Saving. In the Apple
apps, `SwitchSaveCoordinator` applies the same save-before-switch guard
before `ContentView.switchPlace` retires the old page on iPad and iPhone
(including links and Spotlight) and before `AppModel` restarts the server
for Settings › Kernels or remote server changes, and backgrounding the
iPad or iPhone scene saves the open notebook inside a background task
while `WebViewCoordinator` marks terminated WebKit processes not-ready
until reloaded. While a notebook has unsaved edits, `local-recovery.ts`
keeps a debounced snapshot in per-origin IndexedDB (`ganymede-ui:local-recovery`,
keyed by backend scope and notebook path, capped at 10 MiB per notebook
and 50 MiB total with oldest-first eviction, and flushed immediately on
failed save, offline edits, `visibilitychange` to hidden, and `pagehide`).
Snapshots clear automatically when a save succeeds or edits are
discarded; on reopen after a failed save, offline reload, or WebKit
content-process termination, `NotebookPane` offers the copy in a
non-blocking `RecoveryBanner` and `RecoverySheet` alongside any distinct
server recovery copies. `NotebookSaver` and `RoomSaver` also report
in-flight (`saving`) and unconfirmed (`SaveUnconfirmed` timeout or
mid-save drop, cleared on the next confirmed save) states to
`NotebookPane`, which pairs them with room/browser offline state to
surface `Saving`, `Offline edits`, and `Save unconfirmed` in
`header-status.ts`, `Toolbar`, and `PageState`, mirrored natively in
`PageState.swift`, `HeaderStatus.swift`, and `StatusBarState.swift` across
the Mac, iPad, and iPhone chrome.

Switching backends disposes the old `ServiceManager`, once the last
saves of the panes that closed on it (`pendingHandoffs` in
`src/lib/rename.ts`) are done, or after `SERVER_TIMEOUT_MS`: they save
through its contents manager. An effect on `backend` does it, after the
commit that shows the new one, so those panes have handed their saves
off by then. A server's kernels keep running, as they do when a notebook
closes, and show under Running when the app connects to that server
again. Kernels in the page have nowhere to come back to, so the in-page
manager shuts them down first, which terminates their Workers.

A pane's last save is left under the server's scope (`recentsKey`) and the
path, so a pane opening the same path on another server doesn't wait for
it or show its failure. When the page lets a server go, it shows a
dismissable notice naming that server for each last save left on it that
failed and wasn't shown yet, unless the person has gone back to it, where
the pane that opens the file tells them.

## In-page server and kernels

This is the JupyterLite part: a stand-in for a Jupyter server that runs in
the page, so kernels can run with no server at all. JupyterLite's own
application assembles it from Lumino plugins. ganymede-ui has no plugin
system, so `createLiteServices` in `lite.ts` wires the same
`@jupyterlite/services` classes by hand and returns a `ServiceManager`, as
`connect` does for a real server:

- `LiteKernelClient`, `LiteSessionClient` and `LiteKernelSpecClient`
  answer the kernel, session and kernelspec APIs in the page. Kernel
  websockets are faked with `mock-socket`, a library that stands in for
  `WebSocket` inside the page.
- Contents come from `BrowserStorageDrive` (IndexedDB, the browser's
  database, through the `localforage` library), or from the server's `ContentsManager` in `kernels:
'page'` mode.
- Events and the user identity stay in the page (`LocalEvents`,
  `LocalUser`), since nothing answers `/api/events` or `/api/me` here.

Three kernels are registered:

- **TypeScript (cdp-kernel)**, `cdp-browser`, the default.
  `CdpBrowserKernel` wraps `startBrowserKernel` from
  `@tlockney/cdp-kernel/browser`: the kernel's message handling runs on the
  page and cells run in a module Worker. It answers every request itself,
  so messages pass through as Jupyter JSON. The wrapper copies the parent's
  session id into replies, which `LiteKernelClient` routes on, and
  `CdpAwareKernelClient` sends interrupts as an `interrupt_request`, since
  JupyterLite's own interrupt only cancels its message queue.
  The app serves the libraries `jupyter.chart` imports (vega, vega-lite
  and linkedom) from `kernel-modules/`, built by
  [`scripts/kernel-modules.ts`](../scripts/kernel-modules.ts), and maps
  cdp-kernel's specifiers to them with the kernel's `modules` option, so
  charts draw offline. The apps' kernel page does the same.

  `jupyter.sql` works the same way for DuckDB's module, which is served
  from `kernel-modules/` too. DuckDB's wasm and worker are 36 MB, so
  they don't ship in the app. Instead,
  [`src/lib/duckdb-files.ts`](../src/lib/duckdb-files.ts) fetches them
  from jsDelivr into the page's Cache Storage when DuckDB is first used:
  an `execute_request` whose code names `sql` (seen by the in-page kernel
  and the apps' kernel page), the DuckDB console, a Parquet file, or
  Settings > Offline SQL. A visit that uses none fetches nothing, and a
  fetch that fails is tried again on the next use, except when the
  browser had no room to keep the files: then only Download or Try Again
  in Settings tries again, and the data views go on without the cache.
  As the page loads it
  reads what an earlier visit kept, without fetching. Kernels started
  after the files are mapped get them as blob URLs, so SQL runs offline.
  Until then, the kernel loads them from jsDelivr.

  Typed help (completion, tooltips, type errors, signatures, definition
  and rename) comes from TypeScript 6, which cdp-kernel's language
  service runs in a Worker of its own. The app serves `typescript.js`,
  the `lib.*.d.ts` files `lib.esnext.d.ts` reaches, and cdp-kernel's
  `runtime/*.d.mts` from `kernel-typescript/`, built by
  [`scripts/kernel-typescript.ts`](../scripts/kernel-typescript.ts)
  (9.7 MB). Nothing is fetched until a notebook first asks for typed
  help. The apps' kernel page does the same.

- **JavaScript (Web Worker)**, `javascript`, from
  `@jupyterlite/javascript-kernel`.

- **Python (Pyodide)**, `python`, from `@jupyterlite/pyodide-kernel`
  ([`src/lib/pyodide-kernel.ts`](../src/lib/pyodide-kernel.ts)).

  [`scripts/pyodide-assets.ts`](../scripts/pyodide-assets.ts) copies the
  Pyodide core runtime (`pyodide.mjs`, `pyodide.asm.mjs`, `pyodide.asm.wasm`,
  `python_stdlib.zip`), `@jupyterlite/pyodide-kernel`'s local wheel index
  (`piplite`, `pyodide_kernel`, `ipykernel` shim, `widgetsnbextension` stubs),
  and SHA-256-verified wheels for kernel startup (`micropip`, `jedi`,
  `ipython`, `comm`) plus `numpy`, `pandas`, `matplotlib`, and `ipywidgets`
  into `pyodide/` alongside a trimmed `pyodide-lock.json` listing only the
  bundled packages and a matching Pyodide CDN package index (`cdn/all.json`)
  listing unbundled Pyodide wheels with pinned SHA-256 digests. When the page
  is cross-origin isolated (`Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp`, set in `vite.config.ts` for
  `dev`/`preview` and configurable on `ganymede serve` via `[static_headers]`
  in `ganymede.toml`), `GanymedePyodideKernel` spawns
  [`src/lib/pyodide-coincident.worker.ts`](../src/lib/pyodide-coincident.worker.ts)
  with a `SharedArrayBuffer` wired to `pyodide.setInterruptBuffer(...)` so
  interrupt sends `SIGINT` (`2`) in place without losing kernel state (and
  `input()` / DriveFS run directly over `coincident`). Without cross-origin
  isolation, `lite.ts` waits briefly for the service worker before starting the
  Comlink Worker for `input()` and DriveFS `open()`, and interrupting Python
  falls back to restarting the kernel with a `state-reset` notice explaining
  why.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

  The kernel has subshells (JEP 91), so a waiting cell gets comm messages.
  There is no second thread: `GanymedePyodideKernel` answers the subshell
  requests, and comm, `comm_info` and `kernel_info` messages on a subshell
  enter the Worker beside the running cell, whose parent header and `busy`
  status are restored after each. A cell holds JupyterLite's per-kernel
  lock, so `lite.ts` wraps the server end of the kernel's fake websocket
  and hands those messages straight to the kernel. The interrupt buffer is
  only read by running Python, so `interrupt()` also posts a message to the
  Worker, where
  [`src/lib/pyodide-subshells.worker.ts`](../src/lib/pyodide-subshells.worker.ts)
  cancels the cell's asyncio task, or what it waits on in `run_sync` (which
  `time.sleep` uses).

  On each start and restart, `lite.ts` reads
  [`src/lib/pyodide-settings.ts`](../src/lib/pyodide-settings.ts)
  (`ganymede-ui:pyodide`, toggled in `SettingsSheet`): no request goes to
  jsDelivr or PyPI during startup or when importing bundled packages; when
  **Install Python packages from the internet** is on (default), `%pip install`
  and `micropip.install` resolve bundled packages locally and other packages
  from the matching Pyodide CDN index and PyPI; when off,
  `disablePyPIFallback` is set, the CDN index is omitted, and
  `GanymedePyodideKernel` hooks `piplite` and `micropip` so unbundled installs
  fail with an error naming the setting without making external requests.

## Service-worker relay

A kernel in a Worker that needs a synchronous answer from the page (reading
or writing a notebook file, `input()`) makes a synchronous `XMLHttpRequest`
to `api/drive` or `api/stdin/kernel`. The page can't answer that directly,
so a service worker catches the request and relays it on the
`/sw-api.v1` `BroadcastChannel`. `ServiceWorkerBridge` in `lite-sw.ts`
answers on the page side: drive requests from the contents manager, stdin
from the kernel client. The kernel puts the page's `browsingContextId` in
each request and the relay adds a `requestId`; tabs and kernels share the
channel, so the bridge skips other pages' requests and the relay matches
the reply on both.

The Worker is blocked until its request is answered, so every request gets
an answer. The bridge answers `null` when a request fails, when it has no
handler for it, and, for whatever is still pending, when it is disposed.
The relay answers `null` itself when a drive request gets no answer in 30
seconds; stdin requests wait for a person, so they have no limit. DriveFS
turns `null` into `EINVAL`.

![A kernel's synchronous request goes through the service worker and the BroadcastChannel to the page, and the answer comes back the same way](images/sw-relay.svg)

An origin has one service worker per scope, and the kernel Workers must be
controlled by it too, so the relay can't have a scope of its own. In the
production build Workbox's worker loads it with `importScripts`
(`vite.config.ts`); `npm run dev` has no Workbox worker and registers
`public/lite-service-worker.js` alone. The relay is the relay part of
JupyterLite's service worker, adapted.

## Notebook

`NotebookPane` shows one file. It holds JupyterLab's `Notebook` widget,
its `NotebookModel`, and a `SessionContext`, which rejoins the kernel
already running for the file but starts none on open: reading a notebook
shouldn't start a kernel. The first run (toolbar, Shift+Enter, any run
command) starts the kernel the file names, or the default when it names
none; until then the status line under the title shows no kernel state,
and picking another kernel only changes which one that is. A kernel the
file names that isn't installed here (a Python notebook with no Python) is
not swapped for another: the status line shows it as not installed, and a run
asks for a kernel to be picked. It loads and saves nbformat
through the backend's contents API and gives the toolbar a
`NotebookController` (run, interrupt, restart, restart and run all,
change kernel, save, download, trust). A failed action shows its error in the pane.

`problems.ts` turns failures into what the pane's notice says: what
happened, and the next step as a button (Restart for a dead kernel,
Retry for an unreachable server, a lost kernel connection or a failed
save, a kernel picker for a missing kernelspec, Restart & Run All when
an interrupt reset the kernel's state). Restarting a dead
kernel starts a new one of the same kind, since a dead kernel's
connection can't restart it. cdp-kernel marks a reset with
`cdp_kernel.state_reset` metadata on the stderr note it prints
(`state-reset.ts`); a kernel without it shows no notice.

`run-status.ts` shows, on the cells, which
one the kernel is running (with its time and an Interrupt button) and
which are queued behind it. JupyterLab marks every cell sent to the
kernel as running, and a kernel runs them in order, so the first one
still marked is the one running.

`NotebookSaver` (`saver.ts`) does the saving, as JupyterLab's document
context does: one save at a time, a check of the file's `last_modified`
before writing (a conflict when it is newer by more than 500 ms), and the
dirty flag cleared only if no edit arrived during the round trip. The
save sends the loaded `last_modified` too, which Ganymede checks again
under its save lock (409). The pane autosaves a dirty notebook every 120
seconds and when the page is hidden, and asks on `beforeunload`.
`changedOnDisk` runs the same check in the save queue, so the pane's own
write is never taken for another's; the pane calls it every 5 seconds
while the page shows and on `focus` and `visibilitychange`. A change, or
a save that meets one, locks the pane: no save writes until Reload (the
load effect runs again; the teardown drops the edits and leaves the
kernel, which the new session rejoins) or Unlock (`accept` takes the
version on disk that locked it as the saver's base, so saves write over
it and the checks go on: a newer change locks again). Before locking on
a change the check found, the pane tries `pull`: in the same queue, with
no unsaved edit and no code cell running, it fetches the file and loads
it into the existing model with `fromJSON` (same notebook widget and
session, so the kernel stays; scroll and active cell are put back), then
takes the file's time as its base. An edit typed during the fetch, or a
cell that starts running, makes it give up and lock instead (#508).

On a Ganymede server the pane opens the notebook in its document room
instead (#183, `room.ts`). `NotebookRoom.join` asks `PUT
/api/collaboration/session/{path}` for the file id and the server's
session id, connects a y-websocket (`y-websocket`'s `WebsocketProvider`)
to `/api/collaboration/room/json:notebook:{id}`, and waits for the first
sync. The notebook model is built on the room's `YNotebook`
(`collaborationEnabled`), so edits flow both ways as they happen and the
dirty flag is the room's shared `state.dirty`, which the server clears
when it saves. `RoomSaver` stands in for `NotebookSaver`: a save sends
`jupyter-collaboration`'s raw `save` message and waits for its answer
(`failed` when a merge let the file win a cell; a dropped connection
fails it at once, since the answer can't come on the next one), a move
just follows the rename (the server moves the room's file id), and there
is never a change on disk, so the pane skips its disk check and its
120-second autosave. `room-recovery.ts` watches the room's `ystate` (`save`,
`save_error`, `recovery`) and integrates with `/api/collaboration/recovery`
(degrading cleanly on `404` for older servers) to surface **Save needs
attention** in `RecoveryBanner` and diff, restore (via the contents API then
`DELETE`), or discard copies in `RecoverySheet`.

The server's closes: 4404 (file deleted) stops saves and says so. A 1003
`unknown_session` means the server restarted and rebuilt the room from
the file; this document's history can't merge into the new room (its
item ids collide with different content), so the room stops and the pane
opens the notebook again, as Reload does, with a notice if it had edits
the server hadn't saved. A close during the join fails
the join at once. If the join fails (a server without rooms, a refused
room) or the first sync takes over 15 seconds, the pane falls back to the
contents API. The room is disposed after the model, since it owns the
model's shared notebook, and also when opening fails after the join. A
save while the connection is down waits up to ten seconds for it to come
back and sync, so edits made meanwhile reach the server first; the save
made when switching files relies on this. A refused close stops saves,
as a deleted file does.

Trust: the server doesn't put `trusted` marks in the room; it decides
trust when it saves. So on open the pane reads the file through the
contents API, as the server marks it, and trusts each code cell it marks
trusted, by id, when the cell's outputs in the room are the ones the
file holds (`trustFromFile`, compared by `sameOutputs` with lines joined
and key order ignored): the file can be behind the room, and its trust
is for its own outputs, not whatever the cell shows now. It sets that
trust in this page only (`trustHere`): JupyterLab's own way writes into
the shared document and would mark the notebook edited for everyone.
Outputs another client writes into a cell this page has (an agent's run
through the server, or a change on disk the server merged) take that
cell's trust away here (`watchRemoteOutputs`); a cell another client
inserts keeps its shared `metadata.trusted` mark, described below. While
some outputs are untrusted, the pane reads the file again two seconds
after the room's saves settle, since the server trusts outputs from its
own runs, and drops a read that outputs changed during. The other way, a
room does share trust: JupyterLab's cell model writes `metadata.trusted`
into the shared cell when a cell is trusted (this page ran it, or Trust
Notebook), and every client of the room reads it there. So a cell
trusted in one window is trusted in the others, even one holding an
unsigned file's outputs the server wouldn't trust. The server ignores
the mark when it signs the file. A new notebook's room has no cells, so
the pane adds an empty code cell, as `fromJSON` does for a file.

Inside JupyterLab, the editor, renderers and commands come from plugins.
`jupyterlab.ts` builds them once and shares them across notebooks: the
CodeMirror registries, a rendermime registry with JupyterLab's default
MIME extensions (Markdown, MathJax, JSON, JavaScript), the notebook
commands with JupyterLab's default shortcuts, and `attachEditing`, which
adds kernel completion (Tab), inspection tooltips (Shift+Tab), find and
the cell toolbar. Every binding is listed once in `shortcuts.ts`, which
also drives the shortcuts sheet and stores custom keys in `localStorage`.

ipywidgets load with the first notebook, as their own chunk
(`widgets.ts`). JupyterLab's widget plugin needs the application and a
document context, so the app uses `KernelWidgetManager`, the manager
JupyterLab uses for consoles, one per kernel. Widget state is written to
the notebook's metadata before each save.

Without a kernel, widgets render from that saved state, as nbviewer and VS
Code show them and JupyterLab doesn't: a manager with no kernel builds the
models without comms, so a slider moves and `jslink` holds, but nothing
reaches the kernel. When a kernel starts, its manager renders new outputs
and also loads the saved models the kernel doesn't have, as JupyterLab's
notebook manager does, so a save keeps them. Widget outputs drawn from the
saved state render again then, so a kernel the session rejoins drives them. The widget-view renderer is
not safe, as in JupyterLab (an HTML widget's value is HTML), so a notebook
nobody trusted shows its widgets' text until Trust Notebook.

Trust follows Jupyter's model: the server marks cells trusted when it serves
a signed notebook, and Trust Notebook in the toolbar calls
`POST /api/contents/{path}/trust`. The browser backend keeps no signatures,
so trust there lasts while the notebook is open.

Trusted HTML and JavaScript outputs don't render in the app's document, as
they do in JupyterLab: `output-frames.ts` swaps their renderers for ones
that put each output in an iframe with `sandbox` minus `allow-same-origin`
(an opaque origin: no cookies, storage or app DOM), a meta CSP, and the content
in `srcdoc`. The frame's one message out is its height, accepted only
from that frame's window. A frame grows to fit its content up to
20,000 px; past that it stops growing and the content scrolls inside
it. Untrusted HTML still renders in the page
through JupyterLab's sanitizer; Markdown outputs are always sanitized,
since trusted Markdown would run its HTML's scripts in the page; SVG
renders as an `<img>`, untrusted too (JupyterLab refuses untrusted SVG,
which hid every SVG plot in a notebook made elsewhere), since an image
runs no scripts and loads nothing. ipywidgets still render in the page.

Long stream and error outputs scroll inside a box 32em high instead of
growing the notebook, and table cells use tabular figures so columns of
numbers line up. `e2e/reading.spec.ts` screenshots notebooks made
elsewhere (`e2e/fixtures/reading`, built by
`scripts/make-reading-fixtures.py` with a real Python kernel) in light and
dark, to check how the app reads them.

## Shell

React components in `src/components/` draw a macOS-style window: a
translucent source-list sidebar (the backend's files), a unified toolbar,
and sheets for connecting and for shortcuts. `src/styles/app.css` styles
the shell. JupyterLab's light and dark `--jp-*` variables follow the
system setting (`theme.ts`), and `src/styles/jupyter.css` overrides some of
them so the notebook matches the shell. Restyling through those variables
works; changing Lumino's layout does not, so the notebook scrolls itself.

In the web UI, `useServerUpdate` (`src/lib/update-notice.ts`) checks
`GET /api/update` on non-machine Ganymede server connections and renders
`UpdateNotice` (`src/components/UpdateNotice.tsx`) at the foot of the content
pane when a newer `ganymede` binary is available. It skips the native Apple
apps (`isNativeApp` in `src/lib/native.ts`), connected-machine mounts, and the
in-browser backend, degrades quietly on `404` or errors, retries briefly while
a newly started server's first check is in flight, and remembers dismissal per
target version in `localStorage` (`ganymede-ui:update-notice`).

## Build and PWA

Vite builds the app (`npm run build`, output in `dist/`). `vite.config.ts`
adapts a few webpack habits of JupyterLab's packages: SVG imports as
strings, `~pkg/` paths in stylesheets, and MathJax's CommonJS modules. It
also dedupes React (JupyterLab's packages bring React 18 copies of their
own). The build target is Vite's default baseline (at Vite 8, Baseline
Widely Available: Chrome and Edge 111, Firefox 114, Safari 16.4); every
web view the Apple apps run in (macOS 26, iOS 26) is newer.

`vite-plugin-pwa` adds the manifest and a Workbox service worker that
precaches the app, so it works offline and installs as an app. `/api/` is
never cached. `kernel-typescript/` and `pyodide/` aren't precached either:
each is cached on first use (`CacheFirst`). The release is this `dist/` as a
static site (`ganymede-ui-X.Y.Z.tar.gz` and `.zip`), which `ganymede ui install`
downloads; see [releasing](../../../docs/releasing.md#the-web-app).

## Agent

An optional agent (ganymede-ui#123) built on Pi Durable
(`@earendil-works/pi-durable`) lives in [`packages/agent`](../packages/agent/).
It is off by default and turned on in the Settings sheet (the sidebar's
settings button, or a `ganymede:show-settings` window event).

- `settings.ts` holds the settings (provider, model, a custom server's URL)
  and the API keys. The app imports it up front, so it has no Pi runtime
  code. Settings go in `localStorage`; a key goes in `sessionStorage`, or
  `localStorage` when the person asks to remember it, behind pi-ai's
  `CredentialStore` interface. Keys never go in IndexedDB: kernel Workers
  on the page's origin can open IndexedDB but have no Web Storage. In the
  Apple apps, `KeychainCredentialStore` keeps keys in the Keychain behind
  the same interface: it asks the app's `agentKeys` script message
  handler, which answers only the main frame on the origin of the page
  the app loaded, and only for the known providers (ganymede-ui#166).
  An HTML file opened from `/files` doesn't pass: Ganymede serves `/files`
  with a sandbox CSP (since 0.6.0, ganymede#298), so the file runs on an
  opaque origin.
  The Settings sheet then shows no "Remember" choice.
- The Mac, iPad and iPhone apps edit the same settings in their native
  Settings (`SettingsWindow.swift` on the Mac, `SettingsScreen.swift` on
  iPad and iPhone; ganymede-ui#210, #332): the app calls
  `window.ganymede.call` (`src/lib/native-agent.ts`) to read and save
  them, list a provider's models and run Test, and writes the key to the
  Keychain item the page reads. The page's Settings sheet stays for the
  browser.

- `models.ts` builds pi-ai's models for the chosen provider: Anthropic,
  OpenAI, Google, an external OpenAI-compatible server (OpenRouter,
  Ollama Cloud), or a local OpenAI-compatible server (Ollama, LM Studio).
  The app loads it with a dynamic `import()` only when the agent is on.
  Its chunks, and chunks reached only through it, are named `agent-*`,
  and the PWA caches them on first use instead of precaching them for
  everyone.

- Each notebook's conversation is its own IndexedDB database. An item in
  local storage per notebook (`ganymede-ui:agent-session:<id>`,
  `src/lib/agent-workspace.ts`) names it: a key is minted when the
  notebook's agent first opens, and the item moves with a rename, so a new
  file at the old path gets another (ganymede#1226). A notebook's id is its
  server and path. A trash, or an eviction past 5000 items, deletes the
  database with the last item naming it (ganymede#1232). In a
  window on this Mac other than through the app's own server, the Mac app
  gives the page that server's folder (`window.ganymedeLocalRoot`), and the
  id is the one the app's own server gives the file. Both storages belong to
  the page's origin, port included, so the app keeps to one port.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, which leaves the database behind.

- `index.ts` and `tools.ts` are the spike's harness and notebook tools
  (ganymede-ui#124); the agent panel that uses them comes next.

## Mac and iPad app

[`apple/`](../../apple/README.md) is a SwiftUI app for macOS and iPadOS (and
iOS) built from one set of sources. XcodeGen generates the Xcode project
from `apps/apple/project.yml`. It runs Ganymede in its
own process and shows this web app in a `WKWebView`:

![The app process: SwiftUI, the Ganymede server from GanymedeFFI, and a web view showing ganymede-ui](images/apple-app.svg)

- `GanymedeFFI.xcframework` is
  [`crates/ganymede-ffi`](https://github.com/tlockney/ganymede/tree/main/crates/ganymede-ffi)
  built for macOS and iOS. Its C API takes the server config as JSON (the
  keys of `ganymede.toml`), starts the server, and returns its URL with a
  token. `ServerHost.swift` wraps it.
- `AppModel.swift` starts the server with the bundled `dist/` as the
  static site, keeping to one port so the page keeps its origin, its
  `localStorage` and its agent sessions (`ServerPorts`: another port only
  for a launch that finds it taken). On the Mac it serves `/`, and each window
  (`WindowTarget.swift`) loads the page with `?open=` a notebook's absolute
  path or `?dir=` a folder's, so any file opens without a restart. On iOS
  it starts in multi-root mode (`"mounts"` in the server config, updated live
  with `ganymede_server_add_mount` and `ganymede_server_remove_mount`), always
  mounting the app's own `Ganymede` folder beside each user-picked folder. The
  server trades the token in the URL for a login cookie.

- The Mac app imports the `org.jupyter.ipynb` type (`.ipynb`, conforming
  to `public.json`) and declares it as a document type it edits, so the
  Finder offers it under Open With and it can be the default app for
  notebooks (Ganymede > Make Default App for Notebooks). Workspace windows
  are a `WindowGroup(id: WorkspaceTabs.sceneID, for: WindowTarget.self)`,
  each hosting an ordered list of tabs in a custom tab strip directly
  below the toolbar (`Tabs/WorkspaceTabStore.swift`,
  `WorkspaceTabStrip.swift`, `TabDragCoordinator.swift`,
  `TabOverviewOverlay.swift`; #904, #905): notebooks, consoles, folders,
  connected machines, text editors and standalone terminals live as tabs
  in one workspace window, with live web views and shells moving across
  windows intact on drag-detach, dock, `Move Tab to New Window` and
  `Merge All Windows`. Files opened from the Finder come to the app
  delegate's `application(_:open:)`, which queues them in `OpenRequests`;
  opening an already-open notebook focuses its tab.
- Two sandboxed app extensions give notebooks a Quick Look preview and a
  Finder thumbnail (`apps/apple/Sources/QuickLook`). The preview shows
  `preview.html`, a page of its own (`vite build --mode quicklook`, about
  5 MB) that renders the file with this app's notebook view and
  rendermime, read-only and with every output untrusted, in a web view
  that loads it through a `ganymede-preview:` scheme handler: WebKit runs
  no module scripts from `file:` URLs, and there is no server. Its
  Content-Security-Policy loads nothing from the network. The thumbnail
  draws the first headings, code, and outputs (or the first PNG or JPEG)
  natively from the JSON, which is quicker than starting a web view.
- A notebook tab acts as a document (`DocumentWindow.swift`).
  The page posts `{ path, dirty }` to the `document` message handler
  (`src/lib/native.ts`) whenever the open notebook or its unsaved state
  changes. Each tab keeps its own `PageDocument` (so background tabs stay
  tracked for quit confirmation while the active tab drives the window's
  proxy icon, edited dot, and `NSDocumentController` Open Recent). File >
  Save, and the Save / Don't Save prompts on close and quit, call
  `window.ganymede.save()` in the page with `callAsyncJavaScript`. That
  save returns whether the notebook was saved, so a failed save keeps the
  tab or window open. The close prompt comes from a stand-in window
  delegate that forwards everything else to SwiftUI's.
- Native chrome (#205): loaded with `chrome=native`, the page shows only
  the notebook, with no sidebar or toolbar, so the app can draw its own.
  The page posts its `PageState` (open path, unsaved edits, kernel and its
  status, cell type, the kernels to pick from, the backend) to the `state`
  message handler whenever it changes, and the app runs commands with
  `window.ganymede.command(id, arg)`: the page's own (`PAGE_COMMANDS` in
  `src/lib/native.ts`: open, new-notebook, run, interrupt, cell-type, …)
  or any notebook command by its id in the shortcuts table. In the app,
  `PageModel` (`PageModel.swift`, one per tab on the Mac) holds the state
  and runs the commands, and `PageCommand` builds the script with its
  arguments JSON-encoded. The Mac app loads every window this way (#206,
  #207): its floating sidebar (`NativeChrome.swift`, `NavigatorSidebar.swift`,
  `NavigatorTab.swift`) reads the folder from disk with `FileManager` (or
  through a connected machine's mount), and its toolbar, `StatusBar.swift`
  (#882), `Inspector.swift` and Cell/Kernel menus drive the active tab's
  page. The iPad (#208, #914) and iPhone (#209, #915) load it this way
  too, with sidebar paths prefixed by their mount name (`<mount>/<relative>`)
  across `Ganymede` and each picked folder. The iPhone's root screen is that folder list and the
  notebook is pushed onto it; its page lives in a `WebViewStore`, which
  keeps the `WKWebView` and its coordinator while the list shows, so going
  back doesn't reload the page and the list can run the page's commands.
- Room for code on the iPhone (ganymede#1241): the page posts
  `PageState.editingCell` while a cell's editor has the focus in edit mode.
  `PageModel` follows the keyboard's frame notifications and tells the page
  with the `on-screen-keyboard` command, which replaces the key row's own
  height test (the app's hidden bars would upset it). While both hold, the
  header strip and bottom bar are not drawn (`PhoneEditingChrome`) and
  `PageWebView` returns no `inputAccessoryView`, which WebKit's content view
  takes from its web view.
- Shared Mac config, background server and menu bar: `SharedConfig.swift`
  reads and patches `ganymede.toml` through `ganymede_config_read` /
  `ganymede_config_set` (#902) for settings shared with `ganymede serve`
  (MCP, `[tailscale] allow`, `[host] read`), never writing tokens to disk.
  `BackgroundServer.swift` registers an optional macOS LaunchAgent
  (`com.ganymede-server.Ganymede.server`) via `SMAppService` (#912), and
  when verified (`BackgroundServerRouting.swift`, `ThisMacVerifier`),
  local notebooks route through the background server while
  `KernelProviderClient.swift` registers the app's in-app kernels
  (`cdp-browser` and `python`, one provider socket per spec so each
  connection stamps its own kernelspec on `start` and isolates per-spec
  registration refusals) over its Unix provider socket (#951, #954, #292).
  `MenuBar.swift`, `MenuBarDiscovery.swift`, `MenuBarTree.swift`,
  `MenuBarAgent.swift`, `ServiceControl.swift`, `EmbeddedKernelBridge.swift`,
  and the standalone `GanymedeMenuBar` AppKit helper target (`Sources/MenuBar/`,
  embedded at `Contents/Helpers/GanymedeMenuBar.app` and managed via
  `com.ganymede-server.Ganymede.menubar.plist`) provide the persistent macOS
  menu bar with multi-server discovery, in-app kernel filtering, status-badge
  icon, Start/Restart/Stop Server via headless `Ganymede --service-control` in
  `main.swift`, Other Servers subtrees, an authenticated App Group Unix socket
  bridge for foreground embedded-server OS kernels (verified via `getpeereid` +
  `LOCAL_PEERTOKEN` + `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity`
  without exposing the embedded session token), and Settings › General sync
  (#933, #955, #1091, #1092, #1093).

- `WebView.swift` handles what a browser would: links to other hosts open
  in the default browser, downloads ask where to save (the share sheet on
  iOS). The page's Settings and Connect, and Customize… in its read-only
  Keyboard Shortcuts overlay, post a
  `settings` message naming a tab (`showAppSettings` in `native.ts`),
  and the app shows its own Settings there. The Shortcuts tab loads the
  page alone with `view=shortcuts` from the app's server, the notebook
  windows' origin, so a rebinding reaches them through local storage.

- `apps/apple/scripts/bootstrap.sh` builds the XCFramework from this
  repository's `crates/` (or from another checkout, or a release's
  download) and builds `apps/web/`'s `dist/` into `apps/apple/build/`,
  then generates the Xcode project. CI builds and tests both targets on
  macOS runners against this tree (`.github/workflows/apps.yml`).

Where kernels run:

| Run kernels on (Settings › Kernels) | Mac                                                     | iPad and iPhone |
| ----------------------------------- | ------------------------------------------------------- | --------------- |
| This device                         | Kernelspecs installed on the Mac                        | The app's own   |
| A remote with a server              | That server, through Ganymede's gateway (`gateway_url`) | Same            |

Both apps also run their own in-app kernels — TypeScript (`cdp-browser`,
whose cells reach the app's bridges such as ganymede-device's `device`,
#185) and Python (`python`, via Pyodide) — as kernels of their server: the
page opens with `?kernels=server` and sees one server with one list of
kernels, so the execute endpoint, kernel lifetime and the kernel list
cover the app's kernels as they do any other. Both run in a hidden web
view.

Settings keep a list of remotes (`Remote.swift`): each has a name, an
optional Jupyter or Ganymede server (its token in the keychain), and
optional SSH (host or ssh-config alias, user, port), for terminals. One
remote with a server can be chosen for kernels. The single kernel server
setting of earlier versions moves to the first remote on launch.

iOS does not let an app launch processes, so without a kernel server the
iPad's in-process Ganymede has only the app's own kernels. With a kernel
server set, Ganymede forwards kernel requests to it, and lists the app's
kernels after that server's. Notebooks stay on the device either way. On
the Mac, an app opened from the Finder takes `PATH` from the login shell
(`LoginShell.swift`) so kernelspecs that run `node`, `deno` or `python3`
start.

`AppKernels.swift` registers the app's kernelspecs — `cdp-browser`
("TypeScript (cdp-kernel, in app)") and `python` ("Python (Pyodide, in
app)") — with the embedded server through ganymede-ffi's
`ganymede_kernel_register` (Ganymede's
[in-app kernel design](https://github.com/tlockney/ganymede/blob/main/docs/in-app-kernel.md),
ganymede#266) each time the server starts (and with a verified Mac
background server over its kernel provider socket). The server then starts,
messages, interrupts (over the control channel), restarts and stops each
kernel like any other, through callbacks on its own threads; Swift takes
each to the main thread and on to one hidden web view for the whole app,
on `kernel.html` (`src/kernel-host.ts`), loaded from the server when the
first kernel starts.

`src/kernel-host.ts` serves both kernel kinds through one `HostKernel`
wrapper keyed by the `start` message's `name` (`cdp-browser` or `python`):
cdp-kernel's browser build for TypeScript, and `startPyodideHostKernel`
(`src/lib/pyodide-host.ts`) for Python. Both post what the kernel sends to
`webkit.messageHandlers.kernelHost`; Swift hands it to the server with
`ganymede_kernel_deliver`. Messages cross as Jupyter JSON strings, binary
buffers as base64 (`src/lib/kernel-relay.ts`); `pyodide-coincident.worker.ts`
and `src/lib/coincident-buffers.ts` preserve binary widget buffers across
`coincident`'s JSON-serialized worker RPC in both directions. Swift takes
only main-frame messages from the server's origin. A restart keeps the
kernel id, so each start gets a run number, which the page puts on
everything it sends: a late message from the run before is dropped.

The Apple apps merge `AppKernels.staticHeaders` into the embedded server's
`static_headers` (`Cross-Origin-Opener-Policy: same-origin` and
`Cross-Origin-Embedder-Policy: require-corp` on `/kernel.html`, and
`Cross-Origin-Embedder-Policy: require-corp` on `/assets/*`), so
`kernel.html` and its module Workers are cross-origin isolated while
`index.html` stays un-isolated for notebook outputs and iframes. Cross-origin
isolation gives Pyodide `SharedArrayBuffer` for in-place `SIGINT` interrupts
and lets `coincident` bridge `input()` and DriveFS (`open()`) directly to
`kernel.html` without a service worker. For `python` starts, `AppKernels`
computes the notebook folder's contents-API path (`location`, respecting
`MountTable` on iOS and the embedded server's root on macOS), passes the
native **Install Python packages from the internet** setting
(`PyodideSettings.swift`, also observed live by `WebView.swift` so open
pages' `window.ganymedePyodideInstallPackages` stays in sync), and passes
the embedded server's `baseUrl` and `token` only when `location` resolves
to a non-empty folder. `makeHostContentsManager` builds a confined
`ContentsManager` with `Authorization: token …`, `credentials: 'omit'`, a
chrooted `wrapDriveContents` proxy, and a URL-checking `fetch` wrapper so
`/drive` never exposes macOS's `/` root, traversal segments can never reach
other `/api/*` endpoints, and WebKit never stores the server's `Set-Cookie`
login cookie in `kernel.html`'s data store (#557).

Since #557 the kernel web view has its own data store, so the notebook
page's service worker never controls `kernel.html`. The page and its
files come from the app's own server, which serves the release the app
was built with, through the web view's HTTP cache like any page.

The kernels belong to the server, not to a window: a window's reload
leaves them running, and the hidden web view lives inside whichever
notebook page is in a window, since WebKit suspends one in none. When
the kernel page's process ends (iOS ends it under memory pressure, #293),
Swift reports each kernel `lost` and the server starts it again without
counting a crash; a kernel that ends on its own counts as one. The
server's shutdown asks each kernel to shut down, then stops it, so quit
stops the server off the main thread, which answers for the app's kernel.

Native bridges for cells, such as
the device package's ([`packages/device`](../packages/device/)) `device`
handler, belong on the kernel web view only, so nothing a notebook page
renders can call them (#99). When the kernel page sees a `device` handler,
it starts each kernel with the device package's preload (which installs
`globalThis.device` in the cells' Worker), its `webkitHost()` and
`capabilities: { device: true }`. `AppKernels` registers the device package's
Swift `DeviceBridge` on that web view, so cells in the app get `device`
([Device API](device.md) lists its methods and is the user's guide), and
learns each kernel's notebook from the server's start (`JPY_SESSION_NAME`)
for the permission ledger. Each window's `KernelHost.swift` keeps what is
the page's: renames and a notebook's declared capabilities, for the
ledger (`kernelRelay`), and the remote `device` subset for server kernels'
comm.

The in-app TypeScript kernel stays on WebKit's Worker (the ganymede#646
engine decision, 2026-11-20); the apps link no V8. Experimental headless
runners (Share Sheet, Shortcuts' Run Script on Device, and Widgets) use
JavaScriptCore (`apps/apple/Sources/Ganymede/Runner/`).

`Terminal/` holds the built-in terminal's pieces (#117): `TerminalSurface`,
a SwiftUI view over [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)'s
`TerminalView`, and `TerminalTransport`, which each source of a shell
implements. On the Mac, terminals live in the notebook window's bottom
panel (#248): `PanelController` holds the window's terminals, its
selection, whether the panel shows and its height, and `BottomPanel` draws
a `TerminalWindow` per terminal as a tab. Hidden terminals stay in the
view tree, so their sessions keep running; only the one on show has the
keyboard. File > New Terminal adds one to the panel, and File > New
Terminal Tab opens one as a tab of the window (#247). A
`JupyterTerminalTransport` creates a terminal through `/api/terminals` on
the app's own server, or on a remote's server, and speaks terminado's
websocket protocol to it. Closing the terminal's tab deletes it. For a
remote with SSH, `ProcessTerminalTransport` runs `/usr/bin/ssh` in a
pseudo-terminal the app spawns (SwiftTerm's `LocalProcess`), so OpenSSH
does everything it does in Terminal.app: ssh-config aliases, the agent,
ProxyJump, and asking to trust a new host key. iOS can't run a process,
so there `SSHTerminalTransport` speaks SSH in the app with Apple's
[swift-nio-ssh](https://github.com/apple/swift-nio-ssh): a pseudo-terminal
and shell on one session channel, signed in with the app's ed25519 key
(`SSHKey.swift`, in the keychain), and host keys trusted on first use per
remote (`HostKeyStore`). On iPad, terminals open in a bottom panel under the
notebook (`IPadPanel.swift`, using the same `PanelController`); SwiftTerm's
key row gives Esc, Ctrl, Tab and arrows on the software keyboard.

`Editor/` is the text editor (#122). In the apps the page registers no
editor of its own: its sidebar enables files that aren't notebooks when
the app has an `openFile` message handler and the page uses the app's own
server or its mount of a connected machine (#855), and posts the file's
path there. The app opens an
`EditorWindow`: a tab on the Mac and iPad, a full-screen cover on iPhone. `EditorDocument` reads and saves the file with
`TextFileClient`, through `/api/contents` with `format=text`, and polls
its `last_modified` every few seconds: a change on disk reloads the file,
or, with unsaved edits, shows a bar to keep either version. A save sends
`last_modified`, which Ganymede checks (409 on a conflict), and checks it
first itself, since `jupyter_server` doesn't. The text view is the
system's (`CodeTextView`, TextKit 1), so find, undo, input methods,
dictation and accessibility come with it. [Neon](https://github.com/ChimeHQ/Neon)
highlights it with tree-sitter grammars (`Highlighting`), coloring capture
names with system colors that follow light and dark. `CodeEditing` is
the typing help, as plain functions on the text that both platforms'
delegates call: Return keeps the indent and adds a level after an opener,
brackets and quotes pair, and backspace deletes an empty pair. The indent
is the file's own (tabs, or 2 or 4 spaces), else the language's.
`LineNumbers` draws the line numbers: an `NSRulerView` on the Mac, a
gutter inside the text view on iOS.

## Tests

Unit tests (Vitest, jsdom) sit next to the code as `*.test.ts(x)`, and
`packages/device` has its own TypeScript unit/browser tests and Swift
`DeviceBridge` tests (`swift test`), and `packages/jupyterlab-device`,
the JupyterLab extension for `device` (#1221), has unit tests and
Playwright tests of JupyterLab in Chromium and WebKit. The Playwright
suite in `e2e/` runs the built app against a real `ganymede serve` with
cdp-kernel's `cdp-node` kernelspec, and no Python: `npm run e2e` runs
Chromium in PR CI (against `npm run build:e2e`, the app plus test hooks
that production builds lack, #1174), and `npm run e2e:webkit` runs
desktop WebKit plus iPad and iPhone viewports
(`.github/workflows/web-e2e-webkit.yml`, #918). Swift unit tests live in
`apps/apple/Tests/GanymedeTests/`, and native XCUITest suites
(`GanymedeUITests` on macOS, `GanymedeUITests-iOS` on iPad and iPhone
Simulators) plus automated dark/light Fremont Bridge screenshot capture
live in `apps/apple/Tests/GanymedeUITests/` (`.github/workflows/apple-ui-tests.yml`,
#919). See [CONTRIBUTING.md](../CONTRIBUTING.md) and
[apple/README.md](../../apple/README.md#build) for the commands.
