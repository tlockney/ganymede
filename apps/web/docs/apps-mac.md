# The Mac app

The Mac app's windows, sidebar, toolbar, kernels and Settings.
[Mac automation and the server](apps-mac-automation.md) covers Shortcuts,
links, the command line tool and the background server.

## Opening notebooks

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

## Windows and tabs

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
  says.
- Ganymede reopens what was open when you quit: each window, its tabs in
  order, the selected tab and each tab's sidebar folder. Terminal tabs start
  fresh shells. The API Reference's own window isn't reopened.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release. There, tabs come back after Quit only when "Close
  > windows when quitting an application" is off in System Settings.
  - Ganymede does this whatever the System Settings choice. To turn it off,
    clear Settings > General > "Reopen notebooks when Ganymede starts".
  - After a crash or a force quit, you get the tabs that macOS last saved.
    They can miss your latest changes.
  - If you moved or renamed a notebook on the same volume, its tab opens it
    from the new place. It keeps its agent conversation and permissions only
    when it opens on the same server as before.
  - If you deleted a notebook or moved it to the Trash, its tab stays and
    says the notebook couldn't be opened.
  - A machine might not answer yet. Its notebook or folder tab says so and
    [keeps trying](apps-machines.md#waiting-for-a-machine).
  - Ganymede doesn't reopen the tabs of a machine you removed from Settings,
    or SSH terminal tabs of a remote you removed or turned SSH off for.
  - A notebook on this Mac opens on the background server when that server is
    on and verified. Otherwise it opens on the app's own server.
  - A folder tab or text editor tab on the background server isn't reopened
    while that server is turned off.

- File > New Notebook (⌘N) makes a notebook in the window's folder — reusing
  an empty start-screen tab or opening a new tab when the current tab already
  shows a notebook, data file, console, editor or terminal (and opening a new
  window when none is open). New Tab (⌘T) opens another tab, New Window
  (⌥⌘N) a window of its own, and Rename… renames the open notebook (saving it
  first; its kernel keeps running).
- Downloads from the page (links with a `download` attribute, files an
  output offers) ask where to save, starting in Downloads.
- Quitting shuts every kernel down. When other devices are using this
  Mac's notebooks, for example over your tailnet, Quit first asks "N devices
  are using this Mac's notebooks", with Quit and Cancel (Cancel is the
  default, since quitting ends their work; Escape cancels too). With nobody
  else connected, or against a Ganymede server that doesn't report
  connections, it quits without asking.

## Sidebar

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
  The tab remembers the page and heading you browsed to inside the
  reference, so moving it to another window, merging windows, and quitting
  and reopening the app bring it back there rather than at the last page
  you picked in the sidebar.

