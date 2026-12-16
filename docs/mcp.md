# Agents over MCP

`ganymede mcp` gives a coding agent (Claude Code, Codex, Cursor, or any
other MCP client) tools to open, edit and run notebooks. It is meant for
journaling: the agent records an analysis in a notebook as it works,
code with its output and notes on what each step found, instead of
writing one up at the end. It needs no Python.

## Set up

Add it as a stdio MCP server. For Claude Code:

```sh
claude mcp add ganymede -- ganymede mcp
```

Other clients take the same command (`ganymede mcp`) in their MCP
settings. Paths in the tools are relative to the connection's
directory: the server's root, unless the section below applies.

### Paths when the server's root is above the agent's folder

When `ganymede mcp` forwards to a running server rooted above the
directory it started in (or `--root-dir`), that directory becomes the
connection's own: the agent's `a.ipynb` is the file in its folder, and a
leading `/` starts at the server's root. Paths in answers follow the same
rule, so the agent can pass them back as they are. On a server rooted at
`/`, such as the Mac app's, a leading `/` path is the file's absolute
path. `notebook_open` names the folder. Clients that connect to `/mcp`
themselves are unchanged: their paths start at the root.

`ganymede mcp` connects to a server in this order:

1. `--server URL` (with `--token` or `JUPYTER_TOKEN`).
2. A running `ganymede serve --mcp` (or compatible multi-root server)
   whose root or active mounts hold the current directory (or
   `--root-dir`), or the Mac app's background server, which serves MCP
   by default, found by its
   [server info file](reference.md#server-info-file) after verifying its
   version matches the CLI's
   ([Attaching to a running server](reference.md#attaching-to-a-running-server)).
   Edits go through the server's document rooms, so they show live in
   JupyterLab (with `jupyter-collaboration`) or ganymede-ui while the
   agent works.

   The background server (`ganymede serve --role background`) serves
   MCP, with Edit and run, when `ganymede.toml` sets none of
   `mcp_enabled`, `mcp_read_only` and `mcp_no_execute`, so `ganymede mcp`
   joins it without a setting. `mcp_enabled = false` keeps it off, and
   `mcp_read_only` or `mcp_no_execute` without `mcp_enabled` leave MCP
   off as for any server. A server with another role, or none, serves MCP
   only when told to, as before.
3. Otherwise, a server of its own in the same process, on a loopback
   port with a random token, rooted at the current directory. It stops,
   saving open notebooks, when the agent closes the connection.
   Its rooms lock their notebooks like any server's, so a notebook
   another Ganymede server has open, such as one open in the Mac app,
   is read-only to the agent
   ([Rooms](rooms.md#two-servers-on-one-notebook)).

   When the Mac app's server or the background server covers the folder
   but `ganymede mcp` can't join it (MCP is off there, or it runs another
   version), the agent is told why: `notebook_open`'s reply has a line
   such as `Not using Ganymede.app's server on this Mac (MCP is off
   there: Settings › General › MCP)`, and the refusal of an edit or run
   on a notebook that server has open ends with the same line. The
   agent passes it on, so the person can turn MCP on, or use the app's
   `ganymede` command, and restart the session.

Start a shared server with:

```sh
ganymede serve --mcp --root-dir .
```

`--mcp` (config key `mcp_enabled`) serves the same tools over
streamable HTTP at `/mcp`, behind the token, for clients that connect to
a URL instead of starting a command.

### A token for agents only

The server's token passes every route, so an agent that holds it can
also write files, start kernels, open terminals and change grants over
the REST API, whatever `mcp_read_only` or `mcp_no_execute` say. Give an
agent `mcp_token` instead:

```toml
mcp_enabled = true
mcp_read_only = true
mcp_token = "a-long-random-string"
```

`/mcp` accepts it and no other route does: every REST and websocket
route answers 403, and it sets no login cookie. `/mcp` takes the
server's token too, so the page and `ganymede mcp` keep working, and
the CLI's server info file keeps the server's token (the Mac app's
differs; see [Server info file](reference.md#server-info-file)). With
auth off (an empty `token`) it adds nothing, since every route is open.
A published page, from an agent or from the browser, replaces
`mcp_token` as it does the server's token.

From ganymede-ui 0.11.0 on, the Mac app writes a server info file
holding its `mcp_token` while MCP is on (which opens only `/mcp`); from
0.19.0 on, it writes the file whenever its embedded server runs (with an
empty token when MCP is off), and when its background server is enabled,
that `ganymede serve` process writes its own server info file.

`mcp_token` limits the agent only while it can't run code, with
`mcp_read_only` or `mcp_no_execute`. A cell it runs can read the
server's token from the server info file or the config, as any code in
a kernel can, and an agent that only reads still sees the server's
token if an output shows it (a printed URL with `?token=`, say).

## The ganymede-journal plugin for Claude Code

`ganymede-journal` packs the journaling mode into one Claude Code
plugin: the `ganymede mcp` server, a skill with the conventions, a
`page-style` skill for pages that match a published notebook, a
reviewer agent, and hooks that keep the record honest. Install it from
this repository's marketplace:

```text
/plugin marketplace add tlockney/ganymede
/plugin install ganymede-journal@ganymede
```

Then ask for an analysis and say "keep a journal", or start it by name
with `/ganymede-journal:journal`. The plugin runs `ganymede`, so it must
be on your `PATH`, and its hooks run with `node`.

| Part | What it does |
| --- | --- |
| MCP server `ganymede` | `ganymede mcp`, found or started as [above](#set-up). |
| Skill `journal` | The conventions: a title and goal, one question per section, scratch probes, recorded steps, revising findings in place, reading a person's cells, looking at charts, showing results to the user with snapshots, finishing with run-all and a summary, formatting output with the kernel's display module, plotting libraries and widgets. Its `typescript.md` covers cdp-kernel's display API, npm imports, Polars, Observable Plot and widgets; `python.md` covers `IPython.display`, `%pip install`, matplotlib and ipywidgets. |
| Agent `journal-reviewer` | Reads the notebook cold, re-runs it, looks at its charts, and lists what a stranger couldn't follow or reproduce. It doesn't edit. |
| Hook `SessionStart` | Says whether a server is running for the directory, its kernels, and the journal open in a resumed session. |
| Hook `UserPromptSubmit` | Reads the open journal with the agent's [read mark](#changes-by-others) and adds what a person or another agent changed as context. |
| Hook `PostToolUse` | Follows the agent's notebook tools (the open notebook, its mark, edits since the last clean run-all). Records a Bash command that ends in `# journal` as a recorded cell, with up to 2,000 characters of its output. When a tool reply ends with an [`@@changed`](#learning-of-changes-mid-work-and-edits-refused) line, reads those changes in and adds them as context. |
| Hook `Stop` | Once per round of edits, stops the agent from ending its turn while the journal has edits since its last clean `notebook_run_all`, and asks it to run it or say it is only pausing. |

The plugin also has a monitor, `requests`, which starts when the
`journal` skill first runs. It runs [`ganymede mcp watch`](#waking-the-agent-for-a-request)
for the rest of the session, and each line it prints reaches the agent
as a notification: a person's `@agent` request in a journal.

The hooks reach the server with `ganymede mcp call` (below), so they
find the same server the agent uses: a running `ganymede serve --mcp`,
or the server the agent's `ganymede mcp` started. They keep a small
state file per Claude Code session in the plugin's data directory, and
stay silent when anything fails. Settings, as environment variables:

| Variable | Effect |
| --- | --- |
| `GANYMEDE_JOURNAL_RECORD` | `marked` (default): record Bash commands ending in `# journal`. `all`: every Bash command. `off`: none. |
| `GANYMEDE_JOURNAL_STOP` | `off` turns the `Stop` check off. |
| `GANYMEDE_BIN` | The `ganymede` binary, when it isn't on `PATH`. |
| `GANYMEDE_WATCH_EDITS` | Set to anything to also wake the agent on any edit you make, not only on a request ([a spike](#waking-the-agent-on-any-edit-spike)). |

The agent can look at any chart with [`cell_snapshot`](#snapshots),
which the skill tells it to do. For images in every `cell_run` reply as
well, start the server with images on:
`ganymede serve --mcp` with `mcp_images = true` in its config, or change
the plugin's server to `ganymede mcp --images` (which always starts a
server of its own, so a person can't watch live).

### Asking the agent from the journal

While the agent keeps a journal, you can open the same notebook in the
Ganymede app or in the browser and work in it alongside the agent. To
ask the agent something there:

1. Add a Markdown cell that starts with `@claude` (or `@agent`), then
   your question or instruction, for example
   `@claude does 2019 change the trend?`.
2. Stop typing. After a few seconds the agent is told of the request.
3. The agent answers in a new cell right below yours and marks your
   cell as answered. To ask a follow-up, write a new `@claude` cell;
   editing an answered one doesn't ask again.

Only a cell you wrote or edited while the notebook is open counts. The
same text already in the file, or written by an agent or a kernel, is
not a request. Any other edit you make reaches the agent as context
with its next step, or when you next write to it in Claude Code.

When the agent is busy, it sees the request after its current step.
Whether a request also wakes an agent that has finished its turn and
is waiting depends on Claude Code's monitors, which don't document
that; if nothing happens, send any message in Claude Code and the
agent will pick the request up.

### Updating the plugin

The plugin installs from this repository's `main` and sets no version,
so Claude Code takes each commit as a new version. Claude Code updates
plugins from other marketplaces only when asked. To have it update the
plugin in the background, open `/plugin`, go to **Marketplaces**,
select `ganymede`, and choose **Enable auto-update**. To update by hand:

```sh
claude plugin marketplace update ganymede
claude plugin update ganymede-journal@ganymede
```

Then restart Claude Code, or run `/reload-plugins` in a session. The
plugin may be newer than the `ganymede` on your `PATH`; parts that need
a newer `ganymede`, such as the `requests` monitor, stay off until you
[update it](install.md#_8-update-and-uninstall).

## Skills over MCP

`ganymede mcp` also serves the `journal` and `page-style` skills from the
plugin, to clients that support the [MCP Skills
extension](https://code.claude.com/docs/en/mcp#use-skills-from-mcp-servers).
Claude Code lists them under the server's name, so after

```sh
claude mcp add ganymede -- ganymede mcp
```

the conventions load as `ganymede:journal` and the page style as
`ganymede:page-style`, with no plugin installed. They are the plugin's own
files, built into `ganymede`, so the two never differ.

Claude Code opens a server with `server/discover` (protocol `2026-07-28`)
and no `initialize`, and asks for skills only on such a connection.
`ganymede mcp` answers `server/discover` by starting a stateful
`initialize` session on the server for the messages that follow, so each
stdio process gets its own session and ends it when closed.

`ganymede serve --mcp` serves `server/discover` (protocol `2026-07-28`)
and the skills on `/mcp` directly as well. Because `2026-07-28` has no
`Mcp-Session-Id` sessions, the server keeps per-client state (the open
notebook, room holds, read marks, client name and connection folder)
scoped to the authenticated credential (`mcp_token`, the server token, or
the login cookie) and keyed by `X-Ganymede-Client` (or
`_meta["ganymede/client"]`), else the client's
`io.modelcontextprotocol/clientInfo` name and version. Two instances of
the same direct HTTP client sharing a server and token can pass distinct
`X-Ganymede-Client` headers (and optionally `X-Ganymede-Dir` or
`_meta["ganymede/dir"]` for their working folder) to keep their open
notebooks and read marks separate. Idle `2026-07-28` client state
expires after an hour, releasing its room holds, matching legacy
sessions. Legacy clients that use `initialize` and `Mcp-Session-Id`
continue to work unchanged.

The plugin turns the skills off with `GANYMEDE_MCP_SKILLS=off` (`off`,
`0`, `false` or `no`) in its server's settings, because it ships them
itself and Claude Code would list them twice. With it set, `ganymede mcp`
refuses `server/discover` (as "method not found"), so Claude Code falls
back to `initialize`; the answer doesn't declare the extension, and
`skills/list`, `skills/get` and reads of `skill://` files are refused. Older `ganymede` releases ignore the variable. The
plugin's hooks, `requests` monitor and reviewer agent need the plugin
either way: the MCP server serves skills only.

## Calling a tool from a script

`ganymede mcp call TOOL [ARGS]` calls one tool and prints its text, for
scripts and agent hooks. `ARGS` is a JSON object:

```sh
ganymede mcp call notebook_read '{"path": "journal/flake.ipynb", "since": "3f2a9c0d1b7e4a65"}'
```

It uses `--server`, else a running `ganymede serve --mcp` whose root
holds the current directory (or `--root-dir`), else the server an
agent's `ganymede mcp` started for itself there, which it announces in
`ganymede-mcp-<pid>.json` in the Jupyter runtime dir while it runs. It
starts no server: with none it fails. It exits 1 when the tool reports
an error, after printing the message. `--client NAME` sets the name
recorded in cells' provenance.

### Waking the agent for a request

`ganymede mcp watch` keeps running and prints one line for each
[request](#learning-of-changes-mid-work-and-edits-refused) a person
writes to the agent, in any notebook open in the server under the
current directory (with `--server URL`, in any notebook open in that
server, as for `mcp call`):

```text
Request from "Thomas" in "j.ipynb": "@claude does 2019 change the trend?". Answer it in the notebook with cell_add(path: "j.ipynb", answers: "p").
```

It finds the server as `mcp call` does, every `--every` seconds (2)
asks it for the open requests (`notebook_requests`), and prints a
request once its text has stayed the same for `--settle` seconds (3),
so a person still typing isn't interrupted. The line holds the
request's text on one line, up to 200 characters. A request is printed
once, and again only if the person edits it, or if its notebook was
closed for a while and opened again; an answered one is gone. With no
server, or one that stops answering, it waits for one; a call that
fails (a server without `notebook_requests`, a wrong token) gets one
line on stderr. The journal plugin's monitor runs `GANYMEDE_BIN` when
it is set, as its hooks do. `--client` (default
`claude-code`) is the name a request may use, `@claude` here. The
journal plugin runs it as a monitor, so a Claude Code session learns of
a request while it is idle; with a `ganymede` that has no `mcp watch`
(a release from before it), the monitor exits at once and does
nothing. Whether a monitor's line starts a turn by itself, or waits for
the person's next message, Claude Code doesn't document.

#### Waking the agent on any edit (spike)

`ganymede mcp watch --edits` also prints a line when a person's edits
to a notebook settle, so an agent can respond to an edit that isn't a
request. It is a spike, off by default, to find out whether that helps
or distracts (#794); the journal plugin's monitor passes it when
`GANYMEDE_WATCH_EDITS` is set to anything non-empty:

```text
Edits from "Thomas" in "j.ipynb": 2 cells changed. See what changed with notebook_read(path: "j.ipynb", since: your last read mark).
```

It asks `notebook_requests` with `edits: true`, which adds an
`@@notebook` line for each notebook it read and an `@@edit` line for
each other cell a person last changed, with a hash of the cell's kind
and source but not the text. A notebook the watch sees listed for the
first time is taken as it is; after that, a changed or new cell is
counted until no cell in that notebook has changed for `--settle`
seconds, then one line names who changed how many cells. A request the
agent answers is taken as it is, so the answer isn't an edit, but the
person's later edits to it are. A cell that becomes a request is left
to the request's line. Deleted cells, and cells an agent changed last,
aren't counted. With `GANYMEDE_WATCH_EDITS` set and a `ganymede`
without `--edits`, the monitor still watches for requests.

`cell_add` takes a `mark`: a read mark to move past the new cell, so a
hook that adds a cell for the agent (as the plugin's Bash hook does)
isn't reported to the agent as someone else's edit.

## Tools

[MCP tools](mcp-tools.md) has each tool's parameters.

| Tool | Does |
| --- | --- |
| `notebook_open` | Open a notebook, creating it (and its directories) when missing, with an optional title cell; start or join its kernel. Later calls may leave out `path`. |
| `notebook_read` | The notebook as text: cells with ids, sources and outputs, then a read mark. With `since: <mark>`, only what others changed since that read (see [Changes by others](#changes-by-others)). A notebook in nbformat 4.4 or older has no cell ids on disk; the server makes them up when it opens the notebook, and they stay the same while the MCP session lasts. A session ends after an hour without a request, or when the server stops; after that, read the notebook again for new ids. `ganymede mcp` starts a new session by itself. A new session has no notebook open either, so open or read the notebook again, with its `path`, before calls that leave `path` out. |
| `cell_run` | Run code and return its outputs. Recorded as a new code cell by default; `record: false` runs it as scratch work that leaves nothing in the notebook but shares the kernel's state. `keep_outputs: false` records the code but leaves its outputs out (see [Outputs](#outputs)). `collapse: true` saves the cell with its code collapsed. |
| `cell_add` | Add a Markdown note; `mode: recorded` records a step that ran outside the kernel, such as a shell command. A code cell takes `collapse: true` too. |
| `cell_edit` | Replace a cell's source, keeping the replaced text in the cell's history; `run: true` runs it after, with `keep_outputs` as `cell_run` (see [Outputs](#outputs)). |
| `cell_clear_outputs` | Clear a code cell's outputs and keep them out of the notebook when it runs again; `keep: true` undoes it (see [Outputs](#outputs)). |
| `cell_delete`, `cell_move` | Delete a cell, or move it after another. |
| `kernel_control` | Interrupt, restart, or shut down the kernel. |
| `notebook_run_all` | Restart the kernel and run every code cell in order. A run that restarted, finished and ran every cell with no error stamps the notebook as run from a clean kernel (see [Run from a clean kernel](rooms.md#run-from-a-clean-kernel)). |
| `kernelspecs_list`, `notebooks_list` | The kernels available, and the notebooks in a directory. |
| `cell_snapshot` | Cells as Markdown to show a person: code, images saved as files, tables, text (see [Snapshots](#snapshots)). |
| `notebooks_search` | Cells across notebooks that contain every word of a query (see [Search](#search)). |
| `notebook_publish` | The notebook as one self-contained HTML page, saved under the root (see [Publishing a notebook](#publishing-a-notebook)). |

Each notebook is also a `notebook://<path>` resource, and the `journal`
prompt gives the agent conventions for keeping the record.

`cell_run` waits up to `timeout` seconds (600 by default). A recorded
cell that runs longer keeps running, and its outputs keep arriving in
the notebook. A scratch run that runs longer is interrupted, since its
outputs go nowhere and later runs on the shared kernel would wait
behind it. A scratch run that times out before the kernel started it
(queued behind a recorded cell still running, or a cell run from
JupyterLab) interrupts nothing, so that other run isn't stopped; the
reply says the code runs when the kernel is free.

`notebook_run_all` writes `metadata.ganymede.clean_run` when the whole
notebook ran from a fresh kernel, and removes it after any run of cells
that didn't: `restart: false`, a timeout, or a cell that failed. A call
that fails before running a cell leaves it as it was. Editing a cell
afterwards, or a run that changes a cell's `execution_count`, removes it
too. [Run from a clean kernel](rooms.md#run-from-a-clean-kernel) has the
fields.

Cells run through the server, as the
[execute endpoint](rooms.md#running-cells-into-a-room) runs
them: outputs go into the document as they arrive, and a person watching
the notebook sees them live.

### The app link

`notebook_open` puts one more line after its first line when it can name
the notebook in a way the person's app can open. There are two forms.

On macOS, when the agent runs on the server's own machine (a loopback
caller that isn't proxied, whose `Host` is `localhost`, a `127.x` address,
`[::1]` or absent) and the server knows the notebook's path on disk:

```text
Open in the Ganymede app: ganymede://open?path=/Users/me/journal/2026-12-08-trips.ipynb
```

The path is absolute and percent-encoded (a space is `%20`). The person
opens the link in the Mac app on that machine. Over an SSH tunnel the
server can't tell the caller isn't local, so the agent's side gets a
`path=` link to a file on the server's machine: a known limit.

> [!NOTE]
> **Unreleased.** In the latest release every macOS caller gets the
> `path=` link; from a build of `main` (HEAD) only a caller on the
> server's own machine does.

When the agent reached the server over the network (a non-loopback
address, including `ganymede mcp --server <URL>` with a URL that isn't
`localhost`), on any OS:

```text
Open in the Ganymede app: ganymede://open?server=http%3A//mini.local%3A8888/&notebook=journal/2026-12-08-trips.ipynb
```

`server` is the address the caller used: its scheme, the `Host` it sent
and the server's `base_url`. `notebook` is the notebook's path relative
to the server root, as `/api/contents` takes it, not a path on disk. It
is not called `path` on purpose: an app that predates the link reads
`path` as a file in its own open folder, and without it that app refuses
the link and opens nothing. Both values are percent-encoded.

The server adds the link only for a `Host` that is a valid `host[:port]`
naming no loopback address. A caller behind a reverse proxy on the same
machine has a loopback peer, so the server believes it is proxied only
when `trust_xheaders` is on, the request carries `X-Forwarded-Proto`,
`X-Scheme`, or an `X-Forwarded-For` whose first hop isn't loopback, and
`Host` is such a name; the link then uses `Host`, with `https` when the
proxy says so. A request that `tailscale serve`
forwarded (loopback peer, a `Tailscale-User-Login` the server allows)
gets an `https` link from its `Host` the same way. Without those, a
loopback peer gets no server link, and a caller whose `Host` is refused
gets no line at all, never a path on disk. Nor does any caller that
counts as remote in the [`remote_connections`
count](api.md#authenticate). The server never guesses a name for
itself. The link goes only to the caller that named the server.

> [!NOTE]
> **Unreleased.** The `server=` link is available only from a build of
> `main` (HEAD), not in the latest release.

> [!NOTE]
> **Unreleased in ganymede-ui.** Available only from a build of
> ganymede-ui's `main`, not in its latest release: the app opening
> `server=` links, in the window of the connected machine whose server
> URL matches (ganymede-ui#1385). With no matching machine it says
> which URL it needs and opens nothing: a link never adds a machine.

On other platforms with a loopback caller, no line is added, since no app
there opens a `path=` link. The journal skill gives the person the link
once, after it creates or opens the journal.

How live the app's view is depends on which server it uses. When the app
and the agent share a server (the background server, which serves MCP
by default, or the app's own server with its MCP setting on), the app
joins the same room and edits show as they happen. When
each runs its own server, whichever opens the notebook first owns it, and
the other's copy is read-only, taking in the owner's saves. So when the
agent opened it first, the app shows the agent's saves; see [two servers
on one notebook](rooms.md#two-servers-on-one-notebook).

## Kernel for a new notebook

A notebook `notebook_open` creates starts the kernel the call names.
Without one, it starts its folder's default: the `kernel` in the
nearest `.ganymede.toml`, from the notebook's folder up to the server
root. Without that, the server's default (`--default-kernel`, else the
first kernelspec).

```toml
# journal/.ganymede.toml
kernel = "python3"
```

`kernelspecs_list` reports the folder default and the file that sets it
(for the connection's folder, or `dir`), so an agent can tell a default
someone chose from one it should infer. A file with no `kernel` leaves
the choice to the folder above; an unknown key, or a kernel that isn't
installed, is an error that names the file. The server reads the file
from disk and never above its root, not even through a symlinked folder; it isn't served through the
contents API, since its name starts with a dot. The same rule picks the
kernel for an existing notebook whose metadata names none.

When there is no kernel to start (none named, no folder default, and
the server's default isn't installed), or a kernel the call names isn't
installed, `notebook_open` of a new notebook fails and creates nothing.
If the kernel of a notebook the call just created won't start, or the
notebook can't then be read, the call undoes what it made: it shuts
down a kernel session it started and deletes the notebook, and the error
says "the notebook was removed". Folders it made for the notebook stay,
and the error says so. A session the call joined (one already on that
path, or one another client started while it waited) is left alone; one
that someone joins after the call started it is shut down with it. The
notebook is deleted only if the file is still as the call created it. If
it changed meanwhile (someone saved), the contents aren't a local folder,
or the delete fails, it stays and the error says why. If someone has a
session on its path that the call joined (one another client started
while the call waited, or one left from an earlier file at that path,
since deleting a file doesn't end its session) it stays too. If someone has it open (or its room didn't answer in two
seconds) it stays, and so does the kernel session the call started, as
they may be using both; the file is decided first, so a client joining
before the file is decided can't leave the file without its kernel. A
kernel session started for an existing notebook is shut down too when the
notebook can't be read; the notebook itself is never touched. If a
session can't be shut down, the error says so.
A failed open of any kind (a path that isn't a `.ipynb` too) leaves no
notebook current, not the one open before it, so the next call must pass
`path`.

## Outputs

The notebook keeps each recorded cell's outputs: a journal records what a
run produced, not only the code. The server signs the notebook when it
saves it (see [Trust](rooms.md#trust)), so it opens trusted and its
HTML, JavaScript and SVG outputs render in full in ganymede-ui and
JupyterLab.

Some outputs don't belong in the file: a dump too large to keep, or
values too private to share. `cell_run` and `cell_edit` with
`keep_outputs: false`, or `cell_clear_outputs` after the fact, keep the
cell's code and leave its outputs out. The agent still gets them in the
reply. The cell's `metadata.ganymede.outputs` is `"dropped"`, and later
runs through these tools (`cell_edit` with `run`, `notebook_run_all`)
leave their outputs out too; a person running the cell in a frontend
gets them back. Outputs reach the notebook while the cell runs and are
cleared when it finishes, so a long run can be saved with them in
between: keep credentials out of outputs altogether, or look at them
with `record: false`. A cell still running when the call times out
writes its outputs to the notebook when it finishes; the reply says so,
and `cell_clear_outputs` clears them then.

## Snapshots

`cell_snapshot(ids)` returns cells as Markdown an agent can put in its
reply to a person, without running anything:

- the code, in a fence tagged with the notebook's language (leave it out
  with `code: false`)
- each image output saved as a file and linked with `![...](path)`: PNG,
  JPEG, GIF and WebP as they are, an SVG drawn as a PNG as described in
  [What the agent sees](#what-the-agent-sees)
- a table output (`jupyter.table` and `jupyter.sql` in TypeScript
  notebooks, pandas with `display.html.table_schema` on) as a Markdown
  table read from its rows: each column's name and type, at most
  `max_rows` rows (20 by default), and how many more the source has
  (cdp-kernel says; for pandas, how many more it embedded)
- otherwise an HTML table (pandas, Polars) as a Markdown table, cut to
  `max_rows` rows, with extra header rows such as Polars' dtypes left
  out
- Markdown output as it is, or as text when it is cut at 4,000
  characters
- a Markdown cell as it is, with images it attaches saved and its
  `attachment:` links pointed at them
- other output as plain text, without terminal colors, and a progress
  bar as its last frame; an error as its name and message

The images also come back as MCP image content, whether or not the server
sends images, so an agent can look at a chart before describing it. Files
are named `<notebook>-<cell id>-<n>-<hash>.<ext>` (with characters other
than letters, digits, `-` and `_` made `_`, and the cell id kept to ASCII), so a later snapshot
of a re-run cell doesn't replace an earlier one, and go to `snapshots` in
the outputs directory (readable only by you), or with `dir` to a directory
under the server root, such as `journal/snapshots`, through the contents
API. Links to output images put the path in angle brackets and encode
`#`, `?` and `%`, so the path's characters don't break the Markdown. A
Markdown cell's `attachment:` links are percent-encoded instead (a space
becomes `%20`), so they also work in `<img src>`; decode the path before
opening the file. `dir` isn't allowed in read-only mode.

## Search

`notebooks_search` finds what earlier notebooks found, such as other
journals on the same data, before an agent starts a new one:

```sh
ganymede mcp call notebooks_search '{"query": "workday 2019", "dir": "journal"}'
```

A cell matches when it contains every word of `query`, in any case and
order. `dir` (default: the root) is searched with its subdirectories,
skipping hidden ones and checkpoints. Sources are searched; with
`outputs: true`, text outputs too (streams, the text of results and
displays, and errors). `cell_type` keeps only `code`, `markdown` or `raw`
cells, and `limit` (default 20, at most 200) caps the cells returned.

The reply counts the matches, then lists each matching notebook with its
title (its first heading) and each cell with its index, id, type, where
it matched, and a line of context. `notebook_read` reads a hit in full.
A notebook open in a room is read from the room, so edits not yet saved
count; others are read from disk. A directory reached through a
symbolic link is searched once. A search reads at most 2,000
notebooks and says so when it stops early.

## Publishing a notebook

`notebook_publish` saves the notebook as one HTML page to read and
share, such as a finished journal:

```sh
ganymede mcp call notebook_publish '{"path": "journal/2026-11-09-oklahoma-quakes.ipynb"}'
```

![A journal published as a page: contents on the left, a step recorded outside the kernel, a section heading, and a chart with its code folded above it](images/publish/journal-page.png)

The page has a `# ` heading at the top of the first cell as its title
(else the notebook's name), a table of
contents from its `## ` headings, Markdown cells as prose, and charts,
images and tables inline. Each code cell's code is folded above its
output (`code: "shown"` shows it, `"hidden"` leaves it out). In a
journal, cells a person wrote are marked, and steps recorded outside the
kernel are set apart. It follows the reader's light or dark setting.

It is one file, so it opens anywhere and can be hosted as it is, for
example as a Claude artifact or on a static site. It holds only the
notebook's content:

- cell sources and outputs, and no metadata beyond the kernel's name and
  who kept the journal: no provenance history, ids or signatures
- the server root's absolute path becomes `.`, the home directory `~`,
  and the token `[token]` (when it has 8 characters or more; a shorter
  one is left as it is), wherever they stand as a whole name (not
  `/home/tommy` for `/home/tom`), each directory as given and resolved.
  With [`mcp_token`](#a-token-for-agents-only) set, that token too, as
  `[token]`. Those are all it replaces: it is not a secret scanner, so an
  API key, password or environment variable a cell printed goes into
  the page as it is. Read the page before you share it.

- no network requests: images are embedded, a Markdown image from
  elsewhere becomes a link, and HTML outputs run under a policy that
  loads nothing but their own `data:` images and inline styles
- no script from the notebook: SVG goes in as an image, HTML output in a
  frame that can't run scripts, raw HTML in Markdown as text, and an
  output that needs JavaScript to show (Vega-Lite, widgets) as another
  entry in its bundle or a note that it was left out
- table output (`jupyter.table` and `jupyter.sql` in TypeScript
  notebooks, pandas with `display.html.table_schema` on) as a table of
  its first 100 rows, every value as text, with how many rows there are

The page goes to `published/<name>.html` beside the notebook, or to
`out` (a path under the root ending in `.html`). It replaces an earlier
published page there, but another file only with `overwrite: true`.
`byline` sets the line
under the title (default: today's date). It runs nothing, so run the
notebook first if its outputs may be stale. Not in read-only mode.

### Zooming into images

A click or tap on a chart or image in the page opens it large over the
page, with its description as a caption: SVG charts scale up to fill the
window, other images show up to their own size. In a window under 640px
wide, such as a phone held upright, an image shows at its own size
where the height allows, and scrolls sideways when it is wider. Enter or Space
opens a focused image too. A click anywhere or Escape closes it. Images inside a
link follow the link instead, and images inside an HTML output's frame
don't zoom. Printing leaves the overlay out.

### The page's style

The page's stylesheet is one file,
[`crates/ganymede-nbformat/src/page.css`](https://github.com/tlockney/ganymede/blob/main/crates/ganymede-nbformat/src/page.css):
the site's palette, serif prose, light and dark. The journal plugin's
`page-style` skill carries a copy, with the page's structure and rules,
so an agent writing another page (a report across journals, a summary)
can match it without publishing a notebook.

### Downloading the notebook

The page also carries a copy of the notebook, with a **Download
notebook** button under the title that saves it as `<name>.ipynb`. The
copy keeps to the page's rules, so it is not the file on disk:

- the same replacements (root `.`, home `~`, token `[token]`) in every
  source, output and attachment, except base64 images
- no notebook metadata but the kernelspec, language and (when true)
  `metadata.ganymede.journal = true`, so no recorded parameters
  (`metadata.ganymede.params`), signatures or widget state:
  the notebook runs with its defaults, and opens untrusted
- no cell metadata but a raw cell's format and, on a cell an agent
  wrote, who wrote it (`by`, `mode`), without times or edit history
- outputs with every entry of their bundles, also ones the page shows
  another entry for (such as widgets), but of their metadata only
  display hints such as an image's width and height

A path the root replaced reads `./data/x.csv`, which works when the
notebook sits where the root was; one under the home directory reads
`~/...`, which a kernel may not expand.

The copy is the notebook in the page a second time, so a page with
large images is about twice the size. It is left out with
`code: "hidden"`, since the copy holds the code, and with
`download: false`; `download: true` puts it in with hidden code.

The button saves a plain `.ipynb` in a browser. Hosted as a claude.ai
artifact, the page saves through the artifact's `downloads` capability,
which doesn't take `.ipynb` files, so there it saves a zip holding the
notebook; host the page with that capability declared.

The same page comes from `ganymede nb publish NOTEBOOK` (with `--code`,
`--byline`, `--no-download`, `--download` and `-o`; it replaces the home directory and the notebook's
directory, and writes `<name>.html` beside the notebook by default,
replacing a file there as `jupyter nbconvert` does) and from `GET /nbconvert/html/{path}`, JupyterLab's **Save and
Export Notebook As > HTML**, which takes the same options as query
parameters ([Export](frontends.md#export)).

## Changes by others

A person may edit the notebook in JupyterLab or ganymede-ui while the
agent works.

`notebook_open` and `notebook_read` end with a read mark:

```text
@@read 3f2a9c0d1b7e4a65
```

`notebook_read` with `since: "3f2a9c0d1b7e4a65"` (and `path`, or the
mark's own notebook when left out) returns only the
cells others added, edited or moved since that read, each as an
`@@cell` block whose head has `"change": ["added"]`, `["edited"]`,
`["moved"]` or more than one, and an `@@deleted {"id": ...}` line per
deleted cell. With no changes it says so. Cell sources and types are
compared, not outputs or metadata. A cell is moved when it left the
longest run of cells that kept their order.

Each MCP connection has one mark per notebook, and it keeps its name.
Reading the notebook moves the mark to what was read, and the
connection's own edits (`cell_add`, `cell_run`, `cell_edit`,
`cell_delete`, `cell_move`) move it too, so they are not reported
back. An edit moves only what it changed (`cell_edit` the source,
`cell_move` the place), and a failed edit moves nothing, so someone
else's change to the same cell is still reported. Reading with a mark
makes it the reading connection's mark for that notebook, replacing
any mark the connection had there: the mark it last read with is the
one its edits move. So after `ganymede mcp` starts a new session the
agent's mark keeps following its edits. Another connection to the same server can read with the mark, as
a hook outside the agent would; that read moves the mark as well, so
the agent isn't told the same change twice.

Marks are kept in the server's memory. After a restart, or once more
than 4,096 marks are in use, a mark may be unknown: the read then says
so and returns the whole notebook with a mark to use next. A mark names
one notebook path, so after a rename the old mark is treated the same
way.

### Learning of changes mid-work, and edits refused

Every tool reply but `notebook_read` and `notebook_open` ends with a
line like this when others changed a notebook the connection has open and a mark
for:

```text
@@changed j.ipynb: cells changed by "Thomas" since your last read (1 edited). Call notebook_read(path: "j.ipynb", since: "3f2a9c0d1b7e4a65") before building on it.
```

So an agent in the middle of its work learns of a person's edit on its
next call. The line doesn't move the mark: the read it names does. The
[journal plugin](#the-ganymede-journal-plugin-for-claude-code)'s `PostToolUse` hook makes that read
for the agent and adds the changes as context right after the reply.

`cell_edit`, `cell_delete` and `cell_move` refuse a cell someone else
changed (its source or type) or added since the connection's mark, so
an agent can't overwrite an edit it hasn't seen. The error gives the
cell as it is now and the `notebook_read(since)` call that takes the
change in; after that read, the agent redoes its edit on top. A refused
edit moves no mark. A connection with no mark for the notebook, or one
whose mark the server forgot, isn't checked.

A changed cell's head names who last changed it, as `"by"`, when the
server saw the change while the notebook was open: a person in
JupyterLab or the apps by the name their frontend gives (JupyterLab's
user name), or "a person" when it gives none, except that one who comes
with a [tailnet identity](security.md#tailnet-identity) is named by
their tailnet login (a tagged device by its tags); another agent by the name
its MCP client gave; a change taken in from the file as "another
program (the file)"; a change the server made for someone else, such
as a kernel through the host API, as "the server". The `@@changed`
line names them too, quoted, and adds "and others" when some of the
changes it counts, such as a deletion, have no name. Only a tailnet
identity is vouched for: other frontends may give any name, a tailnet
login included. Names are cut to 64 characters, without
control characters. These are
kept in memory: after a restart, cells nobody has changed since carry
no `"by"`.

A Markdown cell that starts with `@agent`, or `@` and the agent's client
name or its first part (`@claude` for `claude-code`), is a request to
the agent when a person added or edited it through the room since the
agent's mark: its change includes `"request"`, and the `@@changed` line
says "including a request to you". The same text in a cell another
agent or a kernel wrote, or that one of them changed after the person,
or one that was already in the file, is not a request, so a notebook
can't carry instructions to an agent. A deleted cell that comes back
unchanged, as on an undo, keeps the author it had.

`notebook_requests` lists the requests still open in the notebooks open
in the server under the connection's folder (or in one, with `path`),
each as an `@@request {"path": ..., "id": ..., "by": ...}` line and the
cell's text, whose own lines starting `@@` are indented by a space. The agent answers one with `cell_add(answers: "<id>")`:
the new cell goes below the request (unless `after` says otherwise),
and the request gets `metadata.ganymede.request = {"done": <time>,
"answer": <id>, "id": <request id>}`, so it is no longer a request, in
`notebook_requests` or in a change report. Both happen in one edit, and
neither happens when the id isn't an open request from a person to this
agent, or when the person changed the request since the agent's last
read. Editing an answered request doesn't reopen it: to ask again,
write a new cell. A copy of an answered request (pasted, duplicated or
split, so under a new id) is a new request.

A code cell someone else ran since the mark, whose execution count
differs from what the mark saw, is reported with `"ran"` in its change
and its new outputs; the `@@changed` line counts it ("1 ran"), and
`notebook_read(since)` starts "... 0 deleted, 1 ran." The connection's
own runs (`cell_run`, `cell_edit` with `run`, `notebook_run_all`) and
its clearing of outputs move its mark once they finish, so a person's
run of the same cell that lands just as the agent's finishes is taken
as the agent's. Clearing a cell's outputs and count is not a run, nor
is a change to its outputs from another cell's run, and after a kernel
restart a run that gets the count the mark saw isn't seen. Who ran a
cell isn't recorded, so a run alone has no `"by"`.

## What the agent sees

Outputs come back as text in nb-cli's `@@cell` / `@@output` format:
Markdown or plain text, HTML tags stripped, without terminal colors,
and tracebacks cut to the last frames. An output over 4,000 characters is
written to a file named by its SHA-256 hash in `ganymede-mcp-outputs`
in the Jupyter runtime dir (readable only by you), and the reply gives
its path. Images are left out unless the agent's
server was started with `--images`, which sends them as MCP image
content. Kernels can't ask for input.

With `--images`, an SVG output (what Observable Plot, Vega-Lite and
most chart libraries draw) that has no PNG or JPEG of its own goes to
the agent as a PNG, white background, at most 1,600 pixels on its
longer side. The notebook keeps the SVG. Text uses the fonts installed
on the server's machine. Images inside the SVG are drawn only from
`data:` URLs; the server reads no files an SVG names. An SVG over 2 MB,
or one that can't be drawn, is left out, as before.

## Provenance

Notebooks `notebook_open` creates carry `metadata.ganymede.journal = true`
so frontends recognize them as journals even before the first agent cell
lands; opening an existing notebook leaves its metadata alone. Cells an
agent writes carry
`metadata.ganymede.agent = {"by": "<client name>", "mode": "executed" | "recorded" | "note", "at": "<time>"}`,
where the name is the one the MCP client gave when it connected. Scratch
runs leave no cells and run with `store_history: false`, so a kernel
that honours it, as ipykernel and cdp-kernel do, doesn't advance its
execution count. They share the kernel's state: a variable a scratch run
assigns stays defined. Other history is kernel-dependent. With
ipykernel, a scratch result still sets `_`, and `Out[N]`/`_N` for the
next recorded cell's number N, which keeps the scratch value if that
cell has no result. A function a scratch run defines shows as
`Cell In[N]` in tracebacks.

When `cell_edit` changes a cell's source, the source it replaced is kept
in `metadata.ganymede.agent.history`, oldest first, as
`{"source": "<old text>", "by": "<client name>", "at": "<time>"}`: the
replaced text, who replaced it and when. A cell keeps the last 10; an
edit that leaves the source as it was adds none. So a finding the agent
revised in place still shows what it said before, and a UI can show the
revisions. The replaced text is saved in the `.ipynb`: editing a secret
out of a cell with `cell_edit` leaves it in `history` until the metadata
is cleared.

A kernel's [`self.edit`](host-api.md) keeps history the same way, with
`"by": "kernel"`.

## Options

These apply to a server `ganymede mcp` starts itself, so each makes it
start one even when a shared server is running. For `serve --mcp` they
are config keys.

| Flag | Config key | Effect |
| --- | --- | --- |
| `--read-only` | `mcp_read_only` | Read notebooks only: no edits, no execution. |
| `--no-execute` | `mcp_no_execute` | Edit notebooks but run no code. |
| `--images` | `mcp_images` | Send images in outputs to the model. |
| | `mcp_token` | A token `/mcp` accepts and no other route does; see [A token for agents only](#a-token-for-agents-only). |
| `--own-server` | | Start a server even when one is running. |
| `--default-kernel` | | The kernelspec new notebooks start. |

## nb-cli

[nb-cli](clients.md#agent-clis) is another way in: a command-line tool
for agents that talks to `ganymede serve` over the Jupyter API. It
fits agents without MCP, or a person who wants the same commands in a
terminal. [Agents with nb-cli](agents.md) sets it up with Claude Code.
The journaling conventions are the same either way; the plugin's
`journal` skill has them.
