# Ganymede's app

[ganymede-ui](https://github.com/tlockney/ganymede-ui) is Ganymede's own
notebook app: JupyterLab's notebook in a smaller, Mac-style window. It is
a client of the same API as JupyterLab and VS Code, so it runs against
Ganymede, against `jupyter_server`, or with no server at all. It is early
software; its [issues](https://github.com/tlockney/ganymede-ui/issues)
list what doesn't work yet.

There are three ways to run it, and they differ in where notebooks live
and where kernels run:

![Where each piece runs in four setups: on a workstation, the frontend, ganymede serve and each kernel are separate processes; in the Mac app, ganymede-ui and Ganymede run inside the app and kernels are the Mac's processes; in the iPad app everything runs inside the app, including the kernel; in a browser with no server, the UI, kernels and IndexedDB storage all stay in one tab.](images/architecture/where-kernels-run.svg)

| | Notebooks | Kernels |
| --- | --- | --- |
| [`ganymede ui`](#in-a-browser-from-ganymede) | The folder you serve | Your installed kernelspecs |
| [Mac app](#the-mac-ipad-and-iphone-app) | A folder you pick | The Mac's kernelspecs and cdp-kernel in the app, or a kernel server |
| [iPad and iPhone app](#the-mac-ipad-and-iphone-app) | The app's Documents, or a folder you pick | cdp-kernel in the app, or a kernel server |
| [This browser](#with-no-server) | The browser's storage | cdp-kernel or JavaScript, in the page |

> [!NOTE]
> **Unreleased in ganymede-ui.** A build of ganymede-ui's `main` adds a
> Pyodide Python kernel to the Mac, iPad and iPhone, and This browser
> rows (ganymede-ui#292), not in its latest release.

## In a browser, from Ganymede

```sh
ganymede ui install            # once: the default release, from GitHub
ganymede ui                    # serves it at / and opens it in the browser
ganymede ui list               # installed versions; --json too
ganymede ui remove 0.1.0
ganymede ui install --version 0.1.0   # an older release
```

`ganymede ui` is `ganymede lab` for this app: `serve` with the newest
installed version as `--static-dir`, the same flags and port fallback,
and the URL of `/` printed and opened. The token in the URL becomes a
login cookie, and the app connects on it.

`ganymede ui install` downloads `ganymede-ui-X.Y.Z.zip` from the release
on GitHub and checks its SHA-256: pinned in the binary for the default
version, otherwise the line in that release's `SHA256SUMS`. It unpacks to
`ui/<version>/` under Ganymede's data directory (`ganymede info` shows
it), within the same size limits as JupyterLab. `GANYMEDE_UI_URL` points
at a mirror laid out as `<url>/v<version>/<file>`.

## The Mac, iPad and iPhone app

The app runs Ganymede inside its own process and shows ganymede-ui in a
web view, so there is nothing else to install or start. It is built from
ganymede-ui's [`apple/`](https://github.com/tlockney/ganymede-ui/tree/main/apple)
folder and isn't in the App Store:

- **Mac** (macOS 26 or later, Apple silicon). Each
  [ganymede-ui release](https://github.com/tlockney/ganymede-ui/releases/latest)
  attaches `Ganymede-macOS-<version>.zip`, an app signed with a
  Developer ID and notarized. Unzip it and move `Ganymede.app` to
  Applications. The app checks GitHub for updates every hour; Settings ›
  General › Updates switches **Release channel** between **Releases**
  (default) and **Bleeding edge** (the latest build of `main`).
- **iPad and iPhone** (iPadOS and iOS 26 or later). Each release goes to
  TestFlight for a small group of internal testers; it isn't open to
  others yet. Otherwise build it from source with Xcode; the
  [`apple/` README](https://github.com/tlockney/ganymede-ui/tree/main/apple#build)
  has the steps.

![The Ganymede Mac app in light mode: a warm cream sidebar with Files, Find, Running, Recents, and Journals tabs, a toolbar with the notebook title, TypeScript kernel button, Notebook and Journal switch, and orange Run capsule, a custom tab strip, a bottom status bar, and the Fremont Bridge bike-commute journal open.](images/apps/mac-light.png)

On the Mac, File › Open Folder… (⇧⌘O) picks the notebook folder, and
kernels are the kernelspecs installed on the Mac, as with `ganymede
serve`. The app takes `PATH` from your login shell, so kernels that run
`node`, `deno` or `python3` start. By default the app runs its own
embedded server and quitting shuts every kernel down.

The Mac window uses Ganymede's navy, cream and orange palette across its
native chrome:

- **Custom tabs.** Notebooks, DuckDB consoles, text files, connected
  machines and standalone terminals open in a custom tab strip directly
  below the toolbar — language badges and kernel dots on notebook tabs,
  outlined capsules for machines, and dark monospace chips for terminals —
  with drag-to-reorder, detach/dock across windows, `⌘1`–`⌘9`, `⌃Tab` /
  `⌃⇧Tab`, and `⇧⌘\` (**Show All Tabs**).
- **Glass sidebar with unified Find.** A collapsible floating sidebar
  (warm cream in light mode, navy in dark mode) carries the Ganymede mark,
  one capsule tab bar (**Files**, **Find**, **Running**, **Recents**, and
  **Journals**), and a project folder footer. **Find** (`⌥⌘2` / `⌥⌘4` /
  `⇧⌘F`) shows the open notebook's outline when its field is empty and
  searches open notebook cells plus folder files and notebook contents
  when you type.
- **Toolbar and status bar.** The toolbar pairs the notebook's display
  title (`metadata.title`, first level-1 heading, or file name without a
  leading date) with one kernel status button (`Language · Place · State`),
  a **Notebook | Journal** switch, a filled orange **Run** capsule (Run,
  Run menu, Interrupt), and Share / ⋯ / Inspector controls. A slim bottom
  status bar (`⌘/`, View › Show Status Bar) shows save state (`Saved on
  This Mac`, `Edited`, or `Locked: changed on disk`), the kernel's
  package/version, and its memory usage.

### Background server and shared settings

On the Mac, Settings › General › **Keep Ganymede running in the
background** registers a macOS LaunchAgent
(`com.ganymede-server.Ganymede.server`) that runs the app's bundled
`ganymede serve` (`--own-server --port 0 --path-from-login-shell
--log-file ~/Library/Logs/Ganymede/server.log`) in the background. When
enabled and verified, local notebooks, rooms, kernels and Tailnet sharing
run through the background server and keep running across app quits, while
the app registers its in-app TypeScript kernel over the server's Unix
provider socket (`[kernel_providers]`). A menu bar item reports
embedded/background server status, MCP and Tailnet status, active kernels
(with Interrupt, Restart and Shut Down), and recent executions.

> [!NOTE]
> **Unreleased in ganymede-ui.** In a build of ganymede-ui's `main`, the
> background server LaunchAgent passes `--role background`, and the menu
> bar item is a persistent standalone helper (`GanymedeMenuBar.app`,
> `com.ganymede-server.Ganymede.menubar` LaunchAgent, enabled by default
> and toggled in Settings › General › **Show Ganymede in the menu bar**)
> that stays running after you quit Ganymede. It focuses on the background
> server (with Start, Restart and Stop Server controls, confirmation before
> stopping or restarting with running kernels, and live MCP/Tailnet status
> from `GET /api/status`), lists other discovered local Ganymede servers
> under **Other Servers** (including **Ganymede App (Embedded)** over a
> same-team code-signature-verified App Group Unix socket bridge on signed
> builds when the app's embedded server hosts OS kernels), excludes in-app
> WebView kernels, and offers **Quit Menu Bar**. Not in its latest release.
>
> A build of ganymede-ui's `main` also registers its in-app Python kernel
> (Pyodide, `python`) over its own provider socket (ganymede-ui#292), not
> in the apps' latest release.

Settings the Mac app shares with `ganymede serve` — MCP (`mcp_*`),
Tailnet (`[tailscale] allow`), and host read defaults (`[host] read`,
under Settings › General › Spotlight) — are kept directly in
`ganymede.toml` (migrated once from `UserDefaults`), while secrets
(`token` and `mcp_token`) stay out of the file.

### iPad and iPhone

On the iPad and iPhone, notebooks live in the app's Documents folder (On
My iPad / On My iPhone in the Files app) or a folder you pick, such as one
in iCloud Drive or SMB. iOS doesn't let an app start kernel processes, so
the app runs cdp-kernel's TypeScript kernel itself. All three Apple apps
run it in a hidden web view as a kernel of the app's server
([In-app kernel](in-app-kernel.md)): it is in the server's kernel list and
outlives a window's reload.

- **iPad:** a collapsible cream/navy glass sidebar with the Ganymede mark,
  six navigator tabs (Files, Search, Running, Outline, Recents and
  Journals), and a pinned **In This Journal** / **In This Notebook**
  outline card at the bottom; a compact touch tab strip above the page
  (folding overflow tabs into `+N tabs ⌄` in narrow Split View); and a
  toolbar with the display title, kernel chip, **Notebook | Journal**
  switch, and orange **Run** capsule.
- **iPhone:** a single-column folder list with Places and Running; a
  notebook header over a gradient strip holding the compact kernel chip
  and **Notebook | Journal** switch; a floating glass bottom bar with an
  Outline button, `< n / N >` cell stepper, inline Interrupt and orange
  **Run** pill (switching to a compact section bar in Journal mode); and
  an Outline sheet with **Run all ▾**, progress summary, section status
  dots and `+ Code` / `+ Text` buttons.

> [!NOTE]
> **Unreleased in ganymede-ui.** A build of ganymede-ui's `main` adds an
> in-app Python kernel (Pyodide, `python`) beside the TypeScript one on
> the Mac, iPad and iPhone (ganymede-ui#292), and on the iPad merges the
> sidebar's Search and Outline tabs into one Find tab (Files, Find,
> Running, Recents, Journals) without the pinned outline card
> (ganymede-ui#1073). It also adds a Reference tab after Journals to
> the iPad and Mac sidebars (the Mac sidebar list above and its
> screenshot's alt text still name five tabs), an index of the bundled
> cell API reference whose pages open in a main-view tab, and a Help ›
> API Reference row on the iPhone's first screen that opens the same
> pages (ganymede-ui#1160).
> None of these is in the apps' latest release.

CSV, TSV, JSON and Parquet files open read-only in a data view across Mac,
iPad, iPhone and the browser, and **New Notebook from File** plus
`jupyter.sql` / DuckDB console queries over local files relative to the
notebook's folder work on the in-app and browser kernels too (up to the
data view's memory caps: 8 MB for CSV/TSV, 16 MB for JSON, 64 MB for
Parquet; larger files need a server kernel).

TypeScript cells in the app's own kernel, on the Mac, iPad or iPhone,
get a `device` global for native features such as the clipboard; see
[Device API](ganymede-ui/device.md). The device API is macOS and iOS
only: no other platform has an app to answer it. In a browser, the
notebook page answers a few methods that need no permission; see
[In a browser](ganymede-ui/device.md#in-a-browser).

### Kernels on another machine

All three apps can run kernels on another Jupyter or Ganymede server
instead: Settings › Kernels or Settings › Remotes (⌘,) on the Mac,
Settings › Remotes on the iPad and iPhone, or the toolbar's kernel button
on any platform. Enter the server's URL and token (or leave the token
empty on a tailnet server that authenticates by Tailscale login).
Notebooks stay on the device; only kernels run there, through Ganymede's
[gateway](reference.md#gateway). To serve kernels from a Mac on your
network, see [Security](security.md) for reaching it safely;
`ganymede serve --ip 0.0.0.0` alone sends the token in clear.

A connected machine goes further: another computer running
`ganymede serve` opens in its own native tab or scene, with its files,
terminals, text editor, journals and live notebooks on its kernels. Each
remote in Settings › Remotes with a server URL is a machine and can set an
optional **Start folder** relative to the server's root so its Files tab
opens straight there on Mac, iPad and iPhone (while still letting you step
up to `/`). The sidebar's place switcher (Places on the iPhone) opens it.
The server's side is [`/machines/{id}/`](embedding.md#connected-machines);
the [apps guide](https://github.com/tlockney/ganymede-ui/blob/main/docs/apps.md#connected-machines)
has the details. It needs the apps 0.14.0 or later, and the other
computer's Ganymede 0.14.0 or later for its journals.

## With no server

In the connect sheet, **This browser** keeps notebooks in the browser's
storage (IndexedDB) and runs kernels in Workers in the page: cdp-kernel's
TypeScript kernel, or JupyterLite's JavaScript kernel. Nothing is sent
anywhere. **Ganymede server** with **Run kernels in this page** keeps
notebooks on the server and still runs kernels in the page (including
local data-file loading in `jupyter.sql` up to the data view's memory
caps). The apps don't use it: they run their kernel as a kernel of their
server. Unsaved edits are also snapshotted locally in IndexedDB so a tab
or web-view reload can offer recovery if a save failed.

> [!NOTE]
> **Unreleased in ganymede-ui.** A build of ganymede-ui's `main` adds
> JupyterLite's Pyodide Python kernel to the kernels that run in the
> page, and the apps run two kernels of their own, TypeScript and Python
> (ganymede-ui#292), not in ganymede-ui's latest release.

A first open in the browser starts on **Try a Notebook** (a sample in this
browser), **Open a Notebook…** and **Connect to a Server…**, which opens
the connect sheet.

## Using it

- **Toolbar and cells.** Code cells render as cards with a margin Run
  button and execution count, a recessed output well, and quiet selection
  styling. The browser's toolbar has the display title and kernel status
  button, a **Notebook | Journal** switch, an orange **Run Cell** pill
  with a run menu (Run All, Run with Parameters…, Clear All Outputs,
  Restart Kernel, Restart & Run All), Interrupt, Trust Notebook and
  Notebook Access when they apply, Share (download, export, publish) and a
  ⋯ menu. The Mac, iPad and iPhone apps have their own native toolbars and
  sidebars: ganymede-ui's
  [apps guide](https://github.com/tlockney/ganymede-ui/blob/main/docs/apps.md)
  lists them.

- **Shortcuts.** JupyterLab's defaults. Press H in command mode, or Help ›
  Keyboard Shortcuts on the Mac, for the list; bindings can be changed
  there and are kept in the browser.

  > [!NOTE]
  > **Unreleased in ganymede-ui.** Available only from a build of
  > ganymede-ui's `main`, not in its latest release: ⌥⌘/ (Ctrl+Alt+/ on
  > Windows and Linux), ? or H in command mode, Help › Keyboard Shortcuts,
  > the toolbar's ⋯ menu or the command palette opens a read-only list;
  > its Customize… button opens Settings › Shortcuts in the Mac, iPad and
  > iPhone apps, or the shortcuts sheet in a browser, where bindings change.

- **Trust.** Outputs of a notebook you didn't run are sanitized until you
  trust it, as in JupyterLab; on Ganymede, trusting signs the file. The
  browser-only mode keeps no signatures.

How the app is built is on ganymede-ui's
[architecture](ganymede-ui/architecture.md) page.
