# Mac automation and the server

What reaches the Mac app from outside it: Shortcuts, `ganymede://` links,
the command line tool, the background server and menu bar, agents over
MCP, and your tailnet.

## Shortcuts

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

## Links

The Mac app opens `ganymede://` links, so launchers, Markdown links,
`open` in a terminal and other apps can open, create and run notebooks:

| Link                                                     | What it does                                                                                                                                                     |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ganymede://open?path=…`                                 | Opens a notebook or folder in a window.                                                                                                                          |
| `ganymede://new?dir=…[&name=…][&template=…]`             | Creates a notebook in a folder, empty or a copy of `template`, and opens it.                                                                                     |
| `ganymede://run?path=…[&cell=…][&restart=0][&timeout=…]` | Runs every code cell, after restarting the kernel unless `restart=0`, or the cell with an id or tag `cell`.                                                      |
| `ganymede://settings[?tab=<tab>]`                        | Opens Settings, optionally at an allowlisted tab (`general`, `appearance`, `kernels`, `remotes`, `agent`, `shortcuts`, `device`). Also works on iPad and iPhone. |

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

The iPad and iPhone app opens `ganymede://open` links too, for files on the device in two forms:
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

A notebook in any folder already in your sidebar opens directly without
restarting the server or stopping running kernels. A notebook in a granted
folder that isn't in your sidebar yet asks before adding that folder to your
sidebar and opening the notebook (without restarting or switching away from
your other folders). `run` and `new` links work only on the Mac.
The apps never open an `x-success`, `x-error` or `x-cancel` address, so a
link to `x-callback-url/open` still opens the notebook and nothing is
sent back; a link whose callback isn't a valid URL (a `file:` address,
say) is refused, as on the Mac. The Mac takes `path` links, not `folder` ones (and
`server` links, below).

A link opens in the window that is showing, and closes nothing: a link
can come from any web page, and a terminal, an SSH session or an edit in
Settings would be lost. Its question or error shows over Settings, a
terminal or the editor, whichever is up. On the iPhone the notebook opens
behind them, and is there when you close them.

### Opening a notebook on a connected machine

`ganymede://open?server=<server base URL>&notebook=<API path>` opens a
notebook that lives on a connected machine, on the Mac, iPad and iPhone.
`server` is the machine's server URL, as in Settings › Remotes, and
`notebook` is the notebook's path on that server, relative to its root
(`notes/a.ipynb`; one leading `/` is fine). Encode both as query values:
`ganymede://open?server=https%3A%2F%2Fbox.example.com%3A8443&notebook=notes%2Fa.ipynb`.
The link opens in the window or tab of the machine whose server URL is
the same, compared after normalising: scheme and host ignore case, the
default port (80 for `http`, 443 for `https`) may be left out, and a
trailing `/` doesn't matter. The base path must match too, and `http` is
not `https`. With several matches, the first in the order Settings
lists the machines wins. A machine with an SSH tunnel and no server URL
has no address to match.

