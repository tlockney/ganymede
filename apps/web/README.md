# ganymede-ui

A standalone notebook app for [Ganymede](https://github.com/tlockney/ganymede),
built on JupyterLab's notebook packages used directly as libraries, with Vite, styled to look like a macOS app, and
installable as a PWA. Kernels run either on a Ganymede server or in the
browser.

**Status:** working prototype. Runs notebooks against `ganymede serve` and
against in-browser kernels in Web Workers: cdp-kernel's TypeScript kernel,
JupyterLite's JavaScript kernel, and Python via Pyodide. Started in
[tlockney/research](https://github.com/tlockney/research) and moved here with
its history.

[![Apps CI](https://github.com/tlockney/ganymede/actions/workflows/apps.yml/badge.svg)](https://github.com/tlockney/ganymede/actions/workflows/apps.yml)

| Light                                                                                                                                                                                                                                          | Dark                                                                        |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| ![A TypeScript notebook on ganymede serve, light: console output, an array result, Markdown with math, HTML output, and a TypeError with its stack trace. The sidebar lists notebooks and the running kernel.](screenshots/notebook-light.png) | ![The same notebook in the dark appearance.](screenshots/notebook-dark.png) |

_A notebook on `ganymede serve` running cdp-kernel's TypeScript kernel: stream, result, Markdown and math, HTML, and an error, saved._

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/browser-kernel-dark.png">
  <img alt="The app connected to &quot;This browser&quot; with no server: a new notebook whose TypeScript cells ran in the page, the second showing typeof document is undefined and the global scope is DedicatedWorkerGlobalScope." src="screenshots/browser-kernel-light.png">
</picture>

_No server required: notebooks in the browser's storage, and the TypeScript kernel running in a Web Worker in the page._

## Where notebooks and kernels live

![Three backends: a Ganymede server with notebooks on disk and kernels as processes; Ganymede with kernels in the page; and this browser, with notebooks in IndexedDB and kernels in Web Workers.](docs/images/backends.svg)

| Mode                      | Notebooks                         | Kernels                                                                                               |
| ------------------------- | --------------------------------- | ----------------------------------------------------------------------------------------------------- |
| Ganymede server           | Files in the folder it serves     | Any kernelspec installed on the server: TypeScript via cdp-kernel, Python via ipykernel, R, and so on |
| Ganymede, kernels in page | Files in the folder it serves     | The three in-browser kernels below                                                                    |
| This browser (no server)  | The browser's storage (IndexedDB) | cdp-kernel's TypeScript (the default), JupyterLite's JavaScript, and Python (Pyodide), in Web Workers |

Python in the browser runs on Pyodide (`@jupyterlite/pyodide-kernel`), served
from the app's own build with `numpy`, `pandas`, `matplotlib`, and `ipywidgets`
bundled, so starting it makes no requests to jsDelivr or PyPI.
[docs/python.md](docs/python.md) covers installing other packages, the
setting that turns installs off, magic commands, files, interrupt (which
needs cross-origin isolation) and limits.

Compared with JupyterLab, the web app is the notebook alone (a file list, the running
kernels, no terminals, consoles or extensions; the Mac, iPad and iPhone apps
add terminals and a text editor); compared with JupyterLite, it also runs
against a real server.

## Download the Mac app

- [Latest release](https://github.com/tlockney/ganymede/releases/latest):
  download `Ganymede-macOS-<version>.zip` from the release's assets.
- [Latest build of `main`](https://github.com/tlockney/ganymede/releases/download/main-build/Ganymede-macOS.zip):
  a direct download from the
  [`main-build`](https://github.com/tlockney/ganymede/releases/tag/main-build)
  prerelease, rebuilt on each push to `main` that changes the app.

Both are signed and notarized apps that run the Ganymede server in their
own process and can be the default app for `.ipynb` files. The app
checks for new releases and installs them over itself, asking first
([Updates](docs/apps-mac.md#updates)); a main build has the same bundle ID,
so it replaces an installed release ([apple/README.md](../apple/README.md#download)).
The iPad and iPhone app is on TestFlight for internal testers.
[docs/apps.md](docs/apps.md) is the apps' user guide;
[apple/README.md](../apple/README.md) has how to build them.

A notebook's window shows its title in the toolbar, with the kernel's
button beside it: "Python · This Mac · Idle" — the notebook's language,
where its kernel runs and what it is doing, behind a solid blue dot while
the kernel waits and a small spinner while it works. Click it to change
or restart the kernel. Under the title it says "Edited" with
unsaved changes, "Saving" while a save is in flight, "Offline edits"
while disconnected with unsaved or local-recovery edits, "Save
unconfirmed" when a save timed out or dropped before confirmation, "Save
needs attention" when a room save failed or has a recovery copy,
"Read-only" when another server owns the notebook, or "Locked: changed on
disk" while the file changed under you; a saved file adds nothing there.

## Run

You need Node.js 22.12 or later (CI uses 24). The server modes need
[Ganymede](https://ganymede-server.com/docs/install) 0.3.0 or later and a
kernel on it, such as cdp-kernel's TypeScript kernel, which Ganymede's
install script sets up.

```sh
ganymede serve --port 8888 --token test     # in a folder of notebooks
npm install
npm run dev                                 # http://localhost:5173/?token=test
```

The dev server proxies `/api` to `GANYMEDE_URL` (default
`http://127.0.0.1:8888`), so the page and the server share an origin. A token
in the page URL connects at once; otherwise the page shows a start screen
(see [First open](#first-open-in-the-browser)), and **Connect to a Server…**
opens the sheet that asks where kernels run. "This browser" needs no server
at all. `npm run build && npm run preview`
(same proxy, port 4173) runs the production build, with offline use and
Workbox's service worker.

To use the app for real, have Ganymede serve the built app
(`ganymede serve --static-dir dist`, or a release), or host it anywhere
and connect it to a server with `--allow-origin`.
[docs/deploying.md](docs/deploying.md) has both setups step by step.

[`apple/`](../apple/README.md) builds a Mac and an iPad/iPhone app that run
Ganymede in their own process and show this app in a web view. On the
iPad and iPhone, TypeScript cells get a `device` global for native
features such as the clipboard; [docs/device.md](docs/device.md) lists them.

## Using it

### First open in the browser

With no saved connection, no token in the URL and no login on the page's own
server, the page shows three actions, and no sheet:

- **Try a Notebook** runs the sample in this browser: a short TypeScript tour
  whose first cell is one line of code, run with Shift-Enter or the ▶ button
  in the toolbar. No server and no network are needed.
- **Open a Notebook…** picks a `.ipynb` file from the device and opens it in
  this browser. A file that isn't a notebook is refused, with the reason, and
  nothing is connected.
- **Connect to a Server…** opens the sheet that asks where kernels run, with
  the server's URL, token and placement.

Work in the browser is stored in the browser, not on the device's disk: a
note above the notebook says "Saved in this browser. Download a copy to keep
it elsewhere." and offers **Download a Copy**. **Dismiss** hides it for this
origin (`ganymede-ui:storage-notice` in local storage). A reload comes back
to the same notebook in this browser. The Apple apps always open on a
connection, so they never show the start screen.

### The first-run welcome

Once connected, the empty window says where notebooks live and where
kernels run, with buttons to show the folder and to change where kernels
run, and offers a sample notebook: a short TypeScript tour with
Markdown, a table and a plot, copied into the folder the sidebar shows
(as `Ganymede Tour.ipynb`, numbered if one is there already). "Don’t
Show Again" hides it in this browser (`ganymede-ui:onboarding` in local
storage).

### Example notebooks

**Open Example Notebooks**, under New Notebook in the empty window and in
the command palette (and in the apps' File menu), copies a set of
TypeScript notebooks into a new `Examples` folder in the folder the
sidebar shows, and opens the first. On iPhone and iPad the app's own
folder gets a copy on first launch (or the first after updating), so they
show without this step. They run on the TypeScript kernel and
were saved with their outputs, marked trusted:

| Notebook               | What it shows                                                        |
| :--------------------- | :------------------------------------------------------------------- |
| 01 Start Here          | Cells, state, and every kind of output                               |
| 02 Web APIs            | `fetch` from public APIs, tables, progress that updates in place     |
| 03 Charts and Diagrams | `jupyter.chart` with Vega-Lite and Observable Plot, d3, Graphviz     |
| 04 DuckDB              | `jupyter.sql` over CSV and Parquet by URL, results as tables, charts |
| 05 Generative Art      | Seeded randomness, `OffscreenCanvas` and SVG, animation              |
| 06 Widgets             | `jupyter.widget` (anywidget): controls that talk to the kernel       |
| 07 UI Frameworks       | React, Preact and Lit components as output                           |
| 08 Device              | The `device` API, each call checked with `device.has`                |

They load packages from esm.sh and data from public sites, so they need
a network connection. [examples/README.md](examples/README.md) says how
they are built.

Open a notebook from the sidebar, which also lists running kernels. The
toolbar runs cells (Run Cell, with Run All and restarts in its menu),
interrupts the kernel, shares (download, export, publish) and holds the
rest in its ⋯ menu; the status line under the title switches kernels.
Save with ⌘S. Keyboard shortcuts follow
JupyterLab's; press `H` in command mode for the
full list. Every shortcut can be rebound from its Customize… button, and
changes stay in this browser. [docs/shortcuts.md](docs/shortcuts.md) lists the defaults.

The title has a status line under it: where the notebook is saved, where
it runs, and the kernel, as in "Saved in this browser · Runs here ·
TypeScript". With a Ganymede server it reads "Saved on _host_ · Runs on
_host_" (a connected machine's name in place of the host; "Runs here"
when the kernels are in the page). It says "Edited" while there are
unsaved edits, "Saving" while a save is in flight, "Offline edits" while
disconnected with unsaved or local-recovery edits, "Save unconfirmed"
when a save timed out or dropped before confirmation (until a later save
confirms), "Save needs attention" when a room save failed or has a
recovery copy, and "Locked: changed on disk" when saving is locked, and
adds the kernel's state (Running, Starting, Restarting, Stopped) only
when it isn't idle. A kernel the file names that isn't installed reads
"_name_ (not installed) · Choose kernel". The line is a button: it opens
the file's path, the kernel's version and the kernel picker.

Run Cell (⇧↩) and Interrupt are always in view, whatever the width: Run
Cell has a ▾ button for Run All, Run with Parameters…, Clear All Outputs,
Restart Kernel and Restart & Run All, and Interrupt is lit only while the
kernel is busy. Their labels give way to icons in a narrow window. Trust
Notebook and Notebook Access show when they apply. Share has Download
Notebook, the export formats and Publish as Web Page…; "⋯" has View as
Journal, Variables, Insert Code Cell and Insert Text Cell, Cell Type, Save,
the Command Palette and Keyboard Shortcuts. Nothing moves with the width.

`⇧⌘P` (`Ctrl+Shift+P`), or Command Palette… in the toolbar's ⋯ menu, opens a command
palette: type to find any command, kernel or recent notebook, and press
`↩` to run it.

Show Variables in the toolbar's ⋯ menu shows what the cells defined, beside the
notebook: compact single-line rows with syntax-tinted values and container count
badges, read again after each run. Large collections page 50 items at a time
inline, and double-clicking (or using Focus) drills into a container with a
breadcrumb bar and pinned footer pager (`25`/`50`/`100` per page). A top filter
and sort toolbar narrows and orders root variables (with a sticky `ƒ` toggle
hiding top-level functions by default) or focused collections (kernel-side on
cdp-kernel and in-app Pyodide, or over the loaded page with a clear fallback
indicator on other kernels). On kernels that advertise read-only evaluation
(cdp-kernel's Node and Deno targets), a bottom expression bar inspects derived
expressions without mutating runtime state (with `↑`/`↓` history, V8 rewrite
hints when a side effect is blocked, and one-click pinning to a top **Pinned**
watch section that refreshes after cell runs). Clicking the `⤢` expand action on
any variable row, focused breadcrumb bar, or expression result opens a
modal viewer over the notebook (full-window on a phone) with adaptive
**Table** (sortable columns, or interactive DataResource grid for tables and
pandas DataFrames), **Tree**, and **Raw** (sandboxed rich HTML, sanitized
untrusted HTML, images, and wrapped JSON/text) views, wider `50`/`100`/`250`
paging, and internal drill-in breadcrumbs that return to the page, filter,
sort and scroll position you drilled in from. It works with kernels that speak the Jupyter debugger protocol or advertise
`variable_inspector` (cdp-kernel's Node, Deno, and `variable_inspector`-enabled
targets, ipykernel, and in-app Python via Pyodide); others say they can't list
variables.

The toolbar ends with **Expand all** and **Collapse all** buttons: Expand all
opens every expandable row shown and each pinned watch, three levels below the
shown rows and at most 100 containers per press (press again to continue), and
Collapse all closes them. Neither touches the expression result.

> [!NOTE]
> Memory needs a Ganymede with the metrics endpoint
> (tlockney/ganymede#361), which is 0.6.0 or later.

Each running kernel shows its memory beside its name, from the server's
jupyter-resource-usage endpoint, updated every few seconds while the
sidebar is open. A server without the endpoint, or a kernel running in
the page, shows none.

The search field at the top of the sidebar finds files by name in the
folder shown and its subfolders; tick "Search notebook contents" to also
search what the notebooks there say. It looks up to six folder levels
down and reads up to 200 notebooks, and says when it stopped early.
Above the folder, Recents lists the last eight notebooks you opened from
this browser, on each backend. The iPad and iPhone apps draw their own
sidebar, with the same search and Recents, though a folder in its results
doesn't open yet.

Below the folder, Outline lists the open notebook's Markdown headings,
indented by level; click one to select its cell and scroll to it. It
updates as you edit. The Mac and iPad apps show the same list in their
sidebar's Find tab, whose field shows the outline while it is empty and
otherwise searches the open notebook and the folder.

In a browser, the sidebar also has the offline API reference's contents:
an **API Reference** section under the file list (collapsed until you open
it; on a connected machine's sidebar it sits under the Files tab). It lists each
page with its headings and a filter that ignores case, accents, spaces and
dots, so `host notebooks` finds `host.notebooks.run`. Picking a page or a
heading shows the reference over the notebook, in one frame that the next
pick reuses; the notebook, its scroll and its kernel stay as they were,
and Close, Escape, a notebook button or command, or opening a file (even the
open one) goes back. Keys pressed in the frame, such as `⌘S`, reach the
page. Show API Reference in the
command palette opens it at the first page. Each example's Copy button
writes to the clipboard, and Insert into notebook adds the example as a
code cell below the active cell of the open TypeScript notebook, then shows
that notebook; it is dimmed with no such notebook open. The Mac and iPad
apps open the reference in a tab instead.

A notebook with unsaved edits saves itself every two minutes, when the
page is hidden, and when you open another file, and the browser asks before a tab with unsaved edits
closes. A failed save or kernel action shows its error above the notebook.
In a browser, switching where kernels run in the connect sheet saves the
open notebook first; if that save fails or the server doesn't answer, the
switch stops and asks: keep editing, download a copy, or switch without
saving.

Opening another notebook, creating a new notebook, opening examples, or
opening an in-page DuckDB console uses the same save-then-choice guard
in the browser: if saving fails or times out, Ganymede asks before
closing the open notebook. Unsaved edits are also snapshotted locally in
the page's IndexedDB (bounded to 10 MB per notebook and 50 MB total,
evicting the oldest entries first) while dirty and on failed saves,
offline edits, or page hide, and cleared automatically once a save
succeeds or edits are discarded. If persistence fails or a browser tab
or Apple app web view reloads after a content-process termination,
reopening the notebook shows a non-blocking **Local unsaved copy**
banner to inspect the diff, download, restore, or discard it.

### Live editing on a Ganymede server

On a Ganymede server, including the apps' own, an open notebook joins the
server's [document room](https://ganymede-server.com/docs/rooms) for it. Edits
another client makes show up as they happen: a Claude session journaling
with the Ganymede Journal plugin or `ganymede mcp`, nb-cli, or the same
notebook in another window or in JupyterLab with the collaboration
extensions. The server saves the file a second after the last edit, and
takes in changes other programs make to it, merging them cell by cell, so
the notebook never locks. ⌘S asks the server to save at once; if the file
changed at the same time and its version of a cell won, the save says so.
If the server deletes the file, the notebook says its edits are no longer
saved.

When a room save fails, the file cannot be written, or a merge conflict drops
a cell edit, Ganymede keeps a recovery copy on the server and shows **Save needs
attention**. Choose **Review Copy…** to inspect its diff against the notebook
(with conflicting cells named), download it, restore it over the file, or
discard it.

### When the file changes on disk

Elsewhere (the browser's own storage, or a server without rooms) the
open notebook checks its file every few seconds and when the window
comes back. If another writer changed it, the notebook locks: nothing
saves it, not autosave, ⌘S, or opening another file, and the title says
"Locked". The notice above the notebook offers **Reload**, which loads
the new version and keeps the kernel running (it asks first if you have
unsaved edits, which it drops), and **Unlock**, which lets your copy save
over the version that locked it. A newer change locks it again.

When you have no unsaved edits and no cell is running, nothing here can be
lost, so the notebook takes the new version in place instead of locking:
the kernel keeps running and the scroll position stays.

### Themes and appearance

Settings > Theme chooses between four curated themes — **Ganymede** (the
default), **Tahoe**, **Solarized**, and **Nord** — each with verified Light
and Dark variants, alongside an **Appearance** override (**System**,
**Light**, or **Dark**). Picking a theme or appearance previews live in the
page before you click **Save** (Cancel or Escape restores the previous
setting) and is stored in the browser (`localStorage`). In the Mac, iPad,
and iPhone apps, the theme and appearance live in Settings > Appearance and
drive both notebook pages and native app chrome.

### Code font

Settings > Code font picks the font of code cells, text outputs and code
in Markdown: the system's monospace font or one of the bundled fonts
(JetBrains Mono, Fira Code, Cascadia Code, Monaspace Neon, Argon, Xenon,
Radon and Krypton, Iosevka), all under the SIL Open Font License. Set the
size, turn ligatures off, and pick one of the font's styles: Standard, or
a few named sets of its alternates, such as JetBrains Mono's Slashed zero
or Iosevka's Menlo style. The preview shows the result before you save.
The page fetches only the font you pick.

Settings > Markdown font sets the font of text cells: System, Serif (the
font of pages from `ganymede nb publish`), or Monospace (the code font).

Both choices stay in this browser (`ganymede-ui:code-font` in local
storage); the Mac and iPad apps keep their own, in their Settings.

### Offline SQL

`jupyter.sql` in the browser's kernels, the DuckDB console and Parquet
files run on DuckDB, whose wasm and worker (36 MB) come from jsDelivr.
The page fetches them the first time one of these is used, a cell that
names `sql` included, and keeps them in the browser, so later kernels run
SQL offline. A visit that doesn't use DuckDB fetches nothing. A fetch that
fails, such as one made offline, is tried again on the next use. When the
browser has no room to keep them, the page doesn't try again until it
loads again, when the first SQL cell tries again; in a browser, Try Again
in Settings tries at once. Meanwhile SQL and the data views load DuckDB
from jsDelivr each time. The kernel that ran the first SQL loads DuckDB
from jsDelivr itself; kernels started after the files are kept use the
browser's copy.

In a browser, Settings > Offline SQL > Download DuckDB fetches them now,
with progress, and offers Try Again if the download fails. The Mac and
iPad apps have no such button: their kernels run in a page with its own
data store, which fetches DuckDB the first time a cell uses SQL there.

### Collapsing code

A code cell's chevron, between its Run button and the code (shown on hover
and on the active cell), collapses its code to the first line; the chevron
or that line expands it again. In command mode ⌘⌥[ and ⌘⌥] (Ctrl+Alt+[ and ]
elsewhere) collapse and expand the selected cells, and ⇧ with them does
every code cell; the command palette has all four, and on a phone the
cell's … menu has Collapse Code. A collapsed cell is saved that way in the
notebook (`metadata.jupyter.source_hidden`, as JupyterLab saves it).

### Cells on a phone

In a window narrower than 720px (not the Mac app) — a phone, iPad Split View, a narrow
browser window — the active cell has a short line above
it with its execution count (`In [3]`, or `Not run`), its type, and its …
menu, so code and output get the whole width: there is no prompt column.
The line also says **Queued**, **Running** or **Stopped** in words. On a
touch screen, those words stay in the cell as visually hidden text where
the window is too wide for the line; elsewhere the run status line and
the **Execution stopped** bar say the same. One **Add Cell Below**
button sits under the active cell, and **Add Cell at End** under the last
cell — the same button, named **Add Cell Below**, when the active cell is
the last. It adds a code cell; the … menu changes its type, moves it up
or down, and has **Wrap Code**. A wider window keeps the gutter buttons
and the + Code and + Text bar.

**Wrap Code** wraps long lines in every cell's editor instead of scrolling
them sideways. It is in the cell's … menu and the command palette, applies
to all cells, and is remembered in this browser's local storage. Code cells
longer than 20 lines also offer an **Expand source** button above the code
to edit in a full-window editor (also available for any code cell via
**Expand Source** in the cell's … menu and command palette).

### Reading outputs

An error output starts with **Execution failed** and its exception
summary (`ZeroDivisionError: division by zero`), above the traceback; a
cell stopped with Interrupt says **Execution stopped**. Text on stderr is
marked **Warning**. A stream longer than 20 lines is collapsed to its last
lines under a bar that says **Log, N lines**; **View full log** opens all
of it and **Show last lines** goes back. Tables with more than 15 rows or
that scroll past their box offer **Expand table** to inspect, sort, and page
through the table full-window. Charts (Vega and Vega-Lite outputs) offer
**Expand chart** to view them at the window's size.

A line under the outputs says `saved output`
until this page runs the cell, and otherwise says what they are and how long
the run took, as in "Text · Image · 1.2 s".

### Running cells and errors

Each code cell is a card, and its left margin has a round Run button and
the cell's execution count. While the cell runs the button counts the
seconds; a line under its outputs keeps the time afterwards. The cell's
toolbar moves, duplicates, and opens its ⋯ menu, which has Delete, Cell
Type and, for a cell with output, Collapse Output (and Show Output back).

The cell the kernel is running says so under its input, with how long it
has run and an Interrupt button; cells waiting behind it say they are
queued. When something goes wrong, the notice above the notebook says
what happened and offers the next step: Restart when the kernel died,
Retry when the server couldn't be reached or a save failed, and a kernel
picker when the notebook's kernel isn't installed here.

Some kernels can't stop a busy cell in place: cdp-kernel's browser
kernel (this browser, kernels in the page, and the apps' in-app kernel)
ends the cells' Worker instead, and a new one starts on the next cell
without the earlier cells' variables. Its Bun, workerd and celld runtimes
on a server do the same with their process. When the kernel says so, the
notice says **Kernel state was reset by the interrupt** and offers
**Restart & Run All**, which restarts the kernel and runs every cell
again; nothing runs until you press it. The journal view runs no cells,
so there the notice points to **Open as Notebook** instead. An interrupt that stops the cell in place keeps
the variables and shows no notice.

When a Ganymede server reports memory use and the kernel's last reading,
taken in the few seconds before it died, had the machine nearly out of
memory (under 5% available) or the kernel holding over 90% of it, the
notice says the kernel ran out of memory.

### Server update notice

In the web UI (such as `ganymede ui`), when the connected Ganymede server has
its opt-in update check enabled (`check_for_updates` or `--check-for-updates`)
and `GET /api/update` reports a newer `ganymede` release, a notice appears at
the bottom of the window naming the running and available versions and telling
you to run `ganymede update`. Dismissing it remembers that target version in
local storage (`ganymede-ui:update-notice`), so a later release surfaces again.
Servers without `/api/update` or with checks off show nothing, and the native
Apple apps (Mac, iPad and iPhone, including connected-machine windows) never
show it.

## Where your data lives

- **This browser:** notebooks are stored in the browser's IndexedDB for this
  origin, and kernels run in the page. Nothing is sent anywhere. Clearing
  the site's data deletes the notebooks.
- **Ganymede:** notebooks are files in the folder the server serves, and
  kernels run where the server runs them.
- **The connection:** the chosen backend and server URL are saved in the
  browser's local storage (`ganymede-ui:backend`) and used on the next
  visit. The token is kept in session storage (`ganymede-ui:token`), which
  ends with the tab, so a new tab or a restarted browser asks for it
  again. Script on the page's origin can still read it while the tab is
  open. A `?token=` in the page URL is removed from the address bar once
  read. Served by Ganymede, the app connects on the login cookie and saves
  no token.
- **Trust:** Ganymede signs a notebook you trust, as Jupyter does, so its
  outputs render when reopened. The browser backend keeps no signatures, so
  trust lasts while the notebook is open.
- **Recents:** the paths of the notebooks you opened last, for each
  backend, are kept in local storage (`ganymede-ui:recents`) until you
  clear them from the sidebar.
- **Update notice:** dismissing the web UI's server update notice stores the
  dismissed target version in local storage (`ganymede-ui:update-notice`) so
  that release stays hidden until a newer one is reported.

- **Local recovery copies:** while a notebook has unsaved edits, a local
  snapshot is kept in the page's IndexedDB (`ganymede-ui:local-recovery`,
  capped at 10 MB per notebook and 50 MB total across the origin,
  evicting the oldest copies first) and cleared automatically once a
  save succeeds or the edits are discarded.

- **Your name (Mac app):** the Mac app gives its own server your
  account's full name when it opens a notebook, so an agent working in
  the notebook is told who changed a cell; other clients with that
  notebook open there see it too. It goes to no other server, except a
  connected machine's notebooks while that machine's "Show my name"
  setting is on (the default).

Ganymede's [security page](https://ganymede-server.com/docs/security)
covers tokens, cookies and cross-origin access on the server side.

- **Agent keys:** the optional agent (Settings, off by default) keeps its
  provider, model and server URL in local storage (`ganymede-ui:agent`).
  An API key stays in session storage until the tab closes, or in local
  storage if you tick "Remember the key on this device". Either way,
  script on the page's origin can read it. In the Mac and iPad apps the
  key goes in the Keychain instead. Only pages from the app's server, in
  the window itself and not in output frames, can ask for it; an HTML
  file opened from the notebook folder doesn't count, since Ganymede
  sandboxes `/files`. The key is sent only to the provider you picked,
  straight from the page.

**Built-in Agent panel:** open **Show Agent** from the
toolbar's `⋯` menu or the command palette (`Show or Hide Agent`), or
switch to the **Agent** tab in the right inspector (browser, Mac and
iPad apps). The Pi Durable runtime and panel load strictly as lazy chunks only
after you turn the agent on in Settings and open it (excluded from the
main bundle and PWA precache while off). Tools include notebook reading
and proposed cell editing (inline **Accept / Reject** diff banners on
cells plus a subtle gutter mark on agent-edited cells), workspace file
listing/reading/writing (confined to the active workspace folder),
kernel code execution, batched existing-cell execution (updating cell
outputs and execution counts in place), and POSIX server shell
execution over `/api/terminals` (when connected to a server with
terminals). Approval defaults are configurable in Settings > Agent
(**Ask every time**, **Auto-run notebook**, or **Full auto (guarded)**)
and overridable per session from the Agent panel header; per-session
grants are scoped by tool class (`kernel`, `file_write`, `shell`), and
safety valves pause on untrusted notebooks, 3 consecutive failures, the
per-request auto-run limit (default 8), and a best-effort
destructive-command pattern check on `shell_run` (auto-run kernel code
and notebook cells are not parsed and can still modify or delete files
through kernel APIs). Read-only notebooks refuse mutations and
execution, and conversations persist per notebook in IndexedDB. For
notebooks on this device and this Mac, a conversation follows its notebook
through a rename or move made in the app, and a new notebook at the old
name starts empty. Trashing a notebook deletes its conversation: in the
app's own sidebar only for one on this device or this Mac, in the web
page's sidebar for one on any server. The app saves each rename, move and
trash made in the Mac sidebar until a page of that server has applied it,
so one made with no such page open is applied when the next one loads; for
a server of this Mac other than the app's own, only while its root folder
is the same. It saves at most 500. One moved by another program doesn't
bring its conversation along, unless it was open in a window at Quit and is
reopened at launch on the same server. A folder of a connected machine
renamed in the Mac sidebar isn't followed. Nor are these handled: the same
notebook open in two pages and renamed through one of them; two notebooks
that v0.23.0 gave one conversation, or one notebook with a conversation
under both the app's own server and the background server; and a saved
connection to a server of this Mac while the app can't verify it. A launch
where the app had to use another port applies the saved moves to that
port's data only, since its pages keep their data per port, and they aren't
applied again on the usual one. The app's own server and the background
server share one conversation for each file, but a saved move is applied
only by pages of the server whose sidebar made it. Until one loads, a page
of the other still finds the conversation at the old name, even for a new
notebook made there; a trash applied after that leaves the conversation, and
a rename leaves one started at the new name.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. That keeps a conversation through a rename or move
> made in the page, or in the iPad and iPhone sidebar for files on the
> device, but a new notebook at the old name, or at a trashed one's, gets
> the same conversation. There, trashing one leaves it stored, and one moved
> by another program starts empty even when reopened.

- **DuckDB:** once SQL, the DuckDB console, a Parquet file or Settings >
  Offline SQL has fetched it, DuckDB's wasm and worker stay in the
  browser's Cache Storage (`duckdb-wasm-<version>`) until you clear the
  site's data.

- **Error reports:** off by default. In a browser, Settings > "Send
  error reports" (kept in local storage, `ganymede-ui:crash-reports`); in
  the Mac and iPad apps, the app's own setting. When on, an unhandled
  error in the page's own code sends its type, message and stack, the
  release, and the browser and OS to Ganymede's Sentry. Breadcrumbs,
  URLs, host names, notebook content and errors from your own code (a
  notebook's JavaScript output) are left out in the page before anything
  is sent. Ganymede's [privacy page](https://ganymede-server.com/docs/privacy)
  has the rules for every part.

## Known gaps

It is a prototype. What it doesn't do yet, or does roughly:

- **Widgets run in the app's page.** Trusted HTML and JavaScript outputs
  render in sandboxed frames with no access to the app, and so do
  anywidget views (cdp-kernel's `jupyter.widget`), but ipywidgets'
  controls render in the page itself, where they could read the token
  from session storage while the tab is open. Relative
  links and images in trusted HTML outputs don't load, since the frame
  has no origin to resolve them against.
- **File operations** are in the sidebar (rename, duplicate, delete, new
  folder) and the toolbar's title (rename the open notebook). A notebook
  dragged in from Finder or Files is copied into the sidebar's folder,
  and opened when dropped on the notebook; other files can't be uploaded
  yet.

- **Widgets** render from saved widget state without a running kernel (a
  slider moves and `jslink` holds in the page), but updating kernel state or
  running widget callbacks needs a running kernel.
- **The iPad and iPhone app** is on TestFlight for internal testers
  only, not the App Store.

[Issues](https://github.com/tlockney/ganymede/issues) has the full list.

## How it fits together

In short below; [docs/architecture.md](docs/architecture.md) has the full
picture, and the Ganymede site shows it at
[ganymede-server.com/docs/ganymede-ui/architecture](https://ganymede-server.com/docs/ganymede-ui/architecture).

- **Backends** (`src/lib/backends.ts`). The UI only uses a
  `ServiceManager.IManager`. `ganymede` builds one over REST and websocket;
  `browser` builds JupyterLite's in-page server (`src/lib/lite.ts`,
  `@jupyterlite/services`) with three Web Worker kernels, storing notebooks in
  IndexedDB: cdp-kernel's TypeScript kernel (`src/lib/cdp-kernel.ts`, from
  `@tlockney/cdp-kernel/browser`), the default, JupyterLite's JavaScript
  kernel (`@jupyterlite/javascript-kernel`), and JupyterLite's Pyodide Python
  kernel (`src/lib/pyodide-kernel.ts`, from `@jupyterlite/pyodide-kernel`,
  served from `pyodide/`). A `ganymede` connection with
  `kernels: 'page'` (the sheet's "Run kernels in this page", or
  `?kernels=page` in the URL) keeps notebooks on
  the server and runs these kernels in the page.
- **Notebook** (`src/components/NotebookPane.tsx`). JupyterLab's
  `Notebook` widget with a `SessionContext`, which starts or rejoins the
  file's kernel. The pane tracks status, and loads and saves nbformat
  through the contents API. `src/lib/jupyterlab.ts` builds what
  JupyterLab's plugins would: editor, renderers, executor, shortcuts,
  and Tab completion and Shift+Tab tooltips from the kernel, find
  (⌘F), and the cell toolbar. Trust Notebook in the toolbar renders
  untrusted outputs and signs the file on Ganymede.
  ipywidgets run through JupyterLab's widget manager (`src/lib/widgets.ts`),
  which also draws anywidget views, such as cdp-kernel's `jupyter.widget`,
  each in a sandboxed frame (`src/lib/anywidget.ts`).

- **Shell** (`src/components/`, `src/styles/app.css`). Unified toolbar,
  translucent source-list sidebar, sheets, segmented controls, system fonts
  and the navy/cream/orange palette (`#2b3a67`, `#f4e9d8`, `#f9a03f`), light
  and dark from the system setting.
  `src/styles/jupyter.css` restyles JupyterLab through its CSS variables.
- **PWA** (`vite.config.ts`). Workbox precache, manifest with
  `window-controls-overlay`, Apple touch icon. `/api/` is never cached.
  The Workbox worker also carries JupyterLite's service-worker relay
  (`public/lite-service-worker.js`, `src/lib/lite-sw.ts`), which lets
  in-browser kernels read and write notebook files and ask for stdin
  synchronously; `npm run dev` registers the relay alone.

## Background

The app started on datalayer/jupyter-ui and moved to JupyterLab's packages
used directly, which cut the precached size from 8.3 MB to 5.5 MB; Ganymede
needed no changes to serve it. The [dev log](docs/notes.md) records each
step, what was checked, and what broke.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) has the commands (checks, tests,
end-to-end tests, releases) and how changes are made. Work is tracked in
[issues](https://github.com/tlockney/ganymede/issues).
