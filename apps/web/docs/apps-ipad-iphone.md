# The iPad and iPhone apps

The iPad and iPhone app: where notebooks live and which kernels run, the
iPad's layout, inspector and Zen mode, the iPhone's tabs, what both
share (Settings, Shortcuts, links, files), and Tailscale SSH.

## Notebooks and kernels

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

## iPad

- The sidebar, toolbar and key commands are the app's own, as on the
  Mac; the page shows just the notebook. The sidebar is tinted warm cream
  in light mode and navy in dark mode, with the Ganymede mark and wordmark
  at the top and a touch-sized capsule for its six navigator tabs (`⌘1` to
  `⌘7` with a keyboard, with `⌘4` also opening Find): **Files**, **Find**,
  **Running** (kernels and the panel's terminals, with an orange count
  badge), **Recents**, **Journals** and **Reference**
  ([Connected machines](apps-machines.md)). It hides in portrait and
  narrow Split View (under 600 points wide) and comes back with the
  sidebar button or a swipe from the edge, reflowing the page to full
  width.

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
  While the sidebar shows Reference, it has no New menu and no pull to
  refresh, since it lists no files. With a connected machine, the place
  menu stays under the tabs, so you can switch place from the reference;
  picking This iPad there goes to this device's most recently used tab,
  or opens a new blank one, never the reference tab.
  The reference tab has no notebook, so its toolbar leaves out the Run,
  Share and inspector buttons and the ⋯ menu's notebook items. The ⋯
  menu keeps Close Tab, Terminals, the terminal panel, Fill the Screen,
  Add Folder… (on this device) and Settings.
  The tab remembers the page and heading you browsed to inside the
  reference, so reopening the app brings it back there rather than at the
  last page you picked in the sidebar.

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

- The app keeps one window's tabs, and its selected tab: those of the
  window that last changed or came to the front. After you swipe the app
  away, or iPadOS ends it, a window opens with them. A second window
  doesn't repeat them. Tabs of a removed folder or machine are left out.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release. There, iPadOS drops the tabs when you swipe the
  > app away.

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
  ⌘W closes the active tab and never the window: on the last tab it
  leaves the blank start tab, and on the blank start tab alone it does
  nothing. Give Close Tab another key in Settings › Shortcuts and ⌘W
  does nothing, unless you give it to another command.

- On the iPad, the Command Palette also lists the iPad menu's commands that
  it doesn't list itself, such as New Tab, Close Tab, Select Next Tab,
  Show or Hide Terminal Panel, Fill Screen, Bigger Code Font and API
  Reference, each with its menu key, if it has one. A row says what its menu item says
  now, is dimmed when the item is (and Close Tab's row on the blank start
  tab, where it does nothing; the iPad's Select Next/Previous Tab menu
  items are never dimmed, but their rows dim with one tab, where they do
  nothing), and does what the item does.

  On the iPad (not the iPhone), the palette also lists the sidebar's tabs,
  one row each, such as **Show Journals in the Sidebar** with its key
  (`⌘6`). A row shows that tab, and shows the sidebar column first when it
  is hidden.

- Text files open as sibling tabs alongside notebooks (showing **Save** in
  the toolbar and prompting to save if closed with unsaved edits).
