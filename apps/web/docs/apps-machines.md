# Connected machines

A connected machine is another computer running `ganymede serve`: a Mac
mini, a laptop, a cloud box where an agent keeps a journal. Its files, its
live notebooks and its kernels open in the app next to this device's. Each
remote in Settings > Remotes that has a server URL or an SSH tunnel is a
machine; a remote with only SSH (and the tunnel off) stays in Settings for
shells.

## Connecting over an SSH tunnel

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
  After 30 seconds without an answer the banner reads "_machine_'s server
  isn't running." with **Retry** (the notebook stays read-only until it is
  back).

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, which keeps reading `Reconnecting…`.

- **Mac, iPad and iPhone.** The Mac app uses `/usr/bin/ssh` in ControlMaster
  mode (so `~/.ssh/config`, the SSH agent, `ProxyJump`, and `known_hosts`
  apply). The iPad and iPhone app reuses its in-process `swift-nio-ssh`
  client with the app's keychain ed25519 key (or Tailscale SSH) and TOFU
  host-key store, tearing down active forwards when the app goes to the
  background (after saving open notebook edits) and reconnecting when it
  returns to the foreground.

## Standard Jupyter servers

A connected machine can also run a standard `jupyter_server` instead of
`ganymede serve`, authenticated with a token (`Authorization: token`), or a
password:

- **Password sign-in.** In Settings › Remotes, **Edit** has a **Sign in
  with** choice above the secret, **Token** or **Password**, for a remote
  with a server URL (not one connected over an SSH tunnel, whose token is
  read over SSH). Choose **Password** for a standard Jupyter server that
  asks for one. The password stays in the keychain, in the same item the
  token uses, and the app's own server signs in at the machine's login
  page and keeps the session in memory, so the notebook pages never see the
  password. A refused password shows as a connection error for that
  machine; change it in **Edit** to try again. A password remote doesn't
  run kernels (**Run kernels on this remote** is for tokens). Its terminal
  windows go through the app's own connection to the machine, so they work
  once it is connected, and end if the app's server restarts. **Check
  Server** works as saved: the check goes through the app's own
  connection, so save the remote first.
  Changing only **Sign in with** reconnects the machine.