The foot of the sidebar names the window's folder: its name, over the
folder it is in and the place, as "moons" over "~/notes · This Mac" (the
home folder shortened to "~"; a machine's paths as its server reports
them, with the machine's name). Its menu shows the folder in the Finder
(this Mac's windows only), opens a terminal on a remote and opens
Settings > Remotes.

## Toolbar and menus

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
  [Signatures, definitions and renames](apps-code.md#signatures-definitions-and-renames)), and opens Find; the Kernel menu interrupts (⌘.),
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

  These menu commands can take keys of your own: Settings › Shortcuts
  lists them in sections such as "View commands (app)", and the key you
  add becomes the menu item's key. The system's own items (Show/Hide Sidebar,
  Settings…) keep theirs. See [Keyboard shortcuts](shortcuts.md).

  The palette also lists the sidebar's tabs, one row each, such as **Show
  Journals in the Sidebar** with its key (`⌥⌘6`), which stays as it is: the tab rows are not
  rebindable. A row shows that tab, and
  shows the sidebar first when it is hidden.

- Help > API Reference opens the bundled cell API reference (for `device`, and
  for `jupyter` and widgets once their packages include the generated docs) in
  a tab beside your notebooks, completely offline and synced with your chosen
  theme and appearance. It selects the window's reference tab as it is, or
  opens one at the reference's first page. Settings > Help > API
  Reference opens the same tab, as does the sidebar's Reference tab. With no
  notebook window open, it falls back to the reference's own window. Help >
  Ganymede Website, Ganymede Documentation
  and Apps Guide open ganymede-server.com, its docs and the apps guide in the
  browser. Every example in the reference has a Copy button, which puts its
  code on the clipboard, and an Insert into notebook button, which adds a code
  cell below the active cell of the most recently used TypeScript notebook tab
  in that window and switches to it. In the reference's own window, Insert
  goes to the frontmost notebook window with a TypeScript notebook and brings
  it to the front. If the notebook can't take the cell (its connection
  doesn't come back within ten seconds, or it changed to the journal view
  just then), the reference stays in front and the button reads "Couldn't
  insert". Insert is disabled while no TypeScript notebook is open.

## Kernels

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

  On Mac, iPad, and iPhone, the kernel menu also lists **"Python (Pyodide,
  in app)"** (`python`): Python running inside the app, with `numpy`,
  `pandas`, `matplotlib`, and `ipywidgets` bundled offline.
  [Python (Pyodide)](python.md) covers choosing it, packages and the
  **Install Python packages from the internet** setting, magic commands,
  files, interrupt and limits.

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
  ([Connected machines](apps-machines.md)).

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

## Terminals and the kernel log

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

## Inspector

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

Two buttons at the end of the inspector's Variables controls bar, **Expand All** and
**Collapse All**, open or close every row the list shows and each pinned
watch: Expand All loads each container's page, down three levels below the
shown rows and at most 100 containers per press (press again to continue),
and Collapse All closes them all. Neither touches the expression result.

An **Agent** tab joins **Variables** in the Mac and iPad
inspectors. When the optional built-in agent is turned on in
Settings > Agent (off by default, with zero agent runtime code loaded
until enabled), the Agent tab lets you chat about the open notebook,
inspect workspace files, run existing cells in batches (updating
outputs in place), restart the kernel and run every cell, and publish
the notebook as a page beside it (on a Ganymede server), each with the
same approval as running cells or writing a file; folding a helper
cell's code is an edit proposal you accept or reject like any other.
You approve kernel execution, server shell commands,
or workspace file writes. Settings > Agent configures the default
approval mode (**Ask every time**, **Auto-run notebook**, or **Full
auto (guarded)**) and per-request auto-run safety-valve limit, with a
quick mode switcher in the Agent header, tool-scoped session grants,
and safety valves for untrusted notebooks, repeated failures, the
auto-run limit, and a best-effort destructive-command check on
`shell_run` (auto-run kernel code and cells are not parsed). Cells
authored or edited by the built-in agent carry a subtle attribution
mark in the cell gutter. The agent also carries skills: short Markdown
guides for keeping a journal, writing TypeScript notebook cells, and
running a notebook as a program with parameters and results. Its
instructions list them by name and description, and it reads one in
full with its `skill_read` tool when a task calls for it. It can also
ask the kernel to check code for type errors, describe or complete a
name, and find a definition (type errors and definitions on TypeScript
or JavaScript cdp-kernel notebooks; type errors need the Command
Palette's **Show or Hide Type Errors** on), with no approval: no cell
runs. It can query a data file in the workspace with read-only SQL on
the in-app DuckDB, also with no approval: the query reads only the
files it names, and DuckDB fetches nothing but its own engine and its
Parquet or JSON reader before the query runs. It can read the bundled
`jupyter`, widgets and `device` API reference, the same pages as
Help > API Reference, with no approval. The code lookups are side-effect free on
cdp-kernel; on other kernels, describing or completing a name can
evaluate attribute lookups, as the editor's tooltip and completer
already do.

On the Mac the inspector is only for a tab that shows a notebook. A DuckDB
console, a data file and the start screen have no Variables, so they show
no inspector, no toolbar button, and a disabled View > Show Inspector.
Your choice to show it is kept: it comes back when the tab shows a
notebook.

## Status bar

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

## Filling the window

Any of the notebook, the bottom panel and the inspector can fill the
window: the arrows button in the panel's or inspector's header, or View >
Fill Window (⇧⌘↩), which fills it with the panel when a panel terminal
has the keyboard, the inspector when the inspector has the keyboard, and
the notebook otherwise. The other areas fold into thin strips at the
window's edges; clicking one, the same button, ⇧⌘↩, or showing the
sidebar, panel or inspector brings the layout back.

## Zen mode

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

## Text files

Other files in the sidebar (not notebooks, and not the [data files](#data-files) below) open in a text editor window:
the system text view with syntax highlighting for Python, JavaScript,
TypeScript, JSON, Markdown, shell, YAML and TOML, line numbers,
auto-indent, and paired brackets and quotes. ⌘S saves. When the file
changes on disk the editor reloads it, or, with unsaved edits, asks which
version to keep.

## Data files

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

## Settings

Settings (⌘,) is one window with tabs. General makes Ganymede the
default app for notebooks, sets how it updates ([Updates](#updates)),
turns crash reports on or off, installs the command line tool
([The command line tool](apps-mac-automation.md#the-command-line-tool)), keeps the bundled server
running in the background ([Background server](apps-mac-automation.md#background-server)), lists the notebooks links may run
([Links](apps-mac-automation.md#links)), sets what agents may do over MCP
([Agents over MCP](apps-mac-automation.md#agents-over-mcp)), and shares Ganymede on your
tailnet ([Sharing on your tailnet](apps-mac-automation.md#sharing-on-your-tailnet)), and opens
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
**Show Developer Settings** is on ([Developer settings](apps.md#developer-settings)).

### Shared `ganymede.toml` settings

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

### Updates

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

### Themes and appearance

Settings > Appearance picks the theme (**Ganymede**, **Tahoe**,
**Solarized**, or **Nord**) and **Appearance** (**System**, **Light**, or
**Dark**). Both apply immediately across notebook pages and native Mac
chrome (sidebar glass tint, window background, toolbar, tab strip, and
status bar) and are saved on this Mac.

### Code font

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

Ganymede > Agent Settings… (⌥⌘,) and Kernel > Manage Remotes… open those
Settings tabs, as do the command palette's Settings… and Connect to a
Server…. Help > Keyboard Shortcuts and the palette's Keyboard Shortcuts (⌥⌘/)
show a read-only list of every key, whose Customize… opens Settings >
Shortcuts (Help > Keyboard Shortcuts opens Settings > Shortcuts instead
while the palette or another sheet is up, and closes the list when it is
the one showing). The agent's API keys are kept in the keychain too.