- Terminals open in a bottom panel under the notebook, as tabs: drag its
  handle to resize it, use its arrows to have it fill the screen and
  back, and hide it with its chevron, the toolbar's panel button or
  `` ⌃` ``; hidden, its shells keep running. The toolbar's Fill the
  Screen hides the sidebar, panel and inspector until it is tapped again.

### Inspector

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

The inspector's Variables controls bar ends with **Expand All** and **Collapse All**
buttons, which open or close every row the list shows and each pinned
watch. Expand All loads each container's page, down three levels below the
shown rows and at most 100 containers per press (press again to continue);
neither button touches the expression result.

### Zen mode

View › Enter Zen Mode (`⌃⌘Z`) and View › Hide Toolbar (`⌥⌘T`) in the iPadOS
menu bar, and the palette's **Enter Zen Mode** and **Hide Toolbar**, work as
on the Mac: Zen mode hides the sidebar column, the inspector, the panel and
the toolbar (the navigation bar), and Exit Zen Mode brings back the layout
from before, including a filled screen, keeping a panel you opened in Zen
mode. Zen mode keeps the sidebar column hidden when the window is resized or
rotated, and Exit Zen Mode gives the column back to the system, which hides
it in portrait and narrow Split View as usual. The iPad has no status bar, so the setting for it is
on the Mac only. Zen mode is per scene and isn't kept across launches.

## iPhone

The first screen lists **Ganymede** and each folder you added as its own
section, with the same long-press actions, **Add Folder…**, per-folder
**Remove Folder**, and Running section as the iPad's sidebar, plus the
terminal, Settings and folder buttons. Tapping a notebook opens it, and
tapping a folder expands or collapses it; swipe from the left edge or tap Back
to return to the list.

The app opens on the notebook that was open when you left it, or on the
list if the list was showing. It shows the list if the notebook's file,
folder or machine is gone. A machine that doesn't answer is waited for. A
link, Shortcut, widget or notification that opens something comes
first.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. There, the app always opens on the list.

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

- **API Reference:** The first screen's Help section has an API Reference
  row that pushes the bundled reference's index, with its filter and
  pages; tap a page or an entry and it opens as a screen, scrolled to it,
  with the system back button returning to the index. Settings > Help >
  API Reference closes Settings and pushes the reference's first page. It
  is read in the main view, never in a sheet or the list, and works
  offline.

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

- **Room for code:** While a cell is edited with the on-screen keyboard,
  the header strip, the bottom bar and the system's arrows and checkmark
  are hidden. The page's [key row](shortcuts.md#on-a-touch-screen) shows
  over the keyboard, and its Hide keyboard key brings the header strip and
  bottom bar back. With a hardware keyboard the bars stay. On the iPhone,
  Next, Previous, the outline and go to cell select a cell without editing
  it, so the keyboard stays down (with a hardware keyboard, Return edits
  the cell).

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release.

Terminals and text files cover the screen.

## On both

- **Settings** (the gear button, ⌘, with a keyboard, or Settings in the ⋯
  menu) is one screen: where kernels run, the remotes, the SSH key,
  Appearance (theme, appearance, and code and Markdown fonts), the optional
  agent (on or off,
  provider, model, API key and a test), Device permissions and switches,
  Spotlight indexing, Link Folders, crash reports, Help, and, with a
  keyboard attached, the notebook's keyboard shortcuts, listed and rebound
  in place. The API key goes to the Keychain. The page's own Settings and
  Connect open this screen, and so does Customize… in the Keyboard
  Shortcuts list (see [Keyboard shortcuts](shortcuts.md)).

- **Shortcuts**:

  The Shortcuts app, Spotlight and Siri expose Ganymede's full set of
  notebook actions (`Open Notebook`, `New Notebook`, `Run Notebook`,
  `Run Notebook with Parameters`, `Run Cell`, `Get Notebook Outputs`,
  `Control Notebook Kernel` and `List Notebooks`), matching the
  [Mac's Shortcuts actions](apps-mac-automation.md#shortcuts). The Notebook picker lists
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

- **Links**: other apps can open a notebook with a `ganymede://open`
  link, in any folder in your sidebar or one you granted in
  Settings › Link Folders; see [Links](apps-mac-automation.md#links).

- **Themes and appearance**: Settings > Appearance, with the same curated
  themes (**Ganymede**, **Tahoe**, **Solarized**, **Nord**) and
  **System** / **Light** / **Dark** override as on the Mac, applied to both
  notebook pages and iPad/iPhone chrome.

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
  used TypeScript notebook tab in that scene and switches to it, waking the
  tab if the iPad has put it to sleep; the cell lands once its notebook has
  opened. If the notebook can't take the cell (a woken notebook opens in
  its journal view or read-only, or its connection doesn't come back within
  ten seconds), the reference stays in front and the button reads "Couldn't
  insert". Insert
  is disabled when there is no such tab (the line beside the button says to
  open a TypeScript notebook), and in a second iPad window's reference sheet,
  which opens only from the Terminal and Editor windows, where there is no
  notebook to insert into and the line says Insert isn't available there. On
  the iPhone, Insert goes to the notebook the list last opened, when it is a
  TypeScript notebook, and then shows that notebook; if that notebook can't
  take the cell, the reference stays on screen and the button reads
  "Couldn't insert", as on the iPad. One Undo removes an
  inserted example. On the iPhone, the first screen's
  Help section and Settings > Help > API Reference open the reference as a
  screen from the main list: Settings closes first, the list's row pushes
  the index and Settings pushes the reference's first page, with the system
  back button returning. The other links
  under Settings > Help and the iPad Help menu open ganymede-server.com, its
  docs and the apps guide in Safari.

  Help > Keyboard Shortcuts (⌥⌘/) in the iPad's menu bar opens the read-only
  list of every key (see [Keyboard shortcuts](shortcuts.md)), and the same
  key closes it. It is a menu key, so it works from a cell's editor too;
  the key you give Keyboard Shortcuts in Settings > Shortcuts moves the
  menu's key. In command mode `H` and `?` open the list as well, and the
  notebook's other command-mode keys work with a hardware keyboard, also
  right after a notebook opens, with nothing tapped.

- **Terminals**: the terminal button opens a shell on a remote, over SSH
  or on its server's terminals. SSH signs in with an ed25519 key the app
  generates or imports (Settings > SSH key; copy the public key into
  `~/.ssh/authorized_keys` on the remote) and trusts the host key the
  first time, refusing it if it changes later. iOS drops the connection
  soon after the app goes to the background; the terminal then offers to
  reconnect. Hosts running Tailscale SSH need no key; see
  [Tailscale SSH](#tailscale-ssh).
- **Data files** (CSV, TSV, JSON, Parquet) open in the page, as on the
  Mac ([Data files](apps-mac.md#data-files)); Open as Text opens the editor.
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
  refresh does not run. Turning it off also clears everything notebooks
  published (the background-refresh copies stay), so widgets show the off
  state, and turning it on starts with nothing published. Because
  `device.has('widget.update')` stays true while the switch is off, a notebook
  that must know whether widgets work should catch the `unavailable`
  error from `device.widget.update` rather than test `device.has`.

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

## Tailscale SSH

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
