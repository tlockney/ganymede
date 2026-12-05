# The Mac, iPad and iPhone apps

Ganymede for Mac, iPad and iPhone runs the Ganymede server inside the app
and shows the notebook in a window of its own, with a native sidebar,
toolbar and menus. Notebooks stay on your device. This page is the user
guide; [apple/README.md](../apple/README.md) covers how the app is built.

## Install

- **Mac** (macOS 26 or later, Apple silicon): each
  [release](https://github.com/tlockney/ganymede-ui/releases) since 0.3.0
  attaches `Ganymede-macOS-<version>.zip`, an app signed with a
  Developer ID and notarized. Unzip it, move `Ganymede.app` to
  Applications, and open it.
- **iPad and iPhone** (iOS 26 or later): on TestFlight, for the team's
  internal testers only. Members of the internal testing group install it
  with the TestFlight app. A TestFlight build expires after 90 days; the
  next upload replaces it.

On first launch the app asks once whether to send crash reports
(see [Crash reports](#crash-reports)).

## Mac

### Opening notebooks

- Double-click an `.ipynb` file in the Finder (or Open With > Ganymede)
  to open it in a new tab; opening it again brings that tab to the front.
  File > Open… (⌘O) opens notebooks, File > Open Folder… (⇧⌘O) a folder,
  each in a new tab. A new window (⌥⌘N) shows the last folder opened, your
  home folder at first. File > Open Recent lists the notebooks opened
  lately.
- To open notebooks here by default, choose Ganymede > Make Default App
  for Notebooks, or in the Finder choose File > Get Info on a notebook,
  pick Ganymede under Open with, and click Change All.
- Notebooks get a Quick Look preview (select one in the Finder and press
  Space) and a Finder thumbnail of their first cells. The preview renders
  the notebook as the app does, read-only, with outputs untrusted, and
  without a server or kernel.

### Windows and tabs

- A notebook window behaves like a document window. Its title bar has the
  file's icon (drag it, or ⌘-click it for the folders above) and a dot
  while there are unsaved edits. File > Save (⌘S) saves. Closing the
  window or quitting with unsaved edits asks Save, Don't Save or Cancel.
- Notebooks, DuckDB consoles, text files, connected machines and standalone
  terminals open as tabs in the window's custom tab strip directly below the
  toolbar. Each kind keeps its own silhouette — document tabs with language
  badges and live kernel status marks on the left, outlined connected-machine
  capsules and dark monospace terminal chips on the right — with the active
  tab joined to the page below. Dragging the empty trough space after `+`
  moves the window.
- Drag a tab horizontally to reorder it without reloading its page or ending
  its shell, drag it out of the strip to detach it into a new window near the
  drop point, or drag it onto another window's strip to dock it there
  (closing an emptied source window cleanly). Live web views, unsaved edits
  and running terminals move across windows intact.
- **Window** menu commands and shortcuts cover multi-tab navigation:
  - `⌘1`–`⌘8` select tabs 1–8 and `⌘9` selects the last tab.
  - `⌃Tab` (`Select Next Tab`) and `⌃⇧Tab` (`Select Previous Tab`) cycle
    through open tabs, including when a notebook or terminal has focus.
  - `Move Tab to New Window` detaches the active tab into its own window,
    and `Merge All Windows` brings tabs from all open workspace windows into
    the frontmost window in front-to-back order.
  - `Show All Tabs` (`⇧⌘\`) opens an in-window visual tab-grid overlay with
    search filtering, arrow-key navigation, dirty/kernel badges, tab close
    buttons and a `+` New Tab menu.
- File > Close (⌘W) closes the active tab and returns to the most recently
  active remaining tab; closing the last tab leaves the app running and opens
  a new window on its folder, with New Notebook.
  Closing that window leaves the app with no window; click its Dock icon or
  choose File > New Tab for one. Ganymede uses its in-window tabs whatever
  System Settings > Desktop & Dock > "Prefer tabs when opening documents"
  says, and restores each window's ordered tabs, active tab and per-tab
  sidebar folders across relaunch (reopening terminal tabs as fresh shells on
  their saved target).
- File > New Notebook (⌘N) makes a notebook in the window's folder — reusing
  an empty start-screen tab or opening a new tab when the current tab already
  shows a notebook, data file, console, editor or terminal (and opening a new
  window when none is open). New Tab (⌘T) opens another tab, New Window
  (⌥⌘N) a window of its own, and Rename… renames the open notebook (saving it
  first; its kernel keeps running).
- Downloads from the page (links with a `download` attribute, files an
  output offers) ask where to save, starting in Downloads.
- Quitting shuts every kernel down.

### Sidebar

At the sidebar's top are the app's mark and its name, and under them the
tabs in one capsule: the tab on show draws its symbol and its name, the
others the symbol alone, and Running counts what is running. The column
is a warm cream over the system's sidebar glass in the light, and navy
in the dark.

The sidebar has six tabs (`⌥⌘1` to `⌥⌘7`, with `⌥⌘4` also opening Find,
leaving `⌘1`–`⌘9` for workspace tabs). Each window keeps its sidebar shown or
hidden, its tab and its expanded folders across launches.

- **Files** lists the window's folder as a tree. Click a folder's name
  to expand or collapse it. Right-click an item to
  open it in a new tab, show it in the Finder, make a notebook or folder
  there, or move it to the Trash. A dot marks notebooks whose kernel is
  running.

  With the sidebar focused, ↑ and ↓ move the selection, → expands and
  ← collapses the selected folder, and Return opens the selected file or
  expands or collapses the selected folder. On a file or a collapsed
  folder, ← selects the folder holding it, as in the Finder; at the top
  level it does nothing. Clicking a row selects it.
  Clicking a notebook or data file sends the keyboard back to the page;
  clicking a folder, or pressing Tab into the sidebar, keeps it in the
  sidebar.

- **Find** (`⌥⌘2`, and `⌥⌘4`, which was Outline's key) searches the open
  notebook and the window's folder from one field. With the field empty
  it shows the notebook's outline (highlighting the current section as
  you move through cells); type a query and it lists the
  notebook's cells whose source holds it, each under the nearest heading
  above it and with the line that matched. Click one to go to its cell;
  "and N more" says how many matched beyond the fifty listed. Below them
  are the folder's files whose names match and, with "Contents" ticked,
  whose notebooks' text does, with the matching line. ⌘⇧F opens Find and
  puts the cursor in its field; Escape clears it. The page searches the
  notebook a moment after typing stops.

  > [!NOTE]
  > **Unreleased.** Current-section highlighting in Mac Find's outline is
  > available only from a build of `main` (HEAD), not in the latest release.

- **Running** lists running kernels, each with its memory when the server
  reports it (a Ganymede server does), and the terminals open in any
  window. Click a terminal to bring it to the front, or right-click a
  kernel or terminal to shut it down (or choose Kernel > Shut Down Other
  Kernels).
- **Recents** lists the notebooks opened lately.
- **Journals** (`⌥⌘6`) lists the notebooks an agent is in or last wrote, in
  this window's place: the notebook, the agent's name and "running" while
  the agent is in it, otherwise when it last wrote ("2 min ago"). Click
  one to open it, or right-click to open it in a new tab. The server is
  asked every 5 seconds while the tab shows; a server without the rooms
  list (a standard Jupyter server or Ganymede before ganymede#893) says
  journals aren't available on that server.
- **Reference** (`⌥⌘7`) lists the bundled cell API reference's pages and
  their entries, with a filter at its top. Click a page or an entry and
  the reference opens in a tab beside your notebooks, scrolled to it;
  picking another retargets that same tab rather than opening a second.
  The sidebar tab only lists; the reference itself is read in the main
  view.

  > [!NOTE]
  > **Unreleased.** The sidebar's Reference tab is available only from a
  > build of `main` (HEAD), not in the latest release.

The foot of the sidebar names the window's folder: its name, over the
folder it is in and the place, as "moons" over "~/notes · This Mac" (the
home folder shortened to "~"; a machine's paths as its server reports
them, with the machine's name). Its menu shows the folder in the Finder
(this Mac's windows only), opens a terminal on a remote and opens
Settings > Remotes.

### Toolbar and menus

- A notebook's window has its title in the toolbar, with the kernel's
  button beside it. The title is the notebook's display title: its
  `metadata.title`, else the plain text of its first level-1 heading — a
  `#` heading, a setext heading underlined with `===`, or an `<h1>` — else
  the file's name without its date. The sidebar and its tooltips keep the
  file's name; the toolbar's title, the window's title and its tab are the
  display title. The button reads "Python · This Mac · Idle ⌄":
  the notebook's language, where its kernel runs, and what the kernel is
  doing — Idle, Running, Starting, Restarting, Stopping, Stopped, or
  Connecting while it reaches a kernel that runs on a remote. Under the title, when there
  is something to say, it says where the notebook stands: "Edited" with
  unsaved changes, "Saving" while a save is in flight, "Offline edits"
  while disconnected with unsaved or local-recovery edits, "Save
  unconfirmed" when a save timed out or dropped before confirmation (until
  a later save confirms), "Save needs attention" when a room save failed
  or has a recovery copy, "Read-only" when another server owns the
  notebook, and "Locked: changed on disk" while the file changed under
  you. Warning states highlight in red and show details (with Retry Save
  or Review Recovery Copies… where applicable) in the kernel popover. A
  saved file adds nothing there; the kernel button's help and
  popover say where it is saved. A kernel that isn't installed reads "julia
  not installed · Choose Kernel" beside a warning triangle. The button's
  mark is a solid blue dot while the kernel waits, a small spinner while
  it starts, runs or restarts, and a grey dot once it has stopped. It
  opens a popover with the whole status line, the
  file's path, the kernel's state and memory, Interrupt, Restart, Kernel
  Log, where kernels run and the kernels to change to, and hovering it
  shows the whole status line. A console's or a folder's window keeps the
  system's own title, with the kernel's button beside it.

  > [!NOTE]
  > **Unreleased.** The `Saving`, `Offline edits`, and `Save unconfirmed`
  > states, red warning emphasis for save warnings in the toolbar's save
  > note, and warning details and **Retry Save** in the kernel popover are
  > available only from a build of `main` (HEAD), not in the latest release.

- The toolbar's controls stay in one order, so none moves under the
  pointer: the title and the kernel's button; Trust and Notebook Access, which
  are there only while they apply; Notebook | Journal, the notebook's two
  views, there for journals or while the journal view is showing; **Run**, which fills the leading
  segment of one capsule with its menu's arrow and **Interrupt** — the
  toolbar's only filled control — its menu holding Run All, Run with
  Parameters…, Clear All Outputs, Restart Kernel and Restart & Run All,
  with Interrupt at the capsule's end, always there and enabled while the
  kernel runs; and Share (download, export, publish), ⋯ and the
  inspector's toggle in one capsule, where ⋯ has View as Journal, Insert
  Code Cell, Insert Markdown Cell, Cell Type, Save, and Show/Hide
  Terminal Panel.
  Run All is only in Run's menu, so the two can't be mistaken for
  each other. New Notebook isn't a toolbar button: File > New Notebook
  (⌘N) makes one in the window's folder, as the sidebar's menu does; the
  tab strip's `+` button opens a menu (`New Notebook Tab`,
  `New DuckDB Console`, `New Terminal Tab`, and connected machines) where
  `New Notebook Tab` opens a new tab on the folder's start screen.
  Everything in these menus is also in the menu bar.

- The Cell menu runs, runs with parameters, inserts, moves and deletes
  cells, clears all outputs, collapses and expands code, goes to a definition and renames a symbol (see
  [Signatures, definitions and renames](#signatures-definitions-and-renames)), and opens Find; the Kernel menu interrupts (⌘.),
  restarts, changes and trusts. A code cell's chevron, between its Run
  button and the code, collapses its code to the first line, as on the web
  page (README, "Collapsing code"); the iPad's Cell menu has Collapse All
  Code and Expand All Code.
- View > Command Palette… (⇧⌘P) finds and runs the notebook, cell and
  kernel commands by name. [Keyboard shortcuts](shortcuts.md) lists the
  rest.

  The palette also lists the app's menu commands, such as New Tab, Open
  Folder…, Show Status Bar, Bigger Code Font and API Reference, each
  with its menu key. It reads them from the menus when it opens, so a
  row says what its menu item says now, is dimmed when the item is, and
  runs the item.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

  These menu commands can take keys of your own: Settings › Shortcuts
  lists them in sections such as "View commands (app)", and the key you
  add becomes the menu item's key. The system's own items (Show/Hide Sidebar,
  Settings…) keep theirs. See [Keyboard shortcuts](shortcuts.md).

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, whose menu keys are fixed.

- Help > API Reference opens the bundled cell API reference (for `device`, and
  for `jupyter` and widgets once their packages include the generated docs) in
  a tab beside your notebooks, completely offline and synced with your chosen
  theme and appearance. It selects the window's reference tab as it is, or
  opens one at the reference's first page. Settings > Help > API
  Reference opens the same tab, as does the sidebar's Reference tab. With no
  notebook window open, it falls back to the reference's own window. Help >
  Ganymede Website, Ganymede Documentation
  and Apps Guide open ganymede-server.com, its docs and this page in the
  browser. Every example in the reference has a Copy button, which puts its
  code on the clipboard, and an Insert into notebook button, which adds a code
  cell below the active cell of the most recently used TypeScript notebook tab
  in that window and switches to it. Insert is disabled while no TypeScript
  notebook is open, in the reference's own window, and on the iPhone for now
  (#1211).

  > [!NOTE]
  > **Unreleased.** Help > API Reference, Settings > Help > API Reference and
  > the reference tab are available only from a build of `main` (HEAD), not in
  > the latest release.

  > [!NOTE]
  > **Unreleased.** The Copy and Insert buttons on the reference's examples
  > are available only from a build of `main` (HEAD), not in the latest
  > release.

### Kernels

- Kernels come from the kernelspecs installed on the Mac, as with
  `ganymede serve`. Opened from the Finder, the app takes `PATH` from your
  login shell, so kernelspecs that run `node`, `deno` or `python3` start.
- Settings > Kernels lists the installed kernels on the Mac, from the
  server kernels run on; on the iPad and iPhone the same list follows
  Where Kernels Run in Settings > Remotes. Click a kernel's row
  to open its details: the display name, name and language, then what the
  server reports of the interrupt mode, protocol version, kernelspec
  folder, the command that starts it (with a Copy button), `env` and
  `metadata`. A field the server leaves out or sends empty is not shown.
  The folder needs Ganymede 0.14.0 or later
  ([tlockney/ganymede#890](https://github.com/tlockney/ganymede/issues/890));
  kernels on a remote, listed through the gateway, don't report it.

- The kernel menu also lists "TypeScript (cdp-kernel, in app)": cdp-kernel
  running inside the app, as on the iPad. Its cells get the
  [device API](device.md); kernels in their own process can't reach the
  app.

  > [!NOTE]
  > **Unreleased.** The in-app Python (Pyodide) kernel is available only from
  > a build of `main` (HEAD), not in the latest release.

  On Mac, iPad, and iPhone, the kernel menu also lists **"Python (Pyodide,
  in app)"** (`python`), running Pyodide inside the app's hidden kernel web
  view with `numpy`, `pandas`, `matplotlib`, and `ipywidgets` bundled
  offline. On a Mac with a real Python kernel (`python3`) installed, the
  installed `python3` stays the default; a notebook naming `python3` on a
  device with no server Python opens the missing-kernelspec picker offering
  "Python (Pyodide, in app)" rather than switching silently. Python's
  `open()` reads and writes files in the notebook's folder (including
  mounted folders on iPad and iPhone), and Interrupt stops running Python in
  place via `SharedArrayBuffer` while preserving variables. The Variables
  inspector works with in-app Python out of the box (including paged
  collections, server-side filter/sort, and rich DataFrame/HTML/image previews
  in the expanded modal). The toolbar shows **Starting** while Pyodide loads.
  Control whether `%pip` and `micropip` may install unbundled packages from the
  internet in **Settings › Kernels › Python (Pyodide)** on Mac or **Settings ›
  Python (Pyodide)** on iPad and iPhone.

  The Mac's kernel popover and Kernel > Change Kernel, Settings > Kernels,
  the iPad's kernel menu, and the browser's kernel pickers and Command
  Palette mark kernels that offer the device API with a ◆, and the items
  carry an accessibility label, "offers the device API".

  If the system ends an in-app kernel while it is running (for instance
  after iOS suspends the app or under memory pressure), the server
  restarts it automatically (capped after repeated losses) and the
  notebook shows a notice that its variables are gone, with **Restart &
  Run All** (or where to find it in the journal view). On the Mac, if
  every notebook window closes while an in-app kernel is running, the
  kernel keeps running in an offscreen host window; `device` prompts and
  permission sheets open on the tab or window showing that kernel's
  notebook (or the frontmost window when none shows it).

  The running kernel's implementation and version, from its
  `kernel_info_reply`, show as a line such as "cdp-kernel 0.14.0 ·
  node 24.11.0" (the name and version the kernel reports, and the
  runtime when its banner names one; "ipython 8.20.0" for IPython): at
  the top of the Mac's Kernel menu, in the kernel popover and the
  button's help tag, in the iPad's and iPhone's status menu, and in the
  menu the browser's status line opens. Nothing shows while no kernel runs or
  before it has replied.

- Kernels can run on a remote server instead. Add the remote in
  Settings > Remotes (its editor can switch kernels to it), then pick
  where kernels run from the kernel's button in the toolbar or Kernel >
  Advanced > Run Kernels On. The kernel's button says where they run now
  ("This Mac" or the remote), and its popover has the setting; the
  sidebar's foot names the window's folder, and its menu is where you
  open a terminal on a remote. The choice is app-wide, and switching shuts
  down running kernels, so the Mac asks first while any run. To work on
  another machine's own notebooks, connect it instead
  ([Connected machines](#connected-machines)).

  When changing where kernels run restarts the server (from Settings ›
  Kernels, Settings › Remotes, or the toolbar's kernel picker), the app
  saves open notebooks first and asks before restarting if a save fails
  or times out (Keep Editing, Download a Copy, or Switch Without Saving).

- Kernels that run on a remote carry its name wherever they are listed:
  "Python 3 · workmbp" in the Mac's kernel popover and Kernel > Change
  Kernel, in the iPad's and iPhone's kernel menu, in the browser's kernel
  pickers, and in the installed kernels' list (Settings > Kernels on the
  Mac; Settings > Remotes on the iPad and iPhone). Kernels that run here
  keep their plain names. While the remote isn't answering, those lists
  end with a line that says so — "workmbp isn't answering: …" — and Where
  Kernels Run shows it under the picker: in Settings > Kernels on the
  Mac, and in Settings > Remotes on the iPad and iPhone. A server that
  has not checked the remote yet says nothing. Needs Ganymede v0.18.0
  or later on the server.

### Terminals and the kernel log

- Terminals open in the window's bottom panel, as tabs under the
  notebook. View > Show Terminal Panel (`` ⌃` ``) or ⋯ > Show Terminal
  Panel shows it, starting a shell in the window's folder (its notebook's
  folder, or the folder it shows) if it has none; drag its top edge to
  resize it. Hiding the panel keeps its shells running; closing a tab
  ends that one. Since `` ⌃` `` toggles the panel, programs in a panel
  terminal don't receive it (a terminal in a tab of its own still does).
- File > New Terminal (`` ⌃⇧` ``) adds a shell to the panel. File > New
  Terminal On, or the panel's + menu, opens one on a remote's server, if
  it has terminals (Ganymede with terminals, or `jupyter server`), or
  over SSH with `/usr/bin/ssh`, so `~/.ssh/config`, the SSH agent and
  known_hosts apply. File > New Terminal Tab opens a shell in a tab of its
  own.
- A terminal moves between the panel and a tab of its own without ending
  its shell: right-click its panel tab and choose Move to Tab, or click
  Move to Panel in a terminal tab's toolbar, which moves it into the
  panel of a notebook tab in the same window, else of the frontmost
  notebook window. Its screen and scrollback move with it.

- The panel's first tab, Kernel Log, follows the open notebook kernel's
  stdout and stderr (outside its cell output) and the server's lines
  about its process, such as why it died. It needs a Ganymede server with
  the kernel log route; a kernel on a gateway has no log there.

### Inspector

> [!NOTE]
> **Unreleased.** The palette's Show Inspector / Hide Inspector (and Show
> Sidebar / Hide Sidebar) entries are available only from a build of
> `main` (HEAD), not in the latest release.

The inspector on the window's right, shown with View > Show Inspector
(⌥⌘0), the toolbar button or Command Palette's **Show Inspector** /
**Hide Inspector**, shows **Variables**: what the open notebook's
cells defined (compact single-line rows with syntax-tinted values, count
badges, inline 50-item paging, context-menu copy actions, Focus drill-in
breadcrumbs, filter and sort controls with a sticky `ƒ` functions toggle
(off by default), pinned watch expressions, a capability-gated read-only
expression bar, and **Open in Modal** (`⤢` on hover/header or via context menu)
to inspect any variable, pinned watch, or expression result in the
Table/Tree/Raw modal viewer, a dialog over the notebook whose drill-in
breadcrumbs return to the page and scroll position you left),
read again after each run from a kernel that speaks the debugger protocol or
advertises `variable_inspector` (such as `cdp-kernel`'s Node, Deno, and
`variable_inspector`-enabled targets, the in-app TypeScript kernel,
`ipykernel`, and in-app Python via Pyodide).
Drag its left edge to resize it. The window keeps whether it shows, its
tab and its width. Command Palette's **Show or Hide Variables** and
**Show or Hide Agent** toggle the native inspector on their tabs instead
of opening a separate web panel, and variable and agent updates pause
automatically whenever the inspector is folded behind a filled notebook or
panel.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not the
> latest release. An **Agent** tab joins **Variables** in the Mac and iPad
> inspectors. When the optional built-in agent is turned on in
> Settings > Agent (off by default, with zero agent runtime code loaded
> until enabled), the Agent tab lets you chat about the open notebook,
> inspect workspace files, run existing cells in batches (updating
> outputs in place), restart the kernel and run every cell, and publish
> the notebook as a page beside it (on a Ganymede server), each with the
> same approval as running cells or writing a file; folding a helper
> cell's code is an edit proposal you accept or reject like any other.
> You approve kernel execution, server shell commands,
> or workspace file writes. Settings > Agent configures the default
> approval mode (**Ask every time**, **Auto-run notebook**, or **Full
> auto (guarded)**) and per-request auto-run safety-valve limit, with a
> quick mode switcher in the Agent header, tool-scoped session grants,
> and safety valves for untrusted notebooks, repeated failures, the
> auto-run limit, and a best-effort destructive-command check on
> `shell_run` (auto-run kernel code and cells are not parsed). Cells
> authored or edited by the built-in agent carry a subtle attribution
> mark in the cell gutter. The agent also carries skills: short Markdown
> guides for keeping a journal, writing TypeScript notebook cells, and
> running a notebook as a program with parameters and results. Its
> instructions list them by name and description, and it reads one in
> full with its `skill_read` tool when a task calls for it. It can also
> ask the kernel to check code for type errors, describe or complete a
> name, and find a definition (type errors and definitions on TypeScript
> or JavaScript cdp-kernel notebooks; type errors need the Command
> Palette's **Show or Hide Type Errors** on), with no approval: no cell
> runs. It can query a data file in the workspace with read-only SQL on
> the in-app DuckDB, also with no approval: the query reads only the
> files it names, and DuckDB fetches nothing but its own engine and its
> Parquet or JSON reader before the query runs. It can read the bundled
> `jupyter`, widgets and `device` API reference, the same pages as
> Help > API Reference, with no approval. The code lookups are side-effect free on
> cdp-kernel; on other kernels, describing or completing a name can
> evaluate attribute lookups, as the editor's tooltip and completer
> already do.

On the Mac the inspector is only for a tab that shows a notebook. A DuckDB
console, a data file and the start screen have no Variables, so they show
no inspector, no toolbar button, and a disabled View > Show Inspector.
Your choice to show it is kept: it comes back when the tab shows a
notebook.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. Removing the duplicate Outline tab from the inspector
> (keeping the notebook outline in the sidebar's Find tab), routing
> Command Palette's **Show or Hide Variables** and **Show or Hide Agent**
> to the native inspector, pausing variable and agent updates while the
> inspector is folded, and compact Variables rows with paging, Focus
> drill-in, filter/sort controls, sticky function hiding, pinned watches,
> the read-only expression bar, the expanded variable modal
> viewer, and in-app Python (Pyodide) / `variable_inspector` kernel support
> are not in the latest release. Variables for the in-app TypeScript kernel
> and `cdp-kernel`'s browser, Bun, workerd and celld targets (read-only,
> from cdp-kernel 0.18.0) are also not in the latest release.

### Status bar

A slim bar under the page in a Mac notebook window shows the notebook's
save state on the left — `Saved on This Mac` (or the machine's name),
`Edited`, `Saving`, `Offline edits`, `Save unconfirmed`,
`Locked: changed on disk`, `Save needs attention`, or
`Read-only` — and the running kernel's
package and version (`cdp-kernel 0.18.0 · node 24.11.0`) and memory
usage on the right when available. View > Show Status Bar (`⌘/`) toggles
it and remembers your choice across launches. Tabs without an open
notebook — consoles, folders, data files, and a machine tab with no
notebook open — leave the bar empty so switching tabs keeps the
page at one height.

> [!NOTE]
> **Unreleased.** The `Saving`, `Offline edits`, and `Save unconfirmed`
> states in the Mac status bar are available only from a build of `main`
> (HEAD), not in the latest release.

### Filling the window

Any of the notebook, the bottom panel and the inspector can fill the
window: the arrows button in the panel's or inspector's header, or View >
Fill Window (⇧⌘↩), which fills it with the panel when a panel terminal
has the keyboard, the inspector when the inspector has the keyboard, and
the notebook otherwise. The other areas fold into thin strips at the
window's edges; clicking one, the same button, ⇧⌘↩, or showing the
sidebar, panel or inspector brings the layout back.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. Having `⇧⌘↩` fill the window with the inspector
> when the inspector has the keyboard is not in the latest release.

### Zen mode

View > Enter Zen Mode (`⌃⌘Z`), or Command Palette's **Enter Zen Mode**, hides
the sidebar, the inspector, the terminal panel and the window's toolbar (the
title bar stays), and the status bar too unless Settings > General's **Hide
status bar in Zen mode** is off; it is on by default. View > Exit Zen Mode
(the same key) puts the layout back as it was, including a filled layout
(⇧⌘↩). A panel you open while in Zen mode, with `⌃⌘S` or `` ⌃` `` say,
stays open. View > Hide Toolbar / Show Toolbar (`⌥⌘T`, also in the palette)
hides or shows just the toolbar, in Zen mode or not. Zen mode is per window,
works in full screen and out of it, and isn't kept across launches: a window
that quit in Zen mode opens with its layout back. View > Hide Status Bar
(`⌘/`) still means what it did and Zen mode doesn't change that choice, but
the item is disabled in Zen mode while **Hide status bar in Zen mode** is on.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

### Text files

Other files in the sidebar (not notebooks, and not the [data files](#data-files) below) open in a text editor window:
the system text view with syntax highlighting for Python, JavaScript,
TypeScript, JSON, Markdown, shell, YAML and TOML, line numbers,
auto-indent, and paired brackets and quotes. ⌘S saves. When the file
changes on disk the editor reloads it, or, with unsaved edits, asks which
version to keep.

### Data files

CSV, TSV, JSON and Parquet files open in the notebook's place, in the
window's page, on the Mac, iPad and iPhone and in a browser, read-only:

- **CSV and TSV** show a table you sort by a column (numbers sort as
  numbers; column types are guessed from the values), page through 50 rows
  at a time and filter with the Filter rows box, which keeps the rows with
  that text in any cell. Quoted fields, line breaks inside them, a byte
  order mark and rows of uneven length are read as spreadsheets read them.
- **JSON** shows a tree you fold and search.
- **Parquet** shows the rows as a table, with its schema under Schema,
  read by DuckDB in the app. The first Parquet file you open fetches
  DuckDB (36 MB, once, then kept) as SQL in a notebook does.
  Decimals of up to 18 digits show as numbers and a `UBIGINT` as a
  number while it fits; decimals wider than 18 digits show as exact text
  and sort as text.

> [!NOTE]
> **Unreleased.** HTTP `Range` previews for CSV and TSV files over 256 MB are
> available only from a build of `main` (HEAD), not in the latest release,
> which refuses CSV and TSV files over 256 MB before fetching.

Large files are read in part so a phone doesn't run out of memory: a CSV
or TSV shows its first 10,000 rows (the bar says so; the page requests at
most the first 8 MB with an HTTP `Range` header, so Ganymede 0.13.0 or later
streams only that preview from disk even for files over 256 MB), and a
Parquet file shows its first 10,000 rows. Against servers that ignore `Range`
and on the in-browser backend, CSV and TSV files over 256 MB are still
refused; JSON files over 16 MB and Parquet files over 64 MB are refused
before reading since those formats must be read whole. For those, New
Notebook from File queries the file with DuckDB, and Open as Text shows a
JSON file. Text is read as UTF-8, or UTF-16 when the file starts with a byte
order mark; a file in another encoding (Latin-1, Windows-1252) shows
replacement characters where its text doesn't fit.

**Open as Text** opens the file in the editor above (the apps; a browser has
no editor), and **New Notebook from File** writes a notebook beside the
file, named for it, with a cell that loads it with `jupyter.sql.load` and
one that shows its first rows, then opens it. **New Notebook from File** and
`jupyter.sql` queries on files relative to the notebook's folder work on the
in-app and browser kernels too (up to the data view's memory caps: 8 MB for
CSV and TSV, 16 MB for JSON, 64 MB for Parquet): the page reads the file
over the contents API and registers its bytes with DuckDB in the kernel; a
file over the cap still needs a server kernel. Open Recent and the Recents
list keep to notebooks. Renaming or deleting the open data file from the
sidebar works as for any file, and the page follows the rename or closes it.

### Shortcuts

The Shortcuts app, Spotlight and Siri get these Ganymede actions:

| Action                       | What it does                                                                                           |
| ---------------------------- | ------------------------------------------------------------------------------------------------------ |
| Open Notebook                | Opens a notebook in a window.                                                                          |
| New Notebook                 | Creates a notebook in a folder, empty or a copy of a template notebook, and returns it.                |
| Run Notebook                 | Runs every code cell in order, after restarting the kernel unless turned off, and returns the outputs. |
| Run Cell                     | Runs the cell with an id, or every cell with a tag, and returns its outputs.                           |
| Run Notebook with Parameters | Runs a notebook in a new kernel with parameters (a JSON object) and returns its named results as JSON. |
| Get Notebook Outputs         | Returns the saved outputs of a notebook or one cell, without running anything.                         |
| Control Notebook Kernel      | Starts, interrupts, restarts or shuts down a notebook's kernel.                                        |
| List Notebooks               | Returns the notebooks in a folder.                                                                     |

Each output is a Cell Output with its cell id, kind (stream, result,
display or error), text, image and JSON, so the next action can take any
of them; used as text, it is its text. A cell that fails, a missing file
or a run that outlasts its time limit stops the shortcut with the error.

Run Notebook and Run Cell name "Ganymede" as the runner in the
notebook's room (`execution_by`) while its cells run, and the journal
view displays whoever is running a cell. Run Notebook with Parameters
runs in a new kernel with no room, so it names no one.

Run Notebook and Run Cell (and `ganymede://run`, below) run the
notebook's current content: when a window has it open, its unsaved edits
run too, and cells you added since the last save are in Run Notebook, not
only what the file holds. A notebook of nbformat 4.4 or older, whose
cells have no ids on disk, can be run too: Run Notebook needs none, and
Run Cell takes a tag (a cell id works too, but a 4.4 notebook's ids exist
only while its room is open). Get Notebook Outputs still reads the saved
file, so it needs the cell ids of a nbformat 4.5 notebook.

The actions use the app's own server, and start it if no window has.
Runs go through the server, as an agent's do: a window showing the
notebook sees the outputs arrive, and they are saved with it. They use the notebook's kernel from its kernelspec — an installed kernel
on this Mac, a kernel on the remote server kernels run on, or an in-app
kernel (TypeScript or Python), which the app registers with its server
(kept alive via an offscreen host window on the Mac, or in the foreground
on iPad and iPhone). Run Notebook with Parameters runs the notebook in a
new kernel of its own, so a window shows nothing of it and nothing is
saved, and its cells read the parameters as `jupyter.params`.

> [!NOTE]
> **Unreleased.** On `main` (HEAD), the same notebook actions also work
> on iPad and iPhone (with kept permissions listed under Settings ›
> Shortcuts Permissions), and in-app Python (Pyodide) notebooks are
> supported on Mac, iPad, and iPhone; the latest release ships Shortcuts
> actions on the Mac with only the in-app TypeScript kernel.

Run Notebook, Run Notebook with Parameters and Run Cell ask the first
time they run a notebook, as [links](#links) do, with "Always allow"
kept per notebook and listed under Settings › General › Links on the
Mac (and Settings › Shortcuts Permissions on iPad and iPhone). A run
with parameters asks on its own. The question is a dialog on the Mac (and
a Shortcuts choice prompt on iPad and iPhone), so a Shortcut run by an
automation waits for an answer the first time: run it once by hand and
choose "Always allow" before automating it. If the notebook is changed
outside the app after that (git, iCloud from another device), the next
automated run asks again.

### Links

The Mac app opens `ganymede://` links, so launchers, Markdown links,
`open` in a terminal and other apps can open, create and run notebooks:

| Link                                                     | What it does                                                                                                                                                     |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ganymede://open?path=…`                                 | Opens a notebook or folder in a window.                                                                                                                          |
| `ganymede://new?dir=…[&name=…][&template=…]`             | Creates a notebook in a folder, empty or a copy of `template`, and opens it.                                                                                     |
| `ganymede://run?path=…[&cell=…][&restart=0][&timeout=…]` | Runs every code cell, after restarting the kernel unless `restart=0`, or the cell with an id or tag `cell`.                                                      |
| `ganymede://settings[?tab=<tab>]`                        | Opens Settings, optionally at an allowlisted tab (`general`, `appearance`, `kernels`, `remotes`, `agent`, `shortcuts`, `device`). Also works on iPad and iPhone. |

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release: `ganymede://settings[?tab=<tab>]` links.

Paths are absolute, start with `~/`, or are relative to the folder the
app serves; encode them as URL query values (a space is `%20`).
`timeout` is in seconds, 600 unless given, at most 3600.

`run` takes [parameters](https://github.com/tlockney/ganymede/blob/main/docs/reference.md#parameters-and-named-results)
as `p.NAME=VALUE`, each value JSON if it parses and else a string, as
`ganymede execute -p` reads them, or all at once as `params=` and a JSON
object: `ganymede://run?path=~/reports/daily.ipynb&p.day=2026-11-10`.
A run with parameters runs the whole notebook in a new kernel, so a
window showing the notebook and its kernel are left as they are, and
nothing is saved. Its named results come back instead of the outputs:
in an alert for a plain link, or as `results` (a JSON object) in
`x-success`. `cell` can't be combined with parameters. A run with
parameters asks on its own, even for a notebook already allowed without
them, and its "Always allow" covers any parameters.

A link run opens the notebook, so its window shows the outputs arrive;
an error shows in an alert. Any app or web page can open a link, so the
first time a link runs a notebook, Ganymede asks, and says where the
output will be sent when the link has an x-callback reply. "Always allow"
skips the question from then on for that notebook and that destination
(the reply's scheme and host) only, so a notebook allowed for Shortcuts
still asks when a web page links to it with its own reply address.
Settings › General › Links lists those notebooks, each with Revoke.
`run` asks before it looks for the file, so a link to a missing file
and one you cancel get the same answer. `open` doesn't ask: it only
shows a notebook, though its reply tells the caller whether a file
exists. `new` asks, naming the folder and the template, unless it
writes into a folder under Settings › General › Spotlight and copies a
template from one. In those folders its reply, like `open`'s, tells
the caller whether a name is taken or a template exists.

"Always allow" is for the notebook as Ganymede last saw it. When the
notebook's file is changed by anything but Ganymede's own server (git,
Finder, another editor, a download, a sync), the answer is forgotten and
the next run asks again; Settings › General › Links no longer lists it.
What the app's own server writes keeps it: saving in a window, a run
saving its outputs, a room's autosave and an MCP agent connected to the
app's server. A save from `ganymede serve`, `ganymede mcp`'s own server
or JupyterLab on its own server counts as outside. The same goes for Shortcuts actions,
which share these answers.

For a reply, put the route under `x-callback-url/` and add
[x-callback-url](https://x-callback-url.com) answers:

```text
ganymede://x-callback-url/run?path=~/reports/daily.ipynb&x-success=…&x-error=…&x-cancel=…
```

`x-success` gets `path` (the new notebook) for `new`, and `status=ok` and
`output` (the cells' text output) for `run`, or `results` for a run with
parameters; `run` then opens no window.
`x-error` gets `errorCode` (1 for the notebook or server, 2 for a bad
link, 3 cancelled) and `errorMessage`, and `x-cancel` is opened when
you answer Cancel. In Shortcuts, the Open X-Callback URL action does
this and gives the answer to the next action.

The iPad and iPhone app opens `ganymede://open` links too, in two forms:
`ganymede://open?path=…` and
`ganymede://open?folder=<name>&file=<path in that folder>`, where `name`
is the folder's own name (for an Obsidian vault, the vault's folder) and
`file` is relative to it. If a link has `path` it is used, and `folder`
and `file` are ignored. A relative `path` is relative to the folder
Ganymede has open; `~/` paths don't work there, since the apps have no
home folder. A link opens notebooks (`.ipynb`) only, not folders. The
notebook opens only if it is in the folder Ganymede has open or in a
folder you granted. A link that names a file anywhere else gets
"Ganymede can't open this file" with a **Grant Access…** button, which
asks you to pick the folder and then tries the link again; the message is
the same whether or not the file exists. A `folder` link whose file
leaves that folder (by `..` or a symlink) is refused with no button, since
granting wouldn't help. Settings › Link Folders lists the granted folders,
adds more, and revokes them (swipe a folder, or Edit). Revoking stops
links into that folder, unless it is the folder Ganymede has open, and
doesn't close an open folder. If two folders Ganymede can use have the
same name, a `folder` link asks you to use `path`, open another folder,
or revoke one. A file in iCloud Drive that isn't on the device yet starts
downloading, and the link says so: open it again in a moment.

> [!NOTE]
> **Unreleased.** Multi-folder link handling (opening directly across mounted
> folders and adding a granted folder to the sidebar without restarting) is
> available only from a build of `main` (HEAD), not in the latest release; the
> release switches between one folder at a time.

A notebook in any folder already in your sidebar opens directly without
restarting the server or stopping running kernels. A notebook in a granted
folder that isn't in your sidebar yet asks before adding that folder to your
sidebar and opening the notebook (without restarting or switching away from
your other folders). `run` and `new` links work only on the Mac.
The apps never open an `x-success`, `x-error` or `x-cancel` address, so a
link to `x-callback-url/open` still opens the notebook and nothing is
sent back; a link whose callback isn't a valid URL (a `file:` address,
say) is refused, as on the Mac. The Mac takes `path` links only.

A link opens in the window that is showing, and closes nothing: a link
can come from any web page, and a terminal, an SSH session or an edit in
Settings would be lost. Its question or error shows over Settings, a
terminal or the editor, whichever is up. On the iPhone the notebook opens
behind them, and is there when you close them.

### The command line tool

The Mac app carries the [`ganymede` command](https://ganymede-server.com)
inside it, and Settings › General › Command Line Tool (or Ganymede ›
Install Command Line Tool…) links it into `~/.local/bin`, the folder
Ganymede's install script uses. **Install** creates `~/.local/bin` if it
is missing and makes `~/.local/bin/ganymede`, a link to the copy in the
app: no administrator password, no copy, and updating Ganymede updates
it. **Uninstall** removes the link. The section shows whether the link is
in place, and is absent from a build that has no tool to link.

Ganymede changes only a link into a Ganymede app
(`….app/Contents/Helpers/ganymede`). If you moved or replaced the app, the
link is stale and **Update Link** points it at this copy. Anything else at
`~/.local/bin/ganymede`, such as a `ganymede` from the install script or
Homebrew, is left alone and shown with what it is. **Replace…** asks
first, then moves it to the Trash (the file or link itself, never what a
link points at) and installs; if the Trash refuses, it stays. The link breaks if you move or delete the app, and Ganymede
won't install it while the app runs from the temporary place macOS uses
for an app opened straight from a download: move it to Applications and
open it again.

Ganymede takes its PATH from your login shell (`$SHELL -l`). If that
lacks `~/.local/bin`, Settings shows the line to add, with Copy:
`export PATH="$HOME/.local/bin:$PATH"`. Put it in `~/.zprofile` (with
zsh; otherwise your login shell's profile): a line in `~/.zshrc` reaches
your terminals but not Ganymede or Claude Desktop. If another `ganymede`
is on your PATH, Settings names it with its version, whether or not the
link is installed, and when it comes before the link, terminals run that
one. Claude Desktop's MCP config uses the bundled tool's full path when
Ganymede finds no `ganymede` on its PATH.

### Background server

Settings › General › **Keep Ganymede running in the background** registers
a macOS LaunchAgent (`com.ganymede-server.Ganymede.server`) through
`SMAppService` that runs the app's bundled `ganymede serve --own-server
--port 0 --path-from-login-shell --log-file
~/Library/Logs/Ganymede/server.log --role background` in the background
(`RunAtLoad`, `KeepAlive`, `ProcessType` `Interactive`). Passing `--own-server`
keeps `launchd` running its own server instead of attaching to an existing
session, `--path-from-login-shell` gives background kernels your login shell's
`PATH`, `--log-file` writes server logs to `~/Library/Logs/Ganymede/server.log`
(expanding `~/` with `0700` directory and `0600` file permissions), and
`--role background` stamps `"role": "background"` in `jpserver-<pid>.json` so
the menu bar helper identifies the managed background server unambiguously. It
is off by default, and the section is hidden in builds that do not bundle the
command line tool.

Under the toggle, Settings shows the service status: **Enabled**, **Needs
approval in System Settings › Login Items** (with an **Open Login Items…**
button), or any error returned when registering or unregistering the agent.
The server takes its settings from `ganymede.toml` and writes its random
token only to `jpserver-<pid>.json` (mode `0600`) in your Jupyter runtime
directory — no token is stored in the LaunchAgent plist or Keychain. When
the app starts or checks this Mac's servers, it compares a running
background server's version against its bundled tool and sends `SIGTERM`
only to a process verified by its path, code signature and loopback socket
so `launchd` restarts it on the updated binary. When a verified background
server advertises `kernel_providers_socket` in its `jpserver-<pid>.json`
(`[kernel_providers] enabled = true` in `ganymede.toml`), the Mac app
connects over that Unix domain socket, authenticates with the server's
token, and registers its in-app kernels (`cdp-browser` for TypeScript and
`python` for Pyodide, each on its own provider connection) with
display-only kernelspec fields so notebooks on the background server can
run cells in the app's WebView host. Signed builds build a macOS code
requirement (`csreq`) matching the app's bundle identifier and team ID so
`[kernel_providers] reserve` blocks other local processes from claiming
the names; unsigned debug builds omit the reservation. Connections tear
down cleanly on quit and reconnect automatically when the background
server restarts, while the embedded server's in-process registration
continues unchanged when the background server is off.

> [!NOTE]
> **Unreleased.** Registering the in-app Python (Pyodide, `python`) kernel
> with the Mac background server and passing `--role background` from the
> background server LaunchAgent are available only from a build of `main`
> (HEAD); the latest release registers `cdp-browser` alone and omits `--role`.

When the background server is enabled and verified as a This Mac server,
local folders and notebooks under its root open through the background
server as a This Mac place — keeping full local capabilities (permission
ledger, device API, Open Recent, Spotlight, Shortcuts, and local
terminals) while the app's embedded server stays relay-only for the UI
bundle and machine mounts without hosting rooms or kernels for local
files. Tailnet sharing also moves to the background server (`[tailscale]`
in `ganymede.toml`): while the background server is enabled, the embedded
server does not run a separate `tailscale serve` handler alongside it,
avoiding duplicate tailnet endpoints; turning the background server off
restores embedded tailnet sharing. If the background server is enabled
but unavailable, awaiting Login Items approval, or fails verification,
the app never routes to an unverified server — it falls back to the
embedded server and displays a one-line notice at the top of the window
naming the reason.

### Menu bar

> [!NOTE]
> **Unreleased.** The standalone persistent menu bar helper
> (`GanymedeMenuBar.app`), status-badge icon, Start/Restart/Stop Server
> controls, **Other Servers** subtrees, **Quit Menu Bar**, and Settings ›
> General › **Show Ganymede in the menu bar** toggle are available only from a
> build of `main` (HEAD); the latest release shows an in-app menu bar item only
> while `Ganymede.app` is open.

Ganymede ships a dedicated, lightweight menu bar helper app
(`GanymedeMenuBar.app`, `LSUIElement = true`) bundled inside `Ganymede.app`
at `Contents/Helpers/GanymedeMenuBar.app` and managed by `launchd` via
`SMAppService` (`com.ganymede-server.Ganymede.menubar`,
`LimitLoadToSessionType: Aqua`, `RunAtLoad`, `KeepAlive`). Because it runs outside `Ganymede.app`, it
starts at login and stays in the menu bar after you quit `Ganymede.app` (`⌘Q`)
with no Dock icon. On first launch of a build that bundles it, `Ganymede.app`
registers the helper automatically and replaces any outdated running helper
after an app update; Settings › General › **Show Ganymede in the menu bar** and
**Quit Menu Bar** stay synchronized.

The menu bar icon shows a status badge (with distinct shapes when
Differentiate Without Color is enabled and full VoiceOver status values): a
green dot when the background server is running idle, an accent dot when any
kernel is busy, an amber triangle when approval is needed or an error occurred,
a hollow ring when the background server is stopped while other local Ganymede
servers are active, and a plain outline icon when all servers are stopped.

- **Open Ganymede** brings an open Ganymede window to the front, opens a new
  window when none is visible, or launches `Ganymede.app`.
- **Settings…** opens Ganymede's Settings window (`ganymede://settings`).
- **Background Server** reports status and provides **Start Server**,
  **Restart Server**, **Stop Server** (prompting for confirmation whenever one
  or more kernels are running on it), **Open Login Items…** (when approval is
  needed), **View Server Log**, and live MCP/Tailnet summary lines (read from
  `GET /api/status` when the running background server reports them, falling
  back to `ganymede.toml` / LaunchAgent state on older servers).
- **Running Kernels** lists active non-in-app OS kernels on the primary
  background server (excluding in-app WebView kernels such as `cdp-browser` and
  Pyodide `python`), refreshed automatically and on menu open. Each kernel's
  submenu offers **Open Notebook** (`ganymede://open?path=...`), **Interrupt**,
  **Restart**, and **Shut Down**.
- **Recent Executions** lists recent cell runs (`GET /api/executions`:
  notebook, status, actor when known, and duration) from Ganymede servers that
  expose execution history; servers without `/api/executions` omit this
  section.
- **Other Servers (N)** (hidden when empty) lists every other live local
  Ganymede server discovered in `~/Library/Jupyter/runtime/` (for example,
  manual CLI `ganymede serve`, Homebrew/`cargo` installs, or version-mismatched
  bundled helpers) with its folder, port, version badge, per-kernel submenu,
  **Open in Browser**, and **Stop Server** (`SIGTERM` after socket-ownership
  re-verification, prompting when kernels are running). On signed Developer ID
  builds while `Ganymede.app` is running with the background server stopped (or
  bypassed) and its embedded server hosts at least one non-in-app OS kernel,
  **Ganymede App (Embedded)** also appears here over an authenticated App Group
  Unix domain socket bridge (same-UID + same-team `GanymedeMenuBar` code
  signature; the embedded session token never leaves `Ganymede.app`), offering
  per-kernel **Open Notebook**, **Interrupt**, **Restart**, and **Shut Down**
  controls without exposing **Stop Server** (use **Quit Ganymede** to quit the
  app).
- **Quit Ganymede** (shown only while `Ganymede.app` is running) quits the main
  app cleanly while leaving the menu bar helper and background server running.
- **Quit Menu Bar** unregisters `com.ganymede-server.Ganymede.menubar` cleanly
  (leaving the background server running) and updates Settings › General.

### Agents over MCP

Agents outside the app, such as Claude Code and Claude Desktop, can read,
edit and run the notebooks open in Ganymede over
[MCP](https://modelcontextprotocol.io), and each change shows in the
window as it lands. Turn it on in Settings › General › MCP, which offers
**Read only**, **Edit, don't run**, and **Edit and run**, plus whether
images in outputs go to the model. It is off by default.

With MCP on, Settings shows what to give the agent, with Copy:

- **Claude Code**: `claude mcp add --scope user ganymede -- ganymede mcp`.
- **Claude Desktop**: an `mcpServers` entry for
  `claude_desktop_config.json` that runs `ganymede mcp`, by its full path
  when Ganymede finds it, since Claude Desktop doesn't use your shell's
  PATH.
- **Claude Code, without the ganymede command**: a
  `claude mcp add --transport http` command with the app's URL and
  token.

Claude Code's command needs the [`ganymede` command](https://ganymede-server.com)
on its PATH, which [The command line tool](#the-command-line-tool)
installs from the app; Claude Desktop's config uses the bundled tool's
full path when no `ganymede` is on Ganymede's PATH. While Ganymede's server
runs, the app writes a
[server info file](https://ganymede-server.com/docs/reference#server-info-file)
(`jpserver-<pid>.json`, mode `0600`) in your Jupyter runtime directory so
`ganymede` CLI commands can discover it: `token` holds the MCP-only token
while MCP is on and is empty (`""`) while MCP is off (the app's own page
token is never written to disk). `ganymede mcp` uses the app's server while
Ganymede runs with MCP on, and a server of its own otherwise.

The agent keeps the server it found for the
whole session, so start the agent after Ganymede to work in the app's
windows. Relative paths start in the agent's folder from `ganymede` 0.11.0
on; earlier versions start them at `/`.
The app writes the file in `~/Library/Jupyter/runtime`, or where
`JUPYTER_RUNTIME_DIR` or `JUPYTER_DATA_DIR` point in its own environment;
a value set only in your shell's startup files doesn't reach the app, and
then `ganymede mcp` won't find it.

The server listens on this Mac only and needs the token. Agents get a
token that opens `/mcp` and nothing else (the server's `mcp_token`), both
in the HTTP config and in the server info file `ganymede mcp` reads, so
an agent can't write files, start kernels or change grants over the REST
API, and the mode limits what it does over MCP. That holds only while the
agent can't run code: a cell can read the server's own token, and an
agent reads any output that shows it. Other readers of the server info
file, such as `jupyter server list`, get a URL the server refuses. While MCP is on, the token is kept
in the keychain and the port is the one the server had last time, so the
HTTP config, and an agent session already running, keep working after
Ganymede restarts.
Should that port be taken, Settings shows the new one. Reset Token makes a
new token, after which HTTP agents need the new config and running
`ganymede mcp` agents need restarting (`ganymede mcp watch` finds the
server again on its own). Changing these
settings restarts Ganymede's server, which restarts its kernels; turning
MCP off ends agents' sessions and revokes the token, so turning it on
again makes a new one.

A notebook can be edited on one server at a time: if another Ganymede
server on this machine (such as `ganymede serve`, `lab`, `ui`, or an
agent's own `ganymede mcp` server) already has it open, Ganymede shows it
read-only — editing and Run are disabled, and a banner says another
Ganymede server on this machine has the notebook open. Once the other
server lets go, the notebook becomes editable again on its own without a
reload.

The Mac app gives its own server your account's full name with each
notebook it opens, so an agent working there is told who changed a
cell: `changed by "Thomas"` rather than `by "a person"`. The name goes
to the app's server on this Mac and to the other clients with that
notebook open (such as an agent, or JupyterLab). It also goes to a
connected machine's notebooks when that machine's setting is on
([Connected machines](#connected-machines)), and never to any other
server. iPad and iPhone send no name.

### Sharing on your tailnet

With [Tailscale](https://tailscale.com) on the Mac, Settings › General ›
Tailnet opens Ganymede to your other devices at the Mac's tailnet name,
such as `https://box.tail1234.ts.net/`. List the Tailscale logins to let
in (yours, such as `you@example.com`), then turn on **Share on my
tailnet**. Those logins open the address in a browser without a token;
no one else gets in, since the server's token stays with the app. The
toggle stays off until a login is listed; Settings says so, and a
**Use Mine** button beside the field fills in the login the Mac is signed in
to Tailscale as.

The app runs `tailscale serve` for you, pointing HTTPS on the tailnet
name at its server on this Mac, and Settings shows the address. It won't
replace a `tailscale serve` setting on port 443 that it didn't make; it
says so instead. Turning sharing off removes its setting. The setting
outlives the app: while Ganymede isn't running, the address answers with
an error, and the next launch points it at the server again. The first time,
Tailscale may ask you to turn on HTTPS for your tailnet in its admin
console; Settings shows the message. Sharing restarts Ganymede's server
and its kernels.

The server believes the login Tailscale sends only on connections from
this Mac, so any program on the Mac could send one too: share only from a
Mac you alone use. MCP still needs its token. The details are in
Ganymede's [security notes](https://ganymede-server.com/docs/security#tailnet-identity).

### Remotes on your tailnet

A remote can leave its token empty when it is a Ganymede server that lets
you in by your tailnet login, such as another Mac sharing Ganymede as
above, or `ganymede serve` set up as in Ganymede's
[security notes](https://ganymede-server.com/docs/security#tailnet-identity).
The apps send that server a `Ganymede-Client` header, which marks their
requests as an app's rather than a web page's, on iPad and iPhone too.
On the Mac, the remote editor's **Tailnet Device** menu lists the other
devices on your tailnet and fills in `https://<device>.<tailnet>.ts.net/`;
picking a different device clears the token.

On iPhone and iPad there is no device menu: type
`https://<device>.<tailnet>.ts.net/` in the URL field, with the Tailscale
app connected. The full name is in the Tailscale app. On every platform,
the **Recent** menu under the field lists server URLs you saved before,
most recent first; picking a different server clears the token. iOS blocks a
plain `http://name.tailnet.ts.net:port` address; for a server on its own
port, use the tailnet IP (`http://100.x.y.z:8888`) or the short name
(`http://name:8888`).

### Settings

Settings (⌘,) is one window with tabs. General makes Ganymede the
default app for notebooks, sets how it updates ([Updates](#updates)),
turns crash reports on or off, installs the command line tool
([The command line tool](#the-command-line-tool)), keeps the bundled server
running in the background ([Background server](#background-server)), lists the notebooks links may run
([Links](#links)), turns on MCP for agents
([Agents over MCP](#agents-over-mcp)), and shares Ganymede on your
tailnet ([Sharing on your tailnet](#sharing-on-your-tailnet)), and opens
the bundled cell API reference under Help. Appearance
sets the theme, appearance, and code font (below). Kernels
picks where kernels run, this Mac or, as on iPadOS, one remote's server,
and lists the kernels installed there. Remotes keeps a list of remotes:
Jupyter or Ganymede servers, SSH hosts, or both; tokens are kept in the
keychain. Agent turns the optional agent on and picks its provider, model
and API key, with a test. Shortcuts lists the notebook's keyboard
shortcuts and rebinds them. Device manages shared named secrets
(`device.secrets`), lists and revokes per-notebook
[device API](device.md) permissions, granted folders and Shortcuts, and
controls the experimental Share Sheet, Shortcuts script runner and
Notebook Widgets toggles. Developer settings stay hidden until General's
**Show Developer Settings** is on ([Developer settings](#developer-settings)).

> [!NOTE]
> **Unreleased.** Settings › Help › API Reference and its bundled reference
> are available only from a build of `main` (HEAD), not in the latest release.

> [!NOTE]
> **Unreleased.** Settings › Device › Secrets (adding, changing, revealing
> behind device authentication, deleting, and cleaning up unused secrets)
> is available only from a build of `main` (HEAD), not in the latest
> release.

#### Shared `ganymede.toml` settings

On the Mac, the app keeps the settings it shares with `ganymede serve`
in `ganymede.toml` (in Ganymede's config directory, `~/.config/ganymede`
unless `GANYMEDE_CONFIG_DIR` or `XDG_CONFIG_HOME` is set), updating the
file through Ganymede's C API so comments, key order and other keys stay
intact:

- **MCP** (`mcp_enabled`, `mcp_read_only`, `mcp_no_execute`, `mcp_images`)
- **Tailnet** (`[tailscale] allow`)
- **Host read defaults** (`[host] read`, the folders listed under
  Settings › General › Spotlight)

On the first launch after upgrading, existing values for those settings
are migrated once from `UserDefaults` into `ganymede.toml` and removed
from `UserDefaults`. At launch, the app reads `ganymede.toml`, merges
its launch-only keys (`root_dir`, `static_dir`, `port`, and its
in-memory keychain `mcp_token` when MCP is on), and passes the result to
its embedded server, so hand-edited keys in `ganymede.toml` show in
Settings after relaunch and reach both the embedded server and
`ganymede serve`. Secrets (`token` and `mcp_token`) are never written to
`ganymede.toml`. If reading or updating `ganymede.toml` fails — for
example because a legacy `ganymede.toml` is still in `~/.jupyter` or the
file has an invalid edit — Settings shows the error rather than dropping
it.

#### Updates

Release and `main-build` builds check GitHub for a newer build every hour. When one is
found, the Dock icon gets a badge and an **Update Available** button
appears in the window's toolbar. The button opens the release notes with
Install Update, Skip This Version and Remind Me Later. Installing downloads the build, checks its signature,
replaces the app and opens it again. Ganymede > Check for Updates…
checks now.

Settings > General > Updates turns the hourly check off, makes updates download
and install on their own (they install when you quit), or changes the
**Release channel** between **Releases** (the default, even on a manually
downloaded `main-build`) and **Bleeding edge** (the latest build of `main`).
Switching back from **Bleeding edge** to **Releases** waits for the next
release rather than downgrading. The first release
with updates has to be installed by hand; later ones install themselves.
Builds made from source don't update
themselves. The check downloads
the feed from GitHub (its release asset host serves the file) and sends nothing about you or your
notebooks; the download carries your IP address and the app's version,
as any download does.

#### Themes and appearance

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

Settings > Appearance picks the theme (**Ganymede**, **Tahoe**,
**Solarized**, or **Nord**) and **Appearance** (**System**, **Light**, or
**Dark**). Both apply immediately across notebook pages and native Mac
chrome (sidebar glass tint, window background, toolbar, tab strip, and
status bar) and are saved on this Mac.

#### Code font

Settings > Appearance sets the code font: notebook cells and text
outputs, the text editor and the terminal take it at once. Pick the
system's monospace font or one of the bundled fonts (JetBrains Mono, Fira
Code, Cascadia Code, the five Monaspace faces, Iosevka), the size, and,
for fonts that have them, ligatures and a style: Standard, or a few named
sets of the font's alternates. View > Bigger Code Font (⌘+), Smaller Code
Font (⌘−) and Actual Code Font Size (⌘0) change the size from any window.

The Markdown Font beside it sets the font of text cells: System, Serif
(the font of pages from `ganymede nb publish`), or Monospace (the code
font).

Ganymede > Agent Settings… (⌥⌘,), Help > Keyboard Shortcuts and Kernel >
Manage Remotes… open those Settings tabs, as do the command palette's
Settings…, Keyboard Shortcuts and Connect to a Server…. The agent's API
keys are kept in the keychain too.

## iPad and iPhone

> [!NOTE]
> **Unreleased.** Listing multiple folders in the sidebar alongside the app's
> own `Ganymede` folder (**Add Folder…** and **Remove Folder**) is available
> only from a build of `main` (HEAD), not in the latest release; the release
> opens one folder at a time.

### Notebooks and kernels

- The sidebar always shows the app's own **Ganymede** folder (shown in the
  Files app under On My iPad or On My iPhone, where the bundled examples live)
  alongside any folders you add with **Add Folder…** (iCloud Drive, local, or
  SMB folders all work). Added folders are saved as bookmarks and stay in the
  sidebar across launches; remove any added folder from its section menu
  without touching its files on disk (removing a folder stops kernels running
  in it, saves unsaved edits in open notebooks from that folder first, and
  asks Keep Editing, Download a Copy, or Remove Without Saving if saving fails
  or times out). The app's own **Ganymede**
  folder stays in the sidebar and cannot be removed.
- iOS does not let an app start kernel processes, so the app runs its
  own kernels inside the app: cdp-kernel's TypeScript kernel (whose cells
  get the [device API](device.md)) and Pyodide's Python kernel (with
  `numpy`, `pandas`, `matplotlib`, and `ipywidgets` bundled offline). For
  other kernels, add a remote in Settings with the URL and token of
  another Jupyter or Ganymede server (for example
  `ganymede serve --ip 0.0.0.0` on your Mac; see its
  [Security](https://ganymede-server.com/docs/security) page for reaching
  it safely). Either way, notebooks stay on the device.

  > [!NOTE]
  > **Unreleased.** The in-app Python (Pyodide) kernel on iPad and iPhone
  > is available only from a build of `main` (HEAD); the latest release runs
  > cdp-kernel's TypeScript kernel alone.

### iPad

- The sidebar, toolbar and key commands are the app's own, as on the
  Mac; the page shows just the notebook. The sidebar is tinted warm cream
  in light mode and navy in dark mode, with the Ganymede mark and wordmark
  at the top and a touch-sized capsule for its six navigator tabs (`⌘1` to
  `⌘7` with a keyboard, with `⌘4` also opening Find): **Files**, **Find**,
  **Running** (kernels and the panel's terminals, with an orange count
  badge), **Recents**, **Journals** and **Reference**
  ([Connected machines](#connected-machines)). It hides in portrait and
  narrow Split View (under 600 points wide) and comes back with the
  sidebar button or a swipe from the edge, reflowing the page to full
  width.

  > [!NOTE]
  > **Unreleased.** Replacing the iPad sidebar's separate Search and
  > Outline tabs (and its bottom outline card) with one Find tab matching
  > the Mac is available only from a build of `main` (HEAD), not in the
  > latest release.

- **Files** lists **Ganymede** and each folder you added as its own section tree;
  tap a folder to expand or collapse it, use a section's `⋯` menu (or
  long-press) to make a notebook or folder there or remove an added folder,
  and tap **Add Folder…** at the bottom of the list (or in the `+` and `⋯`
  menus) to add another folder. Long-press any item to rename, duplicate or
  delete it, or make a notebook or folder in it. A dot marks notebooks whose
  kernel is running, and the open row carries a quiet neutral highlight.
- **Find** (`⌘2`, `⌘4`, or `⌘⇧F` to focus the field) combines the notebook
  outline and search in one tab, matching the Mac. While the field is empty
  it lists the open notebook's headings, indented by level with the current
  section highlighted; tap one to jump to its cell (in portrait the sidebar
  then gets out of the way). Type a query to list matching cells in the
  open notebook and matching files across your mounted folders (or, switched
  on, in what notebooks say). In **Running**, swipe or long-press a kernel
  to shut it down.

  With a hardware keyboard, the Files tab takes the Mac's keys: ↑ and ↓
  move the selection, → and ← expand and collapse the selected folder,
  ← on a file or a collapsed folder selects the folder holding it (at
  the top level it does nothing), and Return opens the selected file or toggles the selected folder. Tapping
  a notebook or data file gives the keyboard to the page.

- **Reference** (`⌘7`) lists the bundled cell API reference's pages and
  their entries, with a filter at its top, replacing the sidebar's list
  while it shows. Tap a page or an entry and the reference opens in a tab
  of the main view beside your notebooks, scrolled to it; tapping another
  retargets that same tab rather than opening a second, and the index
  stays in the sidebar. The reference is read in the tab, never in the
  sidebar, and works offline.

  > [!NOTE]
  > **Unreleased.** The sidebar's Reference tab and the reference tab are
  > available only from a build of `main` (HEAD), not in the latest release.

- Above the workspace sits a touch tab strip for open notebooks, DuckDB
  consoles, text files, the API reference and connected machines: tapping
  an item in the sidebar opens it as a tab (or focuses it if already open),
  keeping up to
  four live pages warm so switching preserves scroll position, cell focus,
  undo history, unsaved edits and outputs while older clean background tabs
  hibernate automatically under pool limits or memory warnings. The active
  tab joins the page with a 1.5pt colored top edge (orange for notebooks,
  consoles and text files, blue for connected machines) and shows a close
  (`×`) button; with a trackpad or mouse, `×` also appears on hover, and
  long-pressing any tab offers **Close Tab** and **Close Other Tabs**
  (prompting before discarding unsaved edits). A trailing **+** menu opens
  a new notebook, DuckDB console, blank tab or connected machine. Under 600
  points wide in Split View, extra tabs fold into a **+N tabs ⌄** menu right
  beside the active tab.

- The navigation bar matches the page surface and shows the notebook's
  display title (`metadata.title`, first level-1 heading, or file name
  without its date) beside a **kernel chip** (`dot · language · runs on`,
  such as `TypeScript · Studio Mac`). At full width, a compact save note
  appears under the title when there is something to say (`Edited`,
  `Saving`, `Offline edits`, `Save unconfirmed`, `Save needs attention`,
  `Read-only`, or `Locked: changed on disk`), highlighting warning states
  in red; tapping the chip opens the file path, save state, warning
  details (with **Retry Save** or **Review Recovery Copies…** where
  applicable), kernel version, kernel switcher and Where Kernels Run. At full
  width the trailing controls stay in a fixed order: Trust and Notebook
  Access while they apply, **Notebook | Journal** (for journals or while
  the journal view is showing), the orange **Run**
  capsule (Run, Run menu and Interrupt), Share, **⋯** (journal toggle,
  cell insertion and type, Save, Rename…, Shut Down Other Kernels,
  Close Tab, Terminals, Terminal Panel, Fill the Screen, Add Folder…,
  Keyboard Shortcuts and Settings), and the inspector button while a
  notebook is open. In narrow Split View under 600 points wide,
  the kernel chip shrinks to its status dot (VoiceOver still reads the
  full status) with Run inside its menu, while **Notebook | Journal**
  (when applicable) and the inspector button stay visible and Share moves into **⋯**. With
  a keyboard, hold ⌘ to see the commands: New Notebook ⌘N, New Tab ⌘T,
  Close Tab ⌘W, Select Next/Previous Tab ⌃Tab / ⌃⇧Tab, Save ⌘S, Run
  All ⇧⌘↩, Interrupt ⌘., Find ⌘F, Show/Hide Inspector ⌥⌘0, Settings ⌘,.

  > [!NOTE]
  > **Unreleased.** The `Saving`, `Offline edits`, and `Save unconfirmed`
  > states, red warning emphasis for non-locked save warnings under the
  > title, the save state, warning details, **Retry Save**, and
  > **Review Recovery Copies…** items in the iPad kernel chip menu, and the
  > multi-WebView iPad tab strip (with close buttons, **+** menu, text file
  > tabs, and tab shortcuts) are available only from a build of `main`
  > (HEAD), not in the latest release.

- On the iPad, the Command Palette also lists the iPad menu's commands that
  it doesn't list itself, such as New Tab, Close Tab, Select Next Tab,
  Show or Hide Terminal Panel, Fill Screen, Bigger Code Font and API
  Reference, each with its menu key, if it has one. A row says what its menu item says
  now, is dimmed when the item is, and does what the item does.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

- Text files open as sibling tabs alongside notebooks (showing **Save** in
  the toolbar and prompting to save if closed with unsaved edits).
- Terminals open in a bottom panel under the notebook, as tabs: drag its
  handle to resize it, use its arrows to have it fill the screen and
  back, and hide it with its chevron, the toolbar's panel button or
  `` ⌃` ``; hidden, its shells keep running. The toolbar's Fill the
  Screen hides the sidebar, panel and inspector until it is tapped again.

#### Inspector

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. That includes the palette's Show Inspector / Hide
> Inspector entries.

The iPad inspector, toggled from the trailing toolbar button, View ›
Show/Hide Inspector (`⌥⌘0`), or Command Palette's **Show Inspector** /
**Hide Inspector**, **Show or Hide Variables** or **Show or Hide Agent** (the
last two toggle the native inspector on their tabs instead of opening a
separate web panel), has two tabs:
**Variables** (compact single-line rows with syntax-tinted values, count
badges, inline 50-item paging, Focus drill-in breadcrumbs, filter/sort
controls with a sticky `ƒ` functions toggle (off by default), pinned
watch expressions, a capability-gated read-only expression bar, and
**Open in Modal** via context menu or breadcrumb/eval expand button —
automatically dismissing the portrait sheet or exiting column fill so the
Table/Tree/Raw viewer is immediately visible — from a kernel
that speaks the debugger protocol or advertises `variable_inspector`,
including in-app Python via Pyodide) and **Agent** (the optional
built-in agent, off by default in Settings › Agent until turned on,
letting you chat about the open notebook, inspect workspace files, review
inline **Accept / Reject** proposals for cell edits, and approve kernel
execution, server shell commands, or workspace file writes).

- **Landscape (wide):** opens as a trailing column beside the notebook
  whenever the scene is regular width, wider than tall, and has room for
  both the notebook and inspector (`>= 580` points in the detail area).
  Drag its leading handle to resize it, or tap its arrows button to fill
  the screen (hiding the sidebar, notebook and bottom panel) and back.
- **Portrait or narrow Split View:** opens as a resizable sheet
  (half-height or full-height, with an expand button and Done) so the
  notebook is never squeezed. Rotating between landscape and portrait
  moves the inspector between column and sheet while keeping its open
  state and selected tab, and clears column fill cleanly.
- Like the Mac, the inspector only appears while a notebook is open (not
  on the start screen, a data file, a DuckDB console or a text editor);
  your choice to show it, its tab and its column width are kept per
  scene, and variable and agent updates pause whenever the notebook or
  bottom panel fills the screen over the inspector.

#### Zen mode

View › Enter Zen Mode (`⌃⌘Z`) and View › Hide Toolbar (`⌥⌘T`) in the iPadOS
menu bar, and the palette's **Enter Zen Mode** and **Hide Toolbar**, work as
on the Mac: Zen mode hides the sidebar column, the inspector, the panel and
the toolbar (the navigation bar), and Exit Zen Mode brings back the layout
from before, including a filled screen, keeping a panel you opened in Zen
mode. Zen mode keeps the sidebar column hidden when the window is resized or
rotated, and Exit Zen Mode gives the column back to the system, which hides
it in portrait and narrow Split View as usual. The iPad has no status bar, so the setting for it is
on the Mac only. Zen mode is per scene and isn't kept across launches.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

### iPhone

The first screen lists **Ganymede** and each folder you added as its own
section, with the same long-press actions, **Add Folder…**, per-folder
**Remove Folder**, and Running section as the iPad's sidebar, plus the
terminal, Settings and folder buttons. Tapping a notebook opens it, and
tapping a folder expands or collapses it; swipe from the left edge or tap Back
to return to the list.

- **Header:** The navigation bar shows the notebook's display title
  (`metadata.title`, else the first level-1 heading, else the file name
  without a leading date prefix), with a compact save note when edited,
  saving, offline, unconfirmed, read-only, needing attention, or locked,
  and the **⋯** menu at the top right keeping every
  action (View as Journal / Open as Notebook, Insert Code or Markdown
  Cell, Cell Type, Shut Down Other Kernels, Save, Rename…, Share, Trust
  Notebook, Notebook Access…, Keyboard Shortcuts and Settings). Under it,
  a subtle navy-to-orange gradient strip holds the compact **kernel
  chip** (`● TS · This iPhone` or `Studio Mac`, opening the file path,
  save state, warning details and any recovery or retry action,
  kernel version, kernel switcher and Where Kernels Run, with VoiceOver
  reading the full status line) beside the **Notebook | Journal**
  switcher (shown for journals or while the journal view is showing).

  > [!NOTE]
  > **Unreleased.** The `Saving`, `Offline edits`, and `Save unconfirmed`
  > states, along with warning details, **Retry Save**, and **Review
  > Recovery Copies…** in the kernel chip menu, are available only from a
  > build of `main` (HEAD), not in the latest release.

- **API Reference:** The first screen's Help section has an API Reference
  row that pushes the bundled reference's index, with its filter and
  pages; tap a page or an entry and it opens as a screen, scrolled to it,
  with the system back button returning to the index. Settings > Help >
  API Reference closes Settings and pushes the reference's first page. It
  is read in the main view, never in a sheet or the list, and works
  offline.

  > [!NOTE]
  > **Unreleased.** The iPhone's API Reference index and reference screens
  > are available only from a build of `main` (HEAD), not in the latest
  > release.

- **Floating glass bottom bar:** In Notebook mode, one floating glass
  capsule holds the **Outline** button, a **`< 3 / 14 >` cell stepper**
  (stepping cells with previous/next buttons and showing the current
  section name), an inline **Interrupt** button while the kernel is
  running, and one orange **Run** pill (tap to run the selected cell,
  hold for Run All, Run with Parameters…, Clear All Outputs, Restart
  Kernel and Restart & Run All). In Journal mode, the bar switches to a
  compact **section navigation bar** (`Section 2 of 6 · <heading>`) that
  opens the Outline sheet without obscuring the journal composer.
- **Outline sheet:** Tapping the Outline button, the stepper readout, or
  the Journal section bar opens a sheet with `"Outline"`, a **`Run all
▾`** menu, a progress summary (`14 cells · 12 ran · kernel idle`),
  numbered section rows with accessible status dots (blue for ran,
  orange with highlight for current, muted for not run — tap any row to
  jump to that section), and **`+ Code`** / **`+ Text`** buttons at the
  foot.

Terminals and text files cover the screen.

### On both

- **Settings** (the gear button, ⌘, with a keyboard, or Settings in the ⋯
  menu) is one screen: where kernels run, the remotes, the SSH key,
  Appearance (theme, appearance, and code and Markdown fonts), the optional
  agent (on or off,
  provider, model, API key and a test), Device permissions and switches,
  Spotlight indexing, Link Folders, crash reports, Help, and, with a
  keyboard attached, the notebook's keyboard shortcuts, listed and rebound
  in place. The API key goes to the Keychain. The page's own Settings,
  Keyboard Shortcuts and Connect open this screen.
- **Shortcuts**:

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

  The Shortcuts app, Spotlight and Siri expose Ganymede's full set of
  notebook actions (`Open Notebook`, `New Notebook`, `Run Notebook`,
  `Run Notebook with Parameters`, `Run Cell`, `Get Notebook Outputs`,
  `Control Notebook Kernel` and `List Notebooks`), matching the
  [Mac's Shortcuts actions](#shortcuts). The Notebook picker lists
  recently opened notebooks (persisted across launches) plus notebooks
  across **Ganymede**, every folder in your sidebar, and any
  folder granted in Settings › Link Folders. `Open Notebook` opens
  Ganymede in the foreground (opening directly when the notebook is in
  any mounted folder, asking to add a Link Folder to your sidebar
  without restarting if it isn't mounted yet, and triggering downloads
  for evicted iCloud Drive files). All server-backed actions —
  `New Notebook`, `Run Notebook`, `Run Notebook with Parameters`, `Run Cell`,
  `Get Notebook Outputs`, `Control Notebook Kernel` and `List Notebooks`
  — operate on files inside any folder mounted in your sidebar.
  Because iOS stops an in-app kernel shortly after suspending the app,
  `Run Notebook`, `Run Notebook with Parameters`, `Run Cell` and
  `Control Notebook Kernel` bring Ganymede to the foreground when
  running on this device (or targeting an in-app kernel, TypeScript or
  Python), and run in the background without switching apps when kernels
  run on a configured remote server (Settings › Remotes). First-run
  confirmations use a native Shortcuts choice prompt (**Run Once**,
  **Always Allow**, **Cancel**), and kept permissions can be reviewed or
  revoked under Settings › Shortcuts Permissions.

  > [!NOTE]
  > **Unreleased.** Running in-app Python (Pyodide) notebooks through iPad
  > and iPhone Shortcuts is available only from a build of `main` (HEAD),
  > not in the latest release.

- **Links**: other apps can open a notebook with a `ganymede://open`
  link, in any folder in your sidebar or one you granted in
  Settings › Link Folders; see [Links](#links).

- **Themes and appearance**: Settings > Appearance, with the same curated
  themes (**Ganymede**, **Tahoe**, **Solarized**, **Nord**) and
  **System** / **Light** / **Dark** override as on the Mac, applied to both
  notebook pages and iPad/iPhone chrome.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

- **Code font**: Settings > Appearance, with the same fonts and choices
  as on the Mac. With a keyboard, ⌘+, ⌘− and ⌘0 change the size. On a touch
  screen a cell being edited stays at 16 points or more, so iOS doesn't
  zoom the page.
- **Help**: On the iPad, Settings > Help > API Reference and Help > API
  Reference in the menu bar open the bundled cell API reference in a tab
  beside your notebooks, offline and synced with your chosen theme and
  appearance, as on the Mac: they select the scene's reference tab, or open
  one at the reference's first page. Every example in the reference has a Copy
  button, which puts its code on the clipboard, and an Insert into notebook
  button, which adds a code cell below the active cell of the most recently
  used awake TypeScript notebook tab in that scene and switches to it. Insert
  is disabled when there is no such tab, in a second iPad window's reference
  sheet, and on the iPhone for now (#1211). On the iPhone, the first screen's
  Help section and Settings > Help > API Reference open the reference as a
  screen from the main list: Settings closes first, the list's row pushes
  the index and Settings pushes the reference's first page, with the system
  back button returning. The other links
  under Settings > Help and the iPad Help menu open ganymede-server.com, its
  docs and this page in Safari.

  > [!NOTE]
  > **Unreleased.** Settings > Help > API Reference, the iPhone's reference
  > screens, the iPad menu bar's
  > Help > API Reference and the reference tab are available only from a
  > build of `main` (HEAD), not in the latest release.

  > [!NOTE]
  > **Unreleased.** The Copy and Insert buttons on the reference's examples
  > are available only from a build of `main` (HEAD), not in the latest
  > release.

- **Terminals**: the terminal button opens a shell on a remote, over SSH
  or on its server's terminals. SSH signs in with an ed25519 key the app
  generates or imports (Settings > SSH key; copy the public key into
  `~/.ssh/authorized_keys` on the remote) and trusts the host key the
  first time, refusing it if it changes later. iOS drops the connection
  soon after the app goes to the background; the terminal then offers to
  reconnect. Hosts running Tailscale SSH need no key; see
  [Tailscale SSH](#tailscale-ssh).
- **Data files** (CSV, TSV, JSON, Parquet) open in the page, as on the
  Mac ([Data files](#data-files)); Open as Text opens the editor.
- **Text files** open in an editor with the same highlighting, line
  numbers, auto-indent and pairing as on the Mac. Edits are saved when
  the app goes to the background, since iOS may close the editor there.
- **Example notebooks**: Open Example Notebooks, in the folder list's +
  menu (and the File menu with a keyboard), copies TypeScript notebooks that show
  APIs, charts, DuckDB, generative art, widgets, UI frameworks and the `device`
  API into a new `Examples` folder. The Mac has it in the File menu too.
  The app's own folder (On My iPhone or On My iPad › Ganymede) gets a copy
  on first launch, or the first launch after updating, so the examples are
  in the sidebar from the start; not a folder you picked, and a deleted
  `Examples` folder stays deleted.

- **Run Script on Device** (Shortcuts, Mac too; experimental, off until
  Settings › Device › Run Scripts from Shortcuts): runs a recent notebook
  picked from the action's **Notebook** parameter, or a `.ts`, `.js` or
  `.ipynb` file passed to **Script**, on this device with no window and no
  kernel, on JavaScriptCore. The action's text, link and files are
  `device.input`; it returns a Script Output with the text, typed URL and
  files the script hands to `device.output()` (or its top-level `return`
  value as text when it doesn't call `device.output()`). It can't show a
  prompt, so a `device` call that needs a permission works only if that
  notebook was allowed with Always; a file Shortcuts passes as a copy with
  no location is keyed by its SHA-256 content hash (`shortcuts/<sha256>`)
  so two scripts with the same name never collide, and gets no pre-existing
  permissions. No imports, and `fetch` streams responses up to 16 MiB,
  cancelling immediately if a response body's `Content-Length` or received
  bytes cross the cap. Evaluation runs off the main thread so the time limit (30 seconds by
  default, 60 at most) stops waiting without freezing the app even on a
  loop that never yields, though JavaScriptCore has no public API to
  interrupt a tight loop on its worker thread.

  > [!NOTE]
  > **Unreleased.** Returning output files and a typed URL, picking from
  > recent notebooks, off-main-thread evaluation, content-hash keying for
  > locationless copies, and the streamed 16 MiB `fetch` cap are available
  > only from a build of `main` (HEAD), not in the latest release.

- **Run a Notebook** (the share sheet, Mac too; experimental, off until
  Settings › Device › Run Notebooks from the Share Sheet): runs one of the
  notebooks added under that switch on what you share, with no window:
  the first text and link, and files and images up to 16 MiB together, as
  `device.input`. It shows what the notebook hands to `device.output()`
  (or its `return` value) and hands that back to the app you shared from.
  It runs a copy that Ganymede refreshes when you save the notebook in the
  app, and whose path follows renames and folder moves in the app so kept
  answers carry over; if you edit the file outside the app, add it again to
  update it. As with Run Script on Device, it can't show a prompt, so a
  permissioned call works only if the notebook was allowed with Always;
  location, maps, motion, contacts, reminders, calendar, vision and secrets
  are the namespaces it has. The time limit is 20 seconds, and on iPhone
  and iPad a run stops waiting early if the extension runs low on memory
  (as with the time limit, JavaScriptCore has no public API to interrupt a
  tight loop on its worker thread).

  > [!NOTE]
  > **Unreleased.** `device.calendar`, `device.maps`, `device.vision` and
  > `device.secrets` in the share sheet, automatic copy refresh on save,
  > path tracking across renames and moves, `UIImage`/`NSImage` encoding,
  > size-checked temporary file loading, and the iOS low-memory guard are
  > available only from a build of `main` (HEAD), not in the latest release
  > (in the latest release, add a notebook again to update its copy).

- **Notebook widgets** (home screen, iPhone/iPad lock screen, and desktop on
  Mac; experimental, off until Settings › Device › Notebook Widgets): a cell
  publishes what a widget shows with
  `device.widget.update(kind, { title, rows, tint, sparkline })`, and
  the Ganymede widget, edited to pick that notebook and kind, shows the
  last content published. On iOS, lock screen accessory widgets
  (`.accessoryRectangular` for a compact title and top two rows, and
  `.accessoryInline` for a single-line summary) are also supported. Tapping a
  widget opens that notebook; tapping a widget while Notebook Widgets are off
  opens Settings › Device (`ganymede://settings?tab=device`). Deleting or
  trashing a notebook (or a folder holding it) removes its published widget
  entries and background-refresh copy, renaming moves them to the new path
  in the Edit Widget picker (already-placed widgets show the missing state
  until re-picked at the new path), and missing notebooks are pruned when
  Ganymede returns to the foreground or Settings › Device opens.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release: lock screen accessory widget families, tapping a
  > disabled widget to open Settings › Device, automatic deleted-notebook
  > cleanup, and opt-in background refresh.

  By default a widget shows only what a run last published and never runs
  code on its own. To opt a widget into headless background refresh, add a
  copy of the notebook under Settings › Device › Notebook Widgets and turn on
  **Refresh in Background** (with your chosen interval) in Edit Widget. The
  widget extension runs that App Group copy in the headless `ScriptRunner`
  with a 10-second time limit and the same "Always only" permission ledger
  rule as the share sheet (location, motion, contacts, reminders, secrets and
  `device.widget.update`); add the notebook again in Settings to update its
  copy. The switch applies at once, including to notebooks already open:
  while it is off, `device.widget.update` fails `unavailable` and background
  refresh does not run.

- **Notebook Access…** (Kernel menu on the Mac, the ⋯ menu on the iPad
  and iPhone, and the Command Palette) sets what a notebook's cells may
  ask the server for through `jupyter.host()`: the notebooks they may
  read, whether they may edit their own cells, and the notebooks they
  may run. Each follows the server's default until you set it for this
  notebook. A notebook that lists what it wants in its metadata
  (`ganymede.host.wants`) shows that at the top; asking grants nothing.
  It needs a Ganymede server with `/api/host/grants`.

  While a notebook asks for something its grant doesn't give, the
  toolbar shows Notebook Access (a padlock), naming what it asks
  for; the button goes once the grant covers it.

  On the Mac, where the app's server serves the whole disk, the default
  for reads is the folders under Settings › General › Spotlight: with
  none there, a notebook may read only itself. Adding or removing a
  folder restarts the server and its kernels. On the iPad and iPhone
  the default is the notebook folder.

- **Downloads** open the share sheet, where Save to Files keeps them.
- In the background iOS may stop the app's server; back in the
  foreground the app restarts it if it stopped answering.

- Unsaved notebook edits save when going to the background and before
  switching between this device and a connected machine (including links
  and Spotlight); if a pre-switch save fails or times out, the app asks
  Keep Editing, Download a Copy, or Switch Without Saving before leaving
  the page.

### Tailscale SSH

On iPad and iPhone, a host running
[Tailscale SSH](https://tailscale.com/kb/1193/tailscale-ssh) signs you in
by your tailnet login, with no key: the app asks for that first, then
offers its key. If the host refuses, check the tailnet's SSH policy as
well as `authorized_keys`.

In Tailscale SSH's check mode, the terminal shows Tailscale's message and
link. Tap the link, approve in the browser, and the sign-in goes on; the
app waits up to 5 minutes. Approving on the same iPhone or iPad sends the
app to the background, which can drop the connection: if the terminal
says it disconnected, reconnect, and Tailscale lets you in without
asking again for its check period.

## Connected machines

A connected machine is another computer running `ganymede serve`: a Mac
mini, a laptop, a cloud box where an agent keeps a journal. Its files, its
live notebooks and its kernels open in the app next to this device's. Each
remote in Settings > Remotes that has a server URL or an SSH tunnel is a
machine; a remote with only SSH (and the tunnel off) stays in Settings for
shells.

### Connecting over an SSH tunnel

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

In Settings > Remotes, any remote with **Connect with SSH** on can turn on
**Connect machine over SSH tunnel** to reach a machine's loopback
`ganymede serve` without exposing it on the network or typing a URL or
token:

- **Automatic port and token discovery.** Over the same SSH session,
  Ganymede runs `ganymede info --json` and inspects live `jpserver-*.json`
  entries in the remote's Jupyter runtime directory, verifies that the
  discovered server listens on loopback (`127.0.0.1`, `localhost`, or
  `::1`), opens a local port forward bound strictly to `127.0.0.1` on an
  ephemeral port, and mounts `http://127.0.0.1:<port>` under
  `/machines/{id}/` with the discovered token kept in memory only (never
  written to defaults, the keychain, logs, or the web page).
- **Optional auto-start.** Turn on **Start ganymede serve if not running**
  to launch `ganymede serve --ip 127.0.0.1 --port 0` detached over SSH
  (scoping `--root-dir` to the remote's configured Start folder when that
  directory exists) and poll until the server is ready.
- **Reconnect with backoff.** When the SSH connection drops (or the remote
  `ganymede serve` restarts on a new port), Ganymede unmounts the machine
  before closing the local listener so open notebooks go read-only with the
  `Reconnecting…` banner, then reconnects with capped exponential backoff
  (1s up to 30s), re-reading the remote port and token on each reconnect.
- **Mac, iPad and iPhone.** The Mac app uses `/usr/bin/ssh` in ControlMaster
  mode (so `~/.ssh/config`, the SSH agent, `ProxyJump`, and `known_hosts`
  apply). The iPad and iPhone app reuses its in-process `swift-nio-ssh`
  client with the app's keychain ed25519 key (or Tailscale SSH) and TOFU
  host-key store, tearing down active forwards when the app goes to the
  background (after saving open notebook edits) and reconnecting when it
  returns to the foreground.

### Standard Jupyter servers

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

A connected machine can also run a standard `jupyter_server` instead of
`ganymede serve`, authenticated with a token (`Authorization: token`):

- **Capability detection in Settings › Remotes.** On Mac, iPad and iPhone,
  Settings › Remotes probes each machine with lightweight, read-only GET
  requests (honoring custom base paths, tokens, and connected SSH tunnels,
  never following HTTP redirects) and labels it **Ganymede** or **Jupyter
  Server**. Opening **Edit** shows the detected server kind and whether
  live editing, journals, and kernel memory usage are available, with a
  **Check Server** / **Check Again** button.
- **Graceful degradation.** Without `jupyter-collaboration`, notebooks
  open and save directly through the contents API with a quiet notice in
  the notebook pane and a note in Settings › Remotes. Without Ganymede's
  rooms list (`/api/collaboration/rooms`), the native **Journals** tab
  says journals aren't available on that server and stops polling. Without
  `jupyter-resource-usage`, kernel memory is omitted quietly in the
  Running list, kernel popover, and status bar.

### Places and windows

- **Places.** On the Mac and iPad the top of the sidebar names the place
  you are in, with a dot for reachable or offline, and lists the others.
  On the iPhone the folder list starts with a Places section. Picking a
  machine opens it in its own window (a new tab on the Mac); windows are
  independent, so one can show the Mac mini while another shows this Mac.
  On the iPad and iPhone the scene shows one place at a time: the
  machine's sidebar has the switcher back to this device.
- **Start folder.** A remote with a server URL has an optional **Start
  folder** in Settings > Remotes (Edit), naming a folder relative to the
  server's root; leave it empty for the server root. Opening that
  machine starts its Files tab at that folder on Mac, iPad and iPhone,
  and you can still step up to parent folders and back to `/` from the
  back button next to the section title. If the folder is missing or not
  a directory on the server, the app falls back to `/` and shows a
  notice saying the start folder wasn't found.

- **This Mac's own server.** A remote whose server is this Mac's own
  Ganymede — the app's bundled `ganymede serve`, started by hand or in the
  background — is listed with the machines and wears a "This Mac" badge,
  and its windows are this Mac's: the permission ledger, the device API,
  your name, app links and Shortcuts all work as in a local window, and
  its notebooks are the ones Open Recent and Spotlight keep. The app
  decides this from the server's process and signature, not its address
  alone: it must be the app's own bundled helper, of the app's own
  version, listening on `127.0.0.1` or `::1` — the literal, not a name,
  and not a bind to every interface — and the remote must use that same
  address. A `cargo install` or Homebrew `ganymede`, any other program
  listening on a loopback port, and a server started with `--ip 0.0.0.0`
  stay ordinary machines. A copy of the app that isn't signed with its team
  (a debug build) never counts a server as its own. The check is made
  before the window's page loads, and a window that becomes a This Mac
  window takes it on its next load. When the server goes away the window
  stops being one at once, without reloading the page, so unsaved edits
  stay: the ledger and the kernel relay are taken away, the device API is
  kept only if the remote's "Let this machine's notebooks use this device"
  is on, and its notebook is then read through the mount like any
  machine's.

  When a machine window's server is on a loopback address (`127.0.0.1`,
  `::1`, or `localhost`) and fails one of these checks, the window shows a
  one-line notice at the top naming the failed check and what to do — for
  example, a version mismatch, a server listening on every interface
  (`--ip 0.0.0.0`), a remote URL using `localhost` instead of the literal
  address, or an unsigned build. A server on another computer shows no
  notice, and the notice goes away once the server passes and the window
  is upgraded to This Mac.

- **A machine's window** (the app's native sidebar and toolbar on the
  Mac, iPad and iPhone alike) has Files, Find, Running and Journals on
  both Mac and iPad. Its tab
  and title carry the machine's name ("Orbits · m4mini"). A notebook
  opens live in the machine's room, on the machine's kernels, and saves
  there; Running lists the machine's kernels. Recents are the machine's
  own: the same path on this device and on a machine stay apart.

  > [!NOTE]
  > **Unreleased.** On iPad, the combined Find tab for connected machines
  > (replacing separate Search and Outline tabs) is available only from a
  > build of `main` (HEAD), not in the latest release.

- **Journals** lists the notebooks an agent is in on that machine now, or
  last changed: the agent's name, "running" while it is there, otherwise
  when it last wrote. Picking one opens the notebook. It needs a Ganymede
  server that lists open rooms (ganymede#893); a standard Jupyter server
  or older Ganymede says journals aren't available on that server.
  On the Mac this is the native sidebar's Journals tab.
- **Your name.** With each edit you make in a machine's notebook, your
  Mac account's name goes to that machine's rooms, so the agents and
  other people there see who edited: `changed by "Thomas"` rather than
  `by "a person"`. It is on for each machine by default, since these
  are machines you linked yourself. "Show my name in this machine's
  notebooks", in the machine's editor (Settings > Remotes, Edit),
  turns it off; an open notebook of that machine reloads in place, and
  your edits there show as "a person". A machine that lets you in by
  your tailnet login credits your edits to that login whatever this
  setting says.
  iPad and iPhone send no name either way.
- **The device API.** A machine's notebooks get no `device` of this one
  by default. "Let this machine's notebooks use this device", in the
  machine's editor (Settings > Remotes, Edit), turns it on for that
  machine, and it applies to that machine's windows opened after the
  change. With it on, a cell on the machine's kernels may call the
  remote methods ([Device API](device.md#from-a-connected-machine)),
  answered by this device: every dialog it raises says where the cell
  runs ("A cell on m4mini asks to use this device."), a picker, share,
  save or preview asks first with Continue and Cancel ("A cell on
  m4mini asks to use this device. It wants to pick files."), and a
  clipboard read always asks first ("m4mini asks to read your
  clipboard."). This device's permission ledger and Shortcuts stay its
  own windows': the ledger keeps notebooks by their path on this device.

- **When a machine stops answering,** its open notebooks turn read-only
  and a banner reads "_machine_ went offline · Reconnecting…". They are
  editable again when it is back. There is no offline editing.
- **Kernels a machine runs elsewhere.** A machine's server can itself run
  kernels on a remote. Those kernels carry that remote's name ("Python 3 ·
  workmbp"), and while it isn't answering the line names the machine whose
  kernels they are too: "m4mini runs kernels on workmbp, which isn't
  answering". Needs Ganymede v0.18.0 or later on the machine.

- **Notebook Access** works in a machine's window and edits that machine's
  settings: the grant's paths and defaults are the machine's API paths and
  its `[host]` defaults, and nothing on this Mac changes. Any machine
  running Ganymede v0.15.0 or later serves a notebook's grants already,
  and this app's server forwards `api/host/grants` to it from Ganymede
  v0.18.0 on (`ganymede#973`). A machine's window
  dims Notebook Access while the app checks the open notebook's grant, and
  keeps it dimmed if the check fails. The exception is an app whose server
  has no such route: it answers 404, Notebook Access stays available, and
  the sheet says the app needs a newer version. The padlock stays quiet
  either way.

- **App links** in a machine's notebook name that machine's files.
  `ganymede://open?path=a/b.ipynb` opens `a/b.ipynb` on the machine, in
  the same window. Other app links there are refused with "This link
  names a file on another computer." and nothing happens on this Mac:
  `run`, `new`, `open` with a granted `folder=`, x-callback links, and a
  path that is absolute, `~` or climbs with `..`. Only a click follows
  one: a script's navigation to `ganymede://` is dropped without a word,
  so an output can't make the notice appear. Web links open in the
  browser, as they always did.

- **What a machine's window doesn't get.** The Shortcuts bridge and this
  device's permission ledger are for this device's windows only, and the
  device API is off until the machine's setting says otherwise (above).
  The Kernel Log tab is in this device's window only: a machine's kernel
  runs on the machine, and this Mac's server keeps no log of it. Neither
  Spotlight, File > Open Recent nor the Recents list in the app's sidebar
  include a machine's notebooks.

On the Mac a machine's window is the app's native window: the same
sidebar as this Mac's (Files, Find, Running and Journals), toolbar,
inspector, menus and tabs as for this Mac, listing the machine's files.
Open, New Notebook, New Folder and Rename work on the machine's files.
When the machine stops answering, the Files tab shows "_machine_ is
offline. Reconnecting…" instead of an error per folder, the sidebar's New
Notebook, New Folder, Rename, Duplicate and Delete are dimmed, and the
folders list again once it answers. When it doesn't answer, a failed file
operation says "_machine_ didn't answer" (or "_machine_ isn't connected to
this Mac" when it isn't connected).
Delete removes a machine's file for good (its server keeps no Trash), so
it always asks first. The title is the notebook or folder, with the kernel's
button beside it and the save part under the title for a notebook, and with
no notebook open the subtitle reads "on _machine_". A machine's text file
opens in the app's editor as this Mac's do, read and saved through the
machine's mount: its window's title is the file and the machine
("notes.md · m4mini"), and the same path on this Mac and on the machine are
two editors. These work
on this Mac's disk, so a machine's window doesn't have them: Show in
Finder, Duplicate on a folder (a machine copies files only), the Recents
tab, File > Open Recent. File > New Tab and New Window
open on the same machine, not on this Mac. Kernel > Advanced
and Runs On in the kernel popover set where this Mac's kernels run, so a
machine's window hides them; File > New Terminal, New Terminal Tab and
the panel's New Terminal start a shell on the machine, each in the folder
of the notebook the window shows, else the folder the window shows, both
paths on the machine, so it works on the files the window lists: New
Terminal Tab in a tab of its own, the others in the panel (New Terminal On
still works). The
sidebar's place menu shows the machine as the current place, and picking
another opens its window. Its Journals tab lists that machine's journals.

The iPad and iPhone show a machine the same way: the app's own sidebar,
toolbar and notebook screen in place of the machine page's, listing the
machine's files, with the same offline line, dimmed file operations,
error words and Delete that always asks. The iPad's sidebar has the
same tabs as this device's, all but Recents, with Journals for the
machine too, and the iPhone's list a Journals section when there are
journals. The scene shows one place at a time: the place menu (the iPad) or
the Places section (the iPhone) switches to this device or another
machine, and loads that place's page. A machine's scene has terminals, in
its panel, on the machine: the terminal button adds one there and the
Running tab lists the panel's, as on this device. It has no Recents, Open
Example Notebooks, New DuckDB Console, Add Folder…
or kernel location choice. A machine's text file opens in the editor over
the notebook, as this device's do, read and saved through the machine's
mount; switching place closes it, saving on the way, so it is never left
open over another place's notebook.

The app reaches a machine through its own server, which forwards a fixed
list of routes to the machine with the machine's token, so no token is
handed to a page.

> [!NOTE]
> **Unreleased.** The iPad sidebar's Reference tab, on a machine as on this
> device, is available only from a build of `main` (HEAD), not in the latest
> release.

## Type errors

> [!NOTE]
> Needs cdp-kernel 0.13.0 or later: an older kernel doesn't answer, and
> nothing is underlined.

Code cells of a TypeScript or JavaScript kernel underline type errors as
you type, in the Mac, iPad and iPhone apps and in the browser. Pause for
a moment after an edit and the kernel's language service checks the cell
against the cells that ran; hover a mark to see the message and its
TypeScript error number (`TS2322`). Each cell is checked with what the
cells that ran declared, so a name an earlier cell declares is not an
error, nor is importing a package no cell has run yet.

cdp-kernel's kernels answer: Node, Deno and Bun, and the in-app kernel
and the kernel in the browser, with
[the TypeScript the app ships](#typescript-in-the-in-app-kernel). Other
kernels show nothing: other languages, and a cdp-kernel started with
`--no-language-service`. A kernel that can't tell yet (TypeScript is
still loading, or the check took too long) leaves the cell's marks as
they were, and the cell is asked again a few times over the next half
minute, so the marks show once TypeScript has loaded. Marks go when the
kernel restarts or changes, and when the cell becomes Markdown or raw.

**Show or Hide Type Errors** in the Command Palette turns this on or off.
It is on by default, and the app remembers the choice; other windows of
the app follow it. There is no View menu item
for it yet.

## Signatures, definitions and renames

> [!NOTE]
> Needs cdp-kernel 0.14.0 or later: an older kernel doesn't answer, and
> none of this does anything.

Code cells of a TypeScript or JavaScript kernel get three more things from
the kernel's language service, in the Mac, iPad and iPhone apps and in the
browser:

- **Signature help.** Typing `(` or `,` inside a call shows the call's
  signature above the cursor, with the argument you are on marked and its
  documentation. It follows the cursor, and closes on Esc, when the cursor
  leaves the call, or when the cell loses focus.
- **Go to definition.** ⌘-click (Ctrl-click off the Mac) on a name, or F12
  with the cursor in it (by default; you can rebind it in the Shortcuts
  sheet), jumps to where the notebook declares it and
  selects the name there. A name declared outside the notebook, in a
  package or in the runtime, does nothing. In a code cell whose kernel
  answers, ⌘-click (Ctrl-click elsewhere) goes to the definition instead
  of adding a cursor, CodeMirror's usual meaning of it; Alt-drag still
  makes a rectangular selection. Other cells, and the other mouse
  buttons, keep the usual clicks.
- **Rename symbol.** F2 (by default; you can rebind it in the Shortcuts
  sheet) with the cursor in a name asks for the new name;
  Enter renames it, Esc cancels. The declaration and its uses change in
  every cell they are in, as one change per cell, so ⌘Z in a cell takes
  back that cell's part. A rename the kernel refuses (a keyword, a package
  export or global such as `process`, a name no cell declares, a name that
  isn't a valid name) shows the reason in a notice and changes nothing. A
  name that a later cell declares again is a separate variable: rename it
  from that cell.

**Go to Definition** and **Rename Symbol…** are also in the Command
Palette (the second asks for the name there), and in the Mac's and iPad's
Cell menu. They act on the cursor of the active cell.

These work only against a cdp-kernel that answers, the in-app kernel and
the kernel in the browser included; against another kernel, or a
cdp-kernel started with `--no-language-service`, nothing shows and the
keys do nothing. They need no setting: nothing runs
until you press a key or click. A kernel that can't tell yet (TypeScript is
still loading, or the kernel's own time budget for the request ran out)
shows no signature and moves nowhere; a rename then says the service
can't tell. A kernel that doesn't answer at all within 10 seconds is
treated as not answering: the request is dropped, and a rename does
nothing, with no notice. If a cell changes
while the kernel is answering, the answer is dropped, so a rename never
lands on text it wasn't made for.

## TypeScript in the in-app kernel

The in-app kernel (iPad, iPhone, and the Mac's in-app kernel) and the
kernel in the browser get typed completion and tooltips (declared types,
not only runtime values), [type errors](#type-errors), and
[signature help, go to definition and rename](#signatures-definitions-and-renames)
from TypeScript 6, which the app ships for them: TypeScript's own
`typescript.js` and its ES library declarations, 9.7 MB (1.8 MB
compressed). It loads in a Worker of its own the first time a notebook
asks for typed help, which takes a second or so on a Mac (not yet
measured on an iPhone); until then completion offers runtime values.
It works offline, and a browser keeps it after the first load.

What it checks against: the ES libraries and what a cell in a Worker
reaches for (`console`, timers, `fetch`, `URL` and so on), and `jupyter`'s
own types. The DOM's types aren't loaded, since cells run in a Worker. For
imported packages (`npm:`, `jsr:`, bare CDN names and HTTP(S) URLs),
cdp-kernel's language Worker (since 0.17.0) fetches declaration files over HTTP
(from `esm.sh`'s `X-TypeScript-Types` header, direct TypeScript URLs, or
the package's `package.json` on the CDN) and caches them in IndexedDB
(`cdp-kernel-types-v1`) so previously fetched packages stay typed offline;
if a package has no types or fetching fails, it falls back silently to
`any`. TypeScript 6 is the last version that runs in a web page, so syntax
or library types newer than it are unknown here, while the Mac's Node
kernels may use a newer TypeScript.

## Live Markdown preview

A Markdown cell can render as you type, the way Obsidian's live preview
does, in the Mac, iPad and iPhone apps and in the browser. Headings
(including setext underlines), bold and italic, strikethrough, inline
code, links, autolinks and bare URLs, inline images, bullet and ordered
lists, task-list checkboxes, block quotes (with hanging indents for
wrapped list and quote lines), fenced code (with language syntax
highlighting), tables, MathJax math (`$…$` and `$$…$$`), safe inline HTML
and horizontal rules show as they will read, with the Markdown that makes
them hidden. The line, element or block the cursor or selection is in
shows its raw Markdown again, so you can edit it:

- bold, italic, strikethrough, inline code, links, autolinks, inline
  images, inline HTML and inline `$…$` math show raw while the cursor
  touches them;
- a heading, list item, task box, quote line or rule shows raw while the
  cursor is on its line;
- a fenced code block, table or display `$$…$$` math block shows raw
  while the cursor touches any line of it.

The text of the cell doesn't change, so undo, copy, selection and saving
work on the Markdown as written. Running the cell gives the full render,
as before. Inline images resolve `attachment:` images from the cell and
relative paths from the notebook, while blocking unsafe URL schemes such
as `javascript:` or SVG `data:` URIs. The prose follows the Markdown font
in Settings, code the code font, and it follows dark mode.

This is an experiment, off by default. **Show or Hide Live Markdown
Preview** in the Command Palette and **View › Show/Hide Live Markdown
Preview** in the Mac app turn it on or off for every Markdown cell; the
app remembers the choice, and other windows of the app follow it.

## Journal view

A notebook a Claude session keeps through `ganymede mcp` reads better as a
journal than as cells. **View as Journal** shows the open notebook that
way: the toolbar in the browser, View › View as Journal in the Mac app,
the notebook's More menu on the iPad and iPhone, or the Command Palette.
**Open as Notebook** goes back to full editing, in the same live room and on the same kernel.

A notebook marked as a journal (`metadata.ganymede.journal: true`) or
containing cells an agent wrote (`metadata.ganymede.agent`) opens as a
journal; any other opens as a notebook. Your choice for a file holds until
you close the app or page, including when the file is reopened after a
Reload or a server restart, and it goes with the file when you rename or
move it.
While the journal shows, the notebook's run, insert, cell-type and edit
commands (toolbar, Command Palette and keys) are off, because they would act
on cells you can't see. It works in the browser and in the Mac, iPad and iPhone apps,
on a Ganymede server, and there is no setting for it.

The header names which view shows: a **Notebook | Journal** control beside
the title in the browser, in the Mac and iPad apps' toolbars, and in the
iPhone's header strip, shown for journals or while the journal view is
showing (basic notebooks keep **View as Journal** in View, **⋯** and the
Command Palette). On a phone-width browser it shows only in the journal view,
on a row under the status line. Picking the other part switches, keeping your
place by cell, and the ways above still work.

> [!NOTE]
> **Unreleased.** Detecting journals via `metadata.ganymede.journal: true`
> and hiding the header **Notebook | Journal** control on basic notebooks
> are available only from a build of `main` (HEAD), not in the latest
> release.

- **The header** comes first: the notebook's title (its metadata title, else
  the file name), then its kernel, who started it and when (the first agent
  that wrote a cell, and the earliest time an agent did), and the cell count.
  When the notebook was verified to have run from a fresh kernel
  (`metadata.ganymede.clean_run`) in an open room and its cell fingerprint
  still matches, the header also shows a **Ran from a fresh kernel** badge;
  stamps without a matching fingerprint, with an unknown version, or from a
  non-room file read are not shown as current.
- **Who wrote each cell** is in a left column: _Agent ran it_ (with its
  execution count), _Recorded step_, _Agent note_, or _Person_ for a cell
  without agent metadata, with the author and time where the cell has
  them. A cell the agent revised in place has a **rev N** chip; hover it,
  or tap it, to read the earlier sources.
- **Code is folded**, as `▸ first line · N lines`, with its outputs shown;
  click or tap to unfold. Markdown cells are rendered, with their attached
  images. Outputs render
  as in the notebook, from the cell's trust: an HTML output of a cell
  that isn't trusted is sanitized.
- **Following along**: a journal being worked on follows its end, and one
  you read opens where you were. See
  [Where it opens, and following live](#where-it-opens-and-following-live).
- **The status line** names who is in the room ("Only you are here" when
  no one else is) and how long ago someone else last changed the
  notebook; your own edits don't count. It lists the people with
  presence in the room, and the agents working through `ganymede mcp`
  that the server's rooms list names (a server older than 0.14.0
  can't say). When a cell is running, it adds "`<name>` is running cell N",
  naming whoever started the run (`execution_by`, else "Someone").

- **Writing**: the box at the bottom adds your text as a Markdown cell at
  the end (**Add Note**), or as an `@agent` request (**Ask the agent**),
  which `ganymede mcp watch` reports to the agent once the text has
  stayed the same for a few seconds. Above the buttons, a line names the
  agents in the room, or says none is. A note or request is saved in the
  notebook either way. While the notebook stays open, an agent running
  `ganymede mcp watch` on its folder is told about a request, in the room
  or not; a note, or a request after that, waits until an agent reads the
  notebook. Everything else is read-only. On a phone the box is two buttons, as
  [Writing on a phone, and requests](#writing-on-a-phone-and-requests)
  says.
- **Reconnecting…**: when a notebook's room connection drops or is
  resyncing, both the journal view and the notebook view go read-only with a
  reconnecting banner until the connection returns.

### Where it opens, and following live

A journal opens where you would want it, the first of these that applies:

- At the cell you switched from, when you got here from the notebook with
  **View as Journal**. **Open as Notebook** takes the cell at the top of
  the journal back with it and makes it the active cell, so notebook,
  journal and notebook again lands on the same cell each way.
- At the end, following, when work is going on: a cell is running, or the
  server's rooms list says an agent is in the notebook's room.
- Where you stopped reading it last time, on this server (the browser or
  app keeps the last 200 such places; a rename or move carries a place
  along, and a delete drops it). The button then counts the cells added
  since you left.
- At the start, so a finished journal reads from its question down, with
  no button.

If the rooms list answers after the journal opened with an agent in the
room, and you haven't scrolled, pressed, touched or typed since, a journal
that opened at the start or at your last place starts following then (one
opened from the notebook stays where you asked). Only your own input counts
as acting, not the page's own scrolling while content above renders; until
you act, the opening cell stays put as that content settles.

While following, new cells and outputs that finish rendering keep the end in
view. Scroll up and it pauses; reaching the end again, or the button,
resumes. While paused, **N new · Follow live** shows when cells were added
since, and a plain **Follow live** when the journal is active (a cell
running, an agent in the room, or someone else added, removed or edited
cells since it opened; a kernel starting and writing the notebook's
metadata doesn't count) and nothing new has come. A finished journal read
from the start has no button.

### Writing on a phone, and requests

Below 720 px wide the box at the bottom is two full-width buttons, **Add
note** and **Ask the agent** (the agent line stays above them). Tap one and
the box opens with its field focused, a submit button (**Add note** or
**Ask the agent**) and **Cancel**. Sending, Cancel and Escape close it again; Cancel keeps what you
typed for the next time. The buttons are off while the journal
reconnects. Wider windows show the field and both buttons, as before.

A request cell shows what became of it. Right after you ask, its chip says
`request · saving…` while the room saves the notebook, then `request ·
saved`, or `request · not saved` when the server's save failed or never
answered (the request is still in the notebook; the chip is for this
session only, and a request that was open when the journal opened just says
`request`). That is the notebook saved, not the agent having read it: the
agent sends no acknowledgement yet. Once the agent answers, the chip is
**request · answered · Go to reply**, a button that scrolls to the reply
(and pauses following), or the plain `request · answered` when the reply
isn't in the notebook.

## DuckDB console

A DuckDB prompt, in the Mac, iPad and iPhone apps and in a browser. Open
it with **New DuckDB Console** in the Command Palette, File > New DuckDB
Console on the Mac, or File > New DuckDB Console on the iPad.

On the iPad, iPhone and in a browser it opens in the window's page, where
a notebook would. Opening a notebook or file closes it, as it closes any
page; the notebook menus are disabled while it shows.

On the Mac it opens as a tab of its own, titled with the console's name
(see [Names and recent consoles](#names-and-recent-consoles)), for the
window's folder. The notebook in the tab you were
on stays open, and each New DuckDB Console is another tab with a new
engine. File > Close (⌘W) closes it like any tab. Opening a notebook or
data file from the console, or from the sidebar, opens it in another tab
(or brings forward the tab that shows it), and the console keeps running.
A console tab comes back on relaunch as the same console (its name and
statements), with a new engine and nothing read. The notebook menus are disabled and the
inspector hidden while it shows.

Type SQL in the box at the bottom. **Enter** runs it when it ends with a
`;` (a `;` inside a string or a comment doesn't count), and otherwise adds
a line; **Shift-Enter** runs it whatever it ends with. Several statements
pasted together run in order, and stop at the first error. **↑** and **↓**
walk what you entered, an input at a time, when the cursor is on the first or last line.
Each statement is kept above the box with its result: the rows as a table
you sort, page and filter as in a notebook (the first 10,000 rows of a
bigger result: the console reads a few batches past that and stops, so a
very big result can't fill the device's memory; the line above the table
says "more than 10,000 rows" when it cut the result off), or the row count, `OK`, or DuckDB's error, with the time
it took. An error stays in the scrollback and the console goes on.
Lists, structs, maps, intervals, blobs and timestamps show as the text
DuckDB writes for them. A decimal of up to 18 digits (such as
`DECIMAL(18,2)` money) shows as a number, rounded to double precision, so
it sorts and filters as one; a wider decimal shows as its exact text and
sorts as text. Columns of one name are
named as DuckDB names them (`x`, `x_1`, `x_2`). `.tables` shows the tables,
and `.schema <table>` describes one; a dot command takes its line and may
come between statements. An input entered while another still runs waits for it.

The box and the statements above it are highlighted as DuckDB SQL, in
the notebook's editor colors (light and dark). In a notebook, the text of a
template string tagged `sql` (`` jupyter.sql`select …` ``, `` sql`…` ``) in a
JavaScript or TypeScript cell is highlighted as DuckDB SQL too, with `${…}`
left as JavaScript, and a Markdown fence marked `duckdb` is highlighted the
same way. The first argument of ``jupyter.sql.query(`…`)`` is
highlighted as DuckDB SQL too, as a `sql` tag is.

DuckDB wasm is the build SQL in a notebook uses, in a worker of its own: the
first console fetches it (36 MB, once, then kept), and later ones run offline.
There is one DuckDB for as long as the console is open, so the tables you
create stay between statements, and its worker ends when the console
closes. Its tables and results aren't saved when it closes; the statements
that ran are (see below).

### Names and recent consoles

Each console has a name, "Console 1", "Console 2" and so on, the lowest
number no recent console on that server has. Click the name in the
console's header to change it: **Enter** keeps the new name, **Esc** or an
empty name leaves it as it was. On the Mac, File > Rename… does the same
for the console tab, and the tab's title shows the name.

Once a statement has run in a console, or you have renamed it, the page
keeps it as a recent console, per server, in the browser's local storage:
its name, folder, the statements and dot commands that ran without an error
(each as typed, in order), and when it was last used. A statement that
failed isn't kept. The 20 most recently used consoles are kept, with the
last 200 statements of each; results aren't. A console shown but never used
or renamed only holds its name while it is open, and isn't listed (closing it frees the name; on the Mac that relies on the page getting `pagehide` as its tab closes, and otherwise the name is freed after a day). Open one again from the **Recent…** menu in the
console's header (it lists the other recent consoles by name and folder),
**Open Recent Console: …** in the Command Palette, or File > Open Recent
Console on the Mac, which opens a tab. **Clear Recent Consoles** (that menu,
the palette and the File menu) empties the list; a console that is open then
starts its record over with only what you run after that.

A console opened again has its name and folder and shows its statements
without results, each marked "Not run in this session", on a new engine with
nothing read. **Run All Again** runs them in order, stopping at the first
error; the statements you run after that are added to the same record, not
a copy. On the Mac, opening a console that already has a tab brings that tab
forward; in the browser and on the iPad, the page's console is replaced by
the one you open, and opening the one that shows changes nothing. A console
whose folder you rename or move in the app follows it; deleting the folder
removes its recent consoles. A tab restored on relaunch is the same console,
but the recent list lives in the page's storage: clearing the app's website
data, or a private window, leaves only the folder.

A statement that names a CSV, TSV, JSON or Parquet file in the window's
folder (`select * from 'data/moons.csv'`) has the file read through the
server and given to DuckDB before the statement runs, the first time a
statement names it. The console reads a string as a file only in these places: as the table right after `FROM` or
any `JOIN`, after a comma in a `FROM` list (`from moons, 'extra.csv'`), after
`USING` in `DELETE` and `MERGE` (`delete from t using 'gone.csv' g where t.id = g.id`),
or after `describe`, `summarize`, `show`, `pivot`, `unpivot`, `pivot_wider` or
`pivot_longer`;
and as the first argument of a table function that reads a file:
`read_csv('data/moons.csv', header = true)`, `read_parquet`,
`read_json_auto` and the other `read_` functions, `parquet_scan` and the
other `parquet_` functions (`parquet_metadata`, `parquet_schema`, ...), and
`sniff_csv`. That first argument may be a list
(`read_csv(['a.csv', 'b.csv'])`). `'single quoted'`, `E'escape'` and
`$$dollar$$` strings all count, as DuckDB reads all three as names; a
`"double quoted"` name does not. A string anywhere else is a value and is left alone, so `where src = 'big.parquet'` and
`select '../x.csv'` run as written and read nothing. A path is relative to
the window's folder, and `..` can't leave it; a URL or an absolute path is
left to DuckDB. A file is read in full, up to what
the [data view](#data-files) holds in memory: 8 MB for a CSV or TSV, 16 MB
for JSON and 64 MB for Parquet. A bigger file is refused with a note, since
a query over part of a file would answer wrongly; a notebook on a kernel can
query it. A file read once is not read again while the console is open, so
a change on disk shows after you open a new console (**New DuckDB Console**
again). Renaming or moving the folder, in the app or in the page's
sidebar, keeps the console and what it has read; deleting it closes the
console. A file that isn't there is DuckDB's error. The console can't write to the folder: `copy ... to`
makes a file DuckDB holds in memory only (rerun in an exported notebook on a
kernel, it writes a real file there).

**Export to Notebook** writes `duckdb-console.ipynb` in the folder (a number
after the name when it is taken) and opens it, which closes the console. It
has a `jupyter.sql.load` cell for each file the console read, loading it as a
table named for the file with `_file` after it (and `_2`, `_3` for files of
one name in different folders), then one `jupyter.sql` cell
for each statement that ran without an error, in order. The statements read
files by the paths you typed, relative to the notebook's folder, so a
TypeScript kernel that runs in the folder reruns the session. Exported
console queries that read local files by path work on the in-app and
browser kernels too, up to the same memory caps (8 MB CSV/TSV, 16 MB JSON,
64 MB Parquet).

## Publishing a notebook

**Publish as Web Page…** (File menu and the toolbar's Share button on
the Mac, the Share or ⋯ menu on the iPad
and iPhone, the toolbar and the Command Palette in the browser) saves
the notebook as one self-contained `.html` page to read and share: the
page `ganymede nb publish` writes, with prose, charts and tables, light
and dark. It asks how code shows (folded under each result, shown or
hidden), the line under the title (today's date unless you change it),
and whether the page has a Download notebook button. The button is on
unless the code is hidden, since the copy holds the code.

The server makes the page from the saved file, so unsaved edits are
saved first. It runs no notebook code and loads nothing from the
network, and the server's folder, your home folder and the server's
token are replaced (`.`, `~`, `[token]`) wherever they appear; the
notebook copy behind the button gets the same replacements and leaves
out the notebook's metadata and recorded parameters. Read the page
before you share it: anything else a cell printed is in it.

The page arrives as a download: a save panel on the Mac, the share
sheet on the iPad and iPhone. It needs a Ganymede server newer than
0.10.0. An older Ganymede ignores the options, so the sheet says so and
nothing is downloaded (unsaved edits are still saved). It isn't offered
with no Ganymede server; on a connection to a Jupyter server, whose
export replaces nothing, the sheet refuses its page the same way.

## Running with parameters

**Run with Parameters…** (Cell menu on the Mac, the Run Cell menu on the iPad
and iPhone, the Command Palette and the toolbar in the browser) runs the notebook as a program, the way `ganymede execute -p
--results` does ([Programs](https://ganymede-server.com/docs/programs)):
top to bottom in a new kernel on the server, with the parameters you
type (a JSON object, such as `{"day": "mon"}`) in `jupyter.params`. The
sheet shows the results the notebook names with `jupyter.result`, or
where it failed. The notebook in the window doesn't change. The server
runs the notebook as this window shows it, unsaved edits included, while
the window is connected to it live; otherwise it runs the saved file. The field starts with the
parameters you last ran it with here, or else those `ganymede execute
-p` recorded in the notebook. **Save the executed notebook** keeps the run's outputs as a copy
under `runs/` (Ganymede 0.10 or later). Stop (or Esc) ends the run and
its kernel. It needs a Ganymede server, 0.8 or later; a Jupyter server
has no such run.

## Exporting a notebook

**Export As › Markdown** and **Script** (File menu and the toolbar's
Share button on the Mac, the Share or ⋯ menu
on the iPad and iPhone, the Command Palette and the toolbar
in the browser) save the notebook as a Markdown file or as its code in
the kernel's language (`.ts`, `.py`, …), as JupyterLab's Save and Export
Notebook As does. Markdown with images arrives as a zip of the text and
the images. The server makes the file from the saved notebook, so
unsaved edits are saved first. Unlike a published page, nothing is
replaced: like Download Notebook, the file holds what the notebook does.
Export needs a server connection, Ganymede or Jupyter.

## Spotlight

On the Mac, iPad and iPhone, a Spotlight search finds notebooks by their
title, headings and Markdown text, and choosing one opens it in
Ganymede. The notebooks indexed are the ones opened lately, and on the
Mac also those in folders added under Settings › General › Spotlight.
Outputs are never indexed, and code only with **Include code**. Files
over 5 MB are left out. A notebook's entry is updated when it is saved,
and the index is checked when the app comes to the front, so moved and
deleted notebooks leave it. Turning **Show notebooks in Spotlight** off
removes every entry. The index stays on the device.

## Crash reports

Off until you say yes. On first launch the app asks once whether to send
crash reports ("Don't Send" is the default); Settings > General on the
Mac, or Settings on iPad and iPhone, changes it. When on, crashes in the
app and in its embedded server go to Ganymede's Sentry with the stack,
the app's version, the OS and the device model. Breadcrumbs,
screenshots, sessions, the device name, paths under your home folder and
notebook content are left out in the app before anything is sent. The
page's own error reports follow the same choice. Ganymede's
[privacy page](https://ganymede-server.com/docs/privacy) has the rules.

The test buttons (an error, a Swift crash, a Rust panic) are in
[Developer settings](#developer-settings), and work only while crash
reports are on.

## Developer settings

Settings has a Developer tab on the Mac, and a Developer row on iPad and
iPhone, that stays hidden until **Show Developer Settings** is turned on
at the bottom of General (on iPad and iPhone, in Settings, above Help).
It is off by default, and turning it off hides the tab again. It holds:

- **Crash Report Tests.** Buttons that send a test error or crash the app
  with a Swift crash or a Rust panic, to check what a real failure sends.
  They are off while crash reports are, and the report of a crash goes out
  the next time the app launches. They were in General's crash report
  section.