- **JupyterHub.** A JupyterHub server works as a token remote: use the
  single-user server's URL, `https://hub.example/user/<name>/` (a Hub under a
  prefix, or a named server, works too). In **Add Remote** or **Edit Remote**,
  **Sign in with JupyterHub…** opens the Hub's own sign-in in the app. Once
  you are signed in, the app asks the Hub for a new API token for that one
  server (`access:servers!server=<name>/<server>`), noted
  `Ganymede on <device> (<tag>)` such as `Ganymede on Mac (3f2a9c8d41be)`
  (the Mac's computer name, or just "iPad" or "iPhone"; the tag is one
  random 12-character code per sign-in sheet), and fills in the token field;
  **Save** keeps it in the keychain. The Hub's token age limit, if it has
  one, applies. A token Ganymede made but you didn't save (**Cancel** in Add
  or Edit Remote after the sheet gave you the token, a second sign-in, or
  replacing a saved token) stays on the Hub's **Token** page as
  `Ganymede on …`: revoke it there. The sheet's own tries are handled like
  this: a token the Hub makes after the 30 seconds the app waits is used if
  the sheet is still open and you haven't pressed **Try Again**. When a later
  try gets a token, the app deletes the earlier tries' tokens of that sheet
  that it can see on the Hub at that moment (the ones with the sheet's note),
  and when you press **Cancel** in the sheet it deletes the sheet's tokens it
  can see. Another sheet's tokens, another device's and ones you made by
  hand have other notes and are never touched. A token the app can't see or
  reach stays on the Token page with the sheet's note: one the Hub finishes
  making after the sheet is closed or cancelled or after the last sweep,
  one made while the sheet shows a page that isn't the Hub's (no sweep runs
  there), and the sheet's tokens if it goes away before its sweep finishes.
  Revoke those by hand; the note's tag tells that sheet's tokens apart. A Hub
  too old to limit a token to
  one server (before JupyterHub 3.0) is refused: the app deletes the token it
  made, or, if the Hub won't delete it, tells you which one to revoke. If the
  Hub answers its token page with an error (a wrong URL, usually), the sheet says what
  it answered and for which path. A Hub that signs in through Google can't
  sign in inside the app, because Google refuses web views: paste an API
  token from the Hub's **Token** page instead.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, which shows Google's refusal page.

  When the sheet's page would go to Google's sign-in
  (`accounts.google.com`), the sheet stops it before it loads and says:
  "Google doesn't allow signing in inside apps. Open the Hub's Token page in
  your browser, create a token, then use Paste a Token to paste it into the
  remote." **Open Token Page** opens the Hub's Token page in your default
  browser, and **Paste a Token** closes the sheet, back at the remote's token
  field. No token is kept.

  On a Hub with `subdomain_host` set, which serves each
  user's server on a host of its own, paste a token too: the Hub's sign-in
  and Token page can be on another host than the server URL, and the sheet
  then doesn't make a token. It may stay on "Sign in; Ganymede then asks
  the Hub for a token for this server." or show the Hub's Token page, where
  you can make a token to paste. The app opens only https Hubs, or local
  addresses, to sign in: for a plain http Hub elsewhere, such as `http://name.ts.net:8000/`,
  paste the token too. If
  getting the token takes more than 30 seconds, the sheet says so: you can
  keep waiting (a token that arrives afterwards is still used, while the
  sheet stays on the Hub's token page), press **Try Again**, or paste a
  token.

- **Capability detection in Settings › Remotes.** On Mac, iPad and iPhone,
  Settings › Remotes probes each machine with lightweight, read-only GET
  requests (honoring custom base paths, tokens, and connected SSH tunnels,
  never following HTTP redirects) and labels it **Ganymede** or **Jupyter
  Server**. Opening **Edit** shows the detected server kind and whether
  live editing, journals, and kernel memory usage are available, with a
  **Check Server** / **Check Again** button. For a password machine the
  kernel memory usage isn't detected: its check goes through the app's own
  connection, which doesn't forward metrics.
- **Graceful degradation.** Without `jupyter-collaboration`, notebooks
  open and save directly through the contents API with a quiet notice in
  the notebook pane and a note in Settings › Remotes. Without Ganymede's
  rooms list (`/api/collaboration/rooms`), the native **Journals** tab
  says journals aren't available on that server and stops polling. Without
  `jupyter-resource-usage`, kernel memory is omitted quietly in the
  Running list, kernel popover, and status bar.

## Places and windows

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
  When the machine's server says it is shutting down, or the machine
  has not answered for 30 seconds, the banner reads "_machine_'s server
  isn't running. The notebook is read-only until it's back." with a
  **Retry** button that tries to connect at once. The app keeps
  reconnecting on its own either way, and the notebook unlocks when the
  server returns. A notebook whose room was closed for good (deleted,
  refused) never shows it. Edits were already saved through the room, so the
  banner doesn't warn about them. The Journal view shows the same.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release. The latest release always reads "Reconnecting…".
  > The message appears at once only with a Ganymede server that has
  > ganymede#1135, which v0.21.0 doesn't; otherwise it appears after 30
  > seconds.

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
folders list again once it answers. After 30 seconds without an answer the
caption reads "_machine_'s server isn't running." (on the Mac, iPad and
iPhone sidebars alike), as the page's banner does; the app keeps checking and
the folders list again once it answers. The caption also follows the open
notebook: when its server shuts down the caption turns at once, without
waiting out the 30 seconds, and it clears when the notebook's room
reconnects; closing the notebook leaves it as it is. When it doesn't answer,
a failed file operation says "_machine_ didn't answer" (or "_machine_ isn't
connected to this Mac" when it isn't connected).

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release, whose caption always reads "Reconnecting…".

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