A link never adds a machine or changes one's credentials. When no
connected machine uses the server, the app says "No connected machine
uses `<server>`. Add it in Settings › Remotes to open this notebook."
and opens nothing. A `server` that isn't an `http` or `https` URL with a host (or
that carries a user name or password), and a `notebook` that is empty,
ends in `/`, climbs with `..` or has a `\`, are refused, and nothing
opens. The item is `notebook`, not `path`, on purpose: `path` names a
file on this device, so a link with both `server` and `path` is refused
("isn't a valid link"), never read as a disk path, and an older app that
doesn't know `server` finds no `path` to open. `folder` and `file` are
ignored with `server`. `open?path=` without `server` works as before.
A link clicked inside a connected machine's notebook opens the same way
(the system's app picks the machine), where a link there that names a
file on this device is refused.

The reply of an `x-callback-url/open` link tells the caller whether a
machine uses that server, as it does for a file (`x-success` when one
does, `x-error` when none does), so a web page could probe which servers
you have connected. The Mac sends the reply; iPad and iPhone send none.

## The command line tool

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

## Background server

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
the app starts or checks this Mac's servers, it asks `launchd` for the
background server job's process (`launchctl print
gui/<uid>/com.ganymede-server.Ganymede.server`) rather than verifying the
process, because after an update replaces the app the old process no longer
passes the path and signature checks. The process is out of date when it is
`launchd`'s job for this app's own bundled `ganymede` and its
`ganymede_version` differs from the bundled tool's, or the update replaced its
binary (a rebuild with the same version). The app acts only on that job, and
only in a signed build. It restarts an out-of-date server at once when no kernels run on it.
When kernels run on it, or the app can't list them, it asks once per process
per app run (it asks again after the app is relaunched; a check that can't
tell, such as `launchctl` timing out or an unreadable info file, doesn't make
it a new process), **Restart Now** or
**Later**; restarting stops the kernels and clears their
variables, and saved notebooks are not affected. **Later** leaves the server
running. The menu bar shows an out-of-date server as **Background Server ·
Update Ready**, with **Restart to Update (v0.20.0 → v0.21.0)** (or just
**Restart to Update** for a rebuild) in place of **Restart Server**, which
asks for the usual confirmation when kernels are running. It no longer appears
under **Other Servers**.

When a verified background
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

The app writes that setting itself. Turning the background server on in
Settings writes `[kernel_providers] enabled = true`, with the `reserve`
entries in a signed build, before the server starts. A Mac where it is
already on gets the setting when the app starts, or when the app hears
that the menu bar helper turned it on or that you approved it in Login
Items. A server that was running without it restarts to pick it up: at
once when no kernels run on it, else the app asks (**Restart Now** or
**Later**; restarting stops the kernels). After **Later**, the kernels
appear at the server's next restart (**Restart Server** in the menu
bar). The app restarts a server for this once, so one that can't open the
socket isn't restarted again and again. If you quit before answering, or
the app can't tell whether the server needs the restart, it tries again.
A restart that fails shows its error under **Background Server** and isn't
tried again; use **Restart Server**.

Nothing is written while the background server is off; if turning it on
fails, the setting written just before stays. With `enabled = false`
nothing is written, so set that to keep the in-app kernels off the
background server. With `enabled = true`, a signed build adds only the
`reserve` entries missing for its kernel names, and leaves the others as
they are; a server that has its socket open already reads them at its next
restart. With `token = ""` nothing is written either: with auth off the
server never opens the socket. A hand-run `ganymede serve` reads the same
`ganymede.toml`, so it opens the socket too, and the app registers its
kernels only with its own verified servers. `ganymede` 0.18.0 and earlier
refuse a `ganymede.toml` with `[kernel_providers]`, so update a
separately installed copy. If the file can't be read or written, Settings
says so under **Background Server**.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release, where the app doesn't write `[kernel_providers]`.
> There, add this to `ganymede.toml` and restart the background server:
>
> ```toml
> [kernel_providers]
> enabled = true
> ```
>
> The next version adds the `reserve` entries, which keep other programs
> from claiming the in-app kernel names.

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

## Menu bar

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
  **Restart Server** (**Restart to Update** when the running server is out of
  date, see above), **Stop Server** (prompting for confirmation whenever one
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
  bundled helpers other than the background server's own) with its folder, port, version badge, per-kernel submenu,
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

## Agents over MCP

Agents outside the app, such as Claude Code and Claude Desktop, can read,
edit and run the notebooks open in Ganymede over
[MCP](https://modelcontextprotocol.io), and each change shows in the
window as it lands. Settings › General › MCP offers **Off**, **Read
only**, **Edit, don’t run**, and **Edit and run**, plus whether images in
outputs go to the model.

On a Mac where nobody has chosen before, MCP is on, set to **Edit and run**,
and images stay off: Settings shows that, and the app's own server serves
`/mcp`. The app doesn't write this default to `ganymede.toml`, which
hand-run `ganymede serve`, `lab` and `ui` read too, so they keep MCP off
until you turn it on in Settings; picking a mode there, even the one
shown, writes it to the shared file, so it applies to them as well. The
background server serves MCP by default too, unless MCP is Off in
Settings (`mcp_enabled = false`), from the `ganymede` release the app bundles
that includes it
([ganymede#1114](https://github.com/tlockney/ganymede/issues/1114)). The background server reads
`ganymede.toml` only when it starts, so each time you change MCP in
Settings the app restarts it (if Keep Ganymede running in the background is
on and approved), without asking, which also restarts its kernels; changes
made while a restart waits share it. Agents started with `ganymede mcp`
join the app's server and edit the same live notebook you have open.
That is safe as a default because an agent's own `ganymede mcp` server
already edits and runs code in its folder, and MCP is served on this Mac
only (loopback). A choice you made earlier, Off included, is kept; choose
**Off** in Settings to turn MCP off.

While MCP is on, Settings shows what to give the agent, with Copy:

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

The server listens on this Mac only and needs the token. The app's
embedded server gives agents a token that opens `/mcp` and nothing else
(its `mcp_token`), both in the HTTP config and in the server info file
`ganymede mcp` reads, so an agent can't write files, start kernels or
change grants over the REST API, and the mode limits what it does over
MCP. The background server's agents use that server's own token, which
sits in its server info file (mode `0600`) in the same directory and also
opens its REST API. That holds only while the
agent can't run code: a cell can read the server's own token, and an
agent reads any output that shows it. Other readers of the embedded
server's info file, such as `jupyter server list`, get a URL the server
refuses; the background server's info file holds its full token, so
anything that can read it can use the whole API. While MCP is on, the token is kept
in the keychain and the port is the one the server had last time, so the
HTTP config, and an agent session already running, keep working after
Ganymede restarts.
Should that port be taken, Settings shows the new one. Reset Token makes a
new token, after which HTTP agents need the new config and running
`ganymede mcp` agents need restarting (`ganymede mcp watch` finds the
server again on its own). Changing these
settings restarts Ganymede's server and the background server, which restarts their kernels; turning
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
([Connected machines](apps-machines.md)), and never to any other
server. iPad and iPhone send no name.

## Sharing on your tailnet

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

Turning sharing off, like quitting, disconnects every device using this
Mac's notebooks (other machines, including tailnet devices; a connection
from this Mac doesn't count) and stops their kernels, so while any are
connected the app first asks, with **Turn Off** and **Cancel** (Return and
Escape both cancel). Changing the login list while sharing stays on restarts
sharing too, and asks the same way with **Restart**. It doesn't ask when
nobody else is connected, or when the server doesn't report connections.

## Remotes on your tailnet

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
