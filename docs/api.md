# The API by example

Ganymede serves `jupyter_server`'s REST and websocket API, so its
[REST reference](https://jupyter-server.readthedocs.io/en/latest/developers/rest-api.html)
and the [messaging docs](https://jupyter-client.readthedocs.io/en/latest/messaging.html)
apply. This page shows real exchanges, captured from `ganymede serve`
with ipykernel (the run example with cdp-kernel), so you can see the
shapes without running a proxy. Where Ganymede adds something
`jupyter_server` doesn't have, the example says so.

The examples use a server started like this:

```sh
ganymede serve --root-dir ~/notebooks --port 8888 --token tok
```

## Authenticate

Every request carries the token, in a header or as `?token=`:

```sh
curl -H 'Authorization: token tok' http://127.0.0.1:8888/api/status
```

`GET /api/status` also returns non-secret runtime metadata alongside
`jupyter_server`'s `started`, `last_activity`, `connections`, and `kernels`
keys: `ganymede_version`, `mcp_mode` (`"off"`, `"read_only"`, `"edit_only"`,
or `"full"`), and `tailscale`
(`{"enabled": bool, "allow_count": number, "whois": bool}`). Neither
`token`, `mcp_token`, nor individual `[tailscale] allow` entries are
included.

`GET /api/status` also returns `remote_connections`: the number of open
websockets that come from another machine. It counts connections, not people,
and covers every websocket the server serves: kernel channels, document rooms,
the events socket, terminals, language servers, and the sockets of a machine's
`/machines/{id}/` mount. A connection is remote when:

- its peer address is not loopback (`127.0.0.0/8`, `::1`, or an IPv4-mapped
  loopback address), or the server can't tell the peer;
- it was let in by tailnet identity, which `tailscale serve` forwards from
  loopback;
- it comes from loopback but carries a `Tailscale-User-Login` header, whatever
  `[tailscale] allow` says (only `tailscale serve` sets it, so the request was
  proxied from the tailnet, even when the token let it in);
- with `trust_xheaders`, the first hop of its `X-Forwarded-For` is not
  loopback.

The app's own web view is loopback and isn't counted. An SSH port forward
connects from loopback with nothing to tell it apart, so it counts as local, as
does any other proxy on this machine that adds none of those headers.
`connections` stays `jupyter_server`'s count of kernel-channel clients.

On a clean stop (Ctrl-C or SIGTERM to `ganymede serve`, or the embedding app
stopping its server) the server first closes every open websocket with close
code 1001 (Going Away) and the reason `server shutting down`, then drains open
requests, then stops its kernels. A socket gets 0.75 s to take the close and
0.75 s more for the client's own close, and the stop waits at most 2 s in all
for the sockets to finish, so a client that doesn't answer can't hold it up; a
second Ctrl-C cuts the wait short. Clients that ignore the reason just see the
socket close, as before.

Without the token, the API answers `403`. A browser opening a page with
`?token=` is logged in with a cookie and redirected without the token:

```http
GET /lab?token=tok

HTTP/1.1 302 Found
location: /lab
set-cookie: username-localhost-8888=2|1:0|10:…; expires=…; HttpOnly; Path=/; SameSite=Lax
```

API paths and `/files/` and `/nbconvert/` downloads keep the token, so
`curl 'http://127.0.0.1:8888/files/data.csv?token=tok'` gets the file.

Requests that authenticate with that cookie and change state must also
send the `_xsrf` cookie's value as `X-XSRFToken`.
[Security](security.md#tokens-and-cookies) has the rules.

## List kernelspecs

```http
GET /api/kernelspecs
```

```json
{
  "default": "python3",
  "kernelspecs": {
    "python3": {
      "name": "python3",
      "spec": {
        "argv": ["/usr/bin/python3", "-Xfrozen_modules=off", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
        "display_name": "Python 3 (ipykernel)",
        "language": "python",
        "interrupt_mode": "signal",
        "env": {},
        "metadata": { "debugger": true, "supported_encryption": ["curve"] },
        "kernel_protocol_version": "5.5"
      },
      "resources": {
        "logo-32x32": "/kernelspecs/python3/logo-32x32.png",
        "logo-64x64": "/kernelspecs/python3/logo-64x64.png",
        "logo-svg": "/kernelspecs/python3/logo-svg.svg"
      },
      "resource_dir": "/usr/local/share/jupyter/kernels/python3"
    }
  }
}
```

`spec` is the kernelspec's `kernel.json`, with `metadata` passed through
untouched. `default` is `--default-kernel`, or else the first kernelspec
found.

`resource_dir` is an extra key that `jupyter_server` doesn't send: the
absolute path of the directory holding the kernelspec's `kernel.json`
and logos, the same value `ganymede kernelspec list --json` prints. The
key is left out when the kernelspec has no directory, as for one that a
gateway server or an app's in-app kernel supplies. Clients that don't
know the key, JupyterLab's among them, ignore it. It names a path on the
server's machine, so it goes only to callers the API lets in: the token,
its login cookie, or an allowed tailnet login, and anyone when auth is
off. Those callers can already start kernels.
`GET /api/kernelspecs/{name}` returns the same model for one kernelspec.

When kernels run on a [gateway](reference.md#gateway), the answer has two
more keys that `jupyter_server` doesn't send:

A spec for a kernel that runs on that server has `"gateway": true` beside
`resource_dir`, and one for a kernel of this machine's leaves the key out.
Beside `kernelspecs`, the answer says how the gateway is doing:

```json
{
  "gateway": {
    "name": "work-laptop",
    "reachable": false,
    "error": "gateway: error sending request"
  }
}
```

`name` is `--gateway-name` or the URL's host, never its path, query or
token. `reachable` is false while the gateway doesn't answer, and `error`
then says why, with the URL and token taken out. Before the server's first
refresh ends, `reachable` is false and `error` is null: not checked yet. The kernelspecs are still
the local ones and the last the gateway sent, so a client can say the
remote kernels are missing rather than showing an empty list.

## Start a kernel

```http
POST /api/kernels
Content-Type: application/json

{"name": "python3"}
```

```http
HTTP/1.1 201 Created
location: /api/kernels/5b140482-3d46-486f-8a0c-637e047675f2

{"id": "5b140482-3d46-486f-8a0c-637e047675f2", "name": "python3",
 "last_activity": "2026-10-19T09:04:46.461678Z", "execution_state": "starting", "connections": 0}
```

The reply comes as soon as the kernel process is running, as it does from
`jupyter_server`. The kernel then has `--startup-timeout` seconds to answer;
connect to its websocket meanwhile and watch for `status: idle`. A kernel
that never answers is launched again, up to three times, and is then
reported `status: dead` and removed. A delete, a restart or a session's
kernel change made meanwhile doesn't wait for that: the server stops
waiting for the kernel and goes ahead. A restart cut short this way, by a
delete or by another restart, answers 409; the kernel is still shut down
or restarted. `POST /api/sessions` does the same
for a notebook path, and is what JupyterLab and VS Code call.

Kernel models returned by `/api/kernels` and `/api/sessions` include
`"provider": true` for kernels backed by an external [kernel
provider](kernel-provider.md) (`[kernel_providers]`) and omit the key for OS
subprocess and embedded app kernels.

## Run code over the websocket

Connect to `/api/kernels/<id>/channels?session_id=<your session>` and
send a message with a `channel` key:

```json
{
  "channel": "shell",
  "header": { "msg_id": "req-1", "session": "demo-session", "username": "demo",
              "date": "2026-10-19T09:05:13.051Z", "msg_type": "execute_request", "version": "5.4" },
  "parent_header": {}, "metadata": {},
  "content": { "code": "6 * 7", "silent": false, "store_history": true,
               "user_expressions": {}, "allow_stdin": false, "stop_on_error": true }
}
```

The kernel answers with `status: busy`, `execute_input`, the outputs,
`execute_reply` and `status: idle`. Each carries the request's header as
its `parent_header`. Here is the result:

```json
{
  "channel": "iopub",
  "header": { "msg_id": "00b305a8…_21", "session": "00b305a8…", "username": "username",
              "date": "2026-10-19T09:05:28.823482Z", "msg_type": "execute_result", "version": "5.4" },
  "parent_header": { "msg_id": "req-1", "session": "demo-session", "msg_type": "execute_request", "…": "…" },
  "metadata": {},
  "content": { "data": { "text/plain": "42" }, "metadata": {}, "execution_count": 2 },
  "buffers": []
}
```

iopub messages go to every client connected to the kernel; the
`execute_reply` goes only to the session that sent the request.
[Running a cell](architecture.md#running-a-cell) draws the sequence.
Clients that offer the `v1.kernel.websocket.jupyter.org` subprotocol get
the same messages in its binary framing instead.

## Open a terminal

`POST /api/terminals` starts a shell in a pseudo-terminal and returns its
name:

```http
POST /api/terminals
{"cwd": "projects"}

200 OK
{"name": "1", "last_activity": "2026-10-31T21:02:11.402317Z"}
```

`cwd` is optional. A relative one is resolved against the root dir, and a
missing directory falls back to the root dir. `name` is optional too;
unnamed terminals are numbered from 1, and a name in use is a 409.
`GET /api/terminals` lists them, `GET /api/terminals/<name>` gets one, and
`DELETE /api/terminals/<name>` ends its shell (204).

Connect to `/terminals/websocket/<name>`. Messages are JSON arrays in text
frames, terminado's protocol, which JupyterLab's terminal speaks:

| Direction | Message |
|---|---|
| server → client | `["setup", {}]` first, then the terminal's recent output as one `["stdout", text]` |
| server → client | `["stdout", text]` as the shell writes |
| server → client | `["disconnect", 1]` when the shell exits or the terminal is deleted |
| client → server | `["stdin", text]`, keystrokes |
| client → server | `["set_size", rows, cols]`, the window size |

Any number of clients can attach to one terminal; all see its output. The
shell is `$SHELL` started as a login shell (`powershell.exe` on Windows),
or `terminal_shell` from the [config file](reference.md#config-file).
`terminals_enabled = false` turns the routes off, and they answer 404.
There are no terminals on iOS, where an app cannot start processes.

## Save a notebook

```http
PUT /api/contents/demo.ipynb
Content-Type: application/json

{"type": "notebook", "content": {"cells": [ … ], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}}
```

```http
HTTP/1.1 201 Created
etag: "3f40fb236a2d50da8a8d8648aaa6234dda0aa27fb49c1fe7b2bd98197fe194e3"
location: /api/contents/demo.ipynb

{"name": "demo.ipynb", "path": "demo.ipynb", "type": "notebook",
 "created": "2026-10-19T09:04:53.601383Z", "last_modified": "2026-10-19T09:04:53.601383Z",
 "content": null, "format": null, "mimetype": null, "writable": true, "size": 216,
 "hash": null, "hash_algorithm": null}
```

A save of an existing file answers `200`. To make a save fail rather than
overwrite a file changed on disk since you read it, send back what you
read; both checks are Ganymede's, not `jupyter_server`'s, and a client
that sends neither saves as it would there. With the model's
`last_modified` in the body, a file more than 500 ms newer gets `409`:

```http
HTTP/1.1 409 Conflict

{"message": "conflict: demo.ipynb changed on disk at 2026-10-19T09:05:04.841306Z after the client's copy from 2026-10-19T09:04:54.841383Z", "reason": null}
```

With the `ETag` of a `GET` or a save as `If-Match`, a file whose content
changed gets `412`:

```http
HTTP/1.1 412 Precondition Failed

{"message": "precondition failed: demo.ipynb: content changed, sha256 is now 173c438f…", "reason": null}
```

[Saving a notebook](architecture.md#saving-a-notebook) draws the whole
path.

## Hear of a write

A client that keeps answers per notebook file (a link's "always allow", a
folder grant) has to forget them when something else replaces the file,
and keep them when the server writes it. `/api/events/subscribe` carries
one event per write the server makes, so a client of a `ganymede serve`
hears what an app embedding the server hears from its
[write observer](embedding.md#seeing-the-server-s-own-writes):

```http
GET /api/events/subscribe
Upgrade: websocket
```

```json
{"__schema__": "https://ganymede-server.com/events/write/v1",
 "__schema_version__": 1,
 "__metadata_version__": 1,
 "__timestamp__": "2026-11-27T18:20:31.412Z",
 "path": "reports/package-stats.ipynb",
 "before": "18213:1795803630904000000:8614272",
 "after": "18290:1795803631408000000:8614272"}
```

The envelope is `jupyter_events`': the schema's id and versions, and when
the event was sent, RFC 3339 in UTC. A client that doesn't know the
schema ignores the event, as JupyterLab's event manager does. The data
is the write:

- `path`: the file's contents-API path, as the write named it, relative
  to the server's root and `/`-separated (on a multi-root server,
  `<mount>/<rel>`). It is never canonical or
  absolute, so the event tells a client nothing it could not already
  list.
- `before` and `after`: the file's `file_stamp`, just before the write
  and just after it, or `null` when it couldn't be read: `before` is
  `null` for a file the write made. To find the file on disk, join `path`
  with the server's `root_dir`, from its `jpserver-<pid>.json` in the
  Jupyter runtime directory (on a multi-root server, `jpserver-<pid>.json`
  writes `mounts` (`[{"name", "path"}]`) instead of `root_dir`: match the
  leading `<mount>` segment against `mounts` and join `<rel>` with that
  mount's `path`).

Reported are the writes a client makes through the contents API — a
[save](#save-a-notebook), a copy to a named path, a checkpoint restore —
and the ones that write with no request behind them: a room's autosave, a
run saving its outputs, MCP. Nothing is sent for a write that failed, for
a copy into a directory, a new untitled file, a rename, a delete, or a
directory save. A rename is not reported, so a client that keys its
answers by path loses them on a rename it didn't make itself, which fails
safe.

Events start with the socket: a write that begins after it opens is
sent. A write already under way then is sent only if something was
listening when it began (another client of this route, or an embedding
app's observer), so a client can't count on it.

A client that falls behind — the server wrote faster than it read — is
closed with code `1011` and the reason `missed events`, rather than left
with a view of the files that has gaps in it. One that takes no data at
all for 10 seconds is dropped without a close frame. Either way its view
may be stale: reconnect and re-read what it depends on. Other clients on
the same server are unaffected.

## List mounts

On a multi-root server, `GET /api/mounts` lists the active named mounts
sorted by name without exposing raw host filesystem paths (returns `[]` in
single-root mode or when zero mounts are active):

```http
GET /api/mounts
```

```json
[
  {"name": "Docs", "writable": false},
  {"name": "Work", "writable": true}
]
```

Mounts are mutated only in-process (for example through
[embedding FFI](embedding.md#multi-root-mounts)); no `POST`, `PUT`, `PATCH`,
or `DELETE` routes exist on `/api/mounts`. When a mount is attached or
detached at runtime, `/api/events/subscribe` emits an event in
`jupyter_events`' envelope so open sidebars can refresh `/` without
reloading:

```json
{"__schema__": "https://ganymede-server.com/events/mounts/v1",
 "__schema_version__": 1,
 "__metadata_version__": 1,
 "__timestamp__": "2026-11-28T18:20:00.000Z",
 "action": "added",
 "name": "Work",
 "writable": true}
```

## Download a file

```http
GET /files/images/plot.png?download=1
```

```http
HTTP/1.1 200 OK
content-type: image/png
content-disposition: attachment; filename*=utf-8''plot.png
content-security-policy: sandbox allow-scripts

<the file's bytes>
```

`/files/{path}` serves a file's raw bytes, as `jupyter_server` does.
JupyterLab uses it for Download and Open in New Browser Tab in the file
browser, and for relative images and links in Markdown. The path is a
contents path, with the same root and hidden-file rules as
`/api/contents`. Without `download`, there is no `Content-Disposition`. A
directory gets `400`.

The server streams the file from disk, a chunk at a time, so a large file
costs no memory. It answers a single `bytes` `Range` (`bytes=0-1023`,
`bytes=1024-` or the suffix `bytes=-8`) with `206 Partial Content` and a
`Content-Range`, so a client can read the first N bytes, or a Parquet
file's footer, without the rest. A range that can't be satisfied gets
`416` with `Content-Range: bytes */<length>`. Anything else, such as
another unit, several ranges, a malformed value or a request with
`If-Range`, gets the whole file with `200`. Every file response (`200`,
`206` and `416`) carries `Accept-Ranges: bytes`.

A file whose name gives no type (`.jsonl`, `.ndjson` and `.arrow`, for
example) is checked for UTF-8 from start to end before the first byte is
sent, to choose `text/plain` or `application/octet-stream`, as
`jupyter_server`'s `FilesHandler` does (its default `StaticFileHandler`
sends `application/octet-stream` without checking). Memory stays flat,
but a `HEAD` or `Range` request for such a file on a large file reads
all of it first. Names
with a known type (`.csv`, `.json`, `.tsv`, `.parquet`) don't.

With its default file-backed contents manager, `jupyter_server` serves
`/files` through tornado's `StaticFileHandler`, which answers a single
byte range too. Streaming and `Range` bring `/files` in line with it.

Every response carries `Content-Security-Policy: sandbox allow-scripts`,
as jupyter_server's does. An HTML or SVG file opened from `/files` runs
its scripts in an opaque origin, so it can't read the UI's token or
storage. A page `ganymede nb publish` or MCP `notebook_publish` wrote
(its generator tag in the first 512 bytes) also gets `allow-downloads`,
so its Download notebook button works.

## Check memory and CPU

Ganymede answers [jupyter-resource-usage](https://github.com/jupyter-server/jupyter-resource-usage)'s
two endpoints, which `jupyter_server` has only with that extension
installed. The server's own, counting its child processes, which
include subprocess kernels:

```http
GET /api/metrics/v1
```

```json
{"rss": 104857600, "limits": {"memory": {"rss": 0, "pss": 0}},
 "cpu_percent": 3.2, "cpu_count": 8}
```

One kernel's:

```http
GET /api/metrics/v1/kernel_usage/get_usage/5b140482-3d46-486f-8a0c-637e047675f2
```

```json
{"kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
 "content": {"pid": 41234, "kernel_cpu": 0.0, "kernel_memory": 61865984, "cpu_count": 8,
   "hostname": "studio", "host_virtual_memory": {"total": 34359738368, "available": 18253611008,
   "percent": 46.9, "used": 16106127360, "free": 2147483648}, "host_usage_flag": true}}
```

Memory is resident bytes. CPU is the percent of one core since the
server last measured, so it reads 0 the first time and can pass 100 on
several cores. Requests less than sysinfo's minimum CPU interval apart
(200 ms on most systems) share one measurement.

A kernel that answers `usage_request` on its control channel, as
ipykernel does, is asked first, and its whole `usage_reply` message comes
back with `kernel_id` added: a kernel can hold memory outside its own
process (cdp-kernel runs code in a separate browser target). One that
doesn't answer within two seconds is measured from the host, its process
and that process's descendants, and asked again after a minute; one that
replies with an error is measured from the host until it restarts. A kernel the host has
no process for, an attached or in-process one, gets
`{"content": {"reason": "no_process"}, "kernel_id": ...}`, and one that
answered before but not within ten seconds now gets `"reason": "timeout"`.

## Read a kernel's log

When a kernel dies, the reason is usually in its stderr, which no
Jupyter API carries. This route is a Ganymede extension (`jupyter_server`
answers it 404, so a client can probe for it): the kernel process's
stdout and stderr, outside its cell output, and the server's lines about
the process.

```http
GET /api/kernels/5b140482-3d46-486f-8a0c-637e047675f2/log?after=0&lines=200
```

```json
{"kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
 "lines": [
   {"seq": 1, "time": "2026-11-04T16:41:02.118230Z", "source": "host",
    "text": "started process 41234: python -m ipykernel_launcher -f /run/kernel-5b14.json"},
   {"seq": 2, "time": "2026-11-04T16:41:09.502117Z", "source": "stderr",
    "text": "MemoryError"},
   {"seq": 3, "time": "2026-11-04T16:41:09.517902Z", "source": "host",
    "text": "exited with code 1"},
   {"seq": 4, "time": "2026-11-04T16:41:09.518033Z", "source": "host",
    "text": "the kernel died; restarting it (1/5)"}],
 "last_seq": 4}
```

`source` is `stdout`, `stderr` or `host`. The log lasts across
restarts and keeps its last 1000 lines or 256 KiB, with longer lines cut
at 8 KiB. After a kernel is shut down or left dead, its log stays
readable under its id for the last 32 such kernels, so a client can
read why it died.

Without `after`, `lines` (default 200, at most 1000) returns the newest
lines. With `after`, it returns the oldest lines whose `seq` is above
it, so `after=0` starts from the oldest line kept. To follow the log,
pass the `seq` of the last line you got as `after` (0 before any); when
a page ends before `last_seq`, ask again. A kernel the
server runs no process for, an in-process one or one on a gateway, gets
`{"kernel_id": ..., "lines": [], "last_seq": 0, "reason": "no_process"}`.

## List recent executions

These routes are Ganymede extensions (`jupyter_server` answers them 404,
keeping execution history separate from `/api/kernels`). Each
running kernel keeps a bounded ring buffer of its last 50 executions —
whether started over the kernel websocket, through
`/api/kernels/{id}/execute`, via MCP, or via `/api/notebooks/run`. Both
routes need the token, as the other API routes do.

One kernel's recent executions, newest first (404 when the kernel is
unknown or has shut down):

```http
GET /api/kernels/5b140482-3d46-486f-8a0c-637e047675f2/executions
```

```json
[
  {
    "execution_id": "req-2",
    "kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
    "notebook": "reports/package-stats.ipynb",
    "cell_id": "cell-2",
    "run_by": "claude-code",
    "started_at": "2026-11-28T17:10:04.120411Z",
    "finished_at": null,
    "status": "running"
  },
  {
    "execution_id": "req-1",
    "kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
    "notebook": "reports/package-stats.ipynb",
    "cell_id": "cell-1",
    "run_by": "demo",
    "started_at": "2026-11-28T17:10:01.004819Z",
    "finished_at": "2026-11-28T17:10:01.215092Z",
    "status": "ok"
  }
]
```

Recent executions across every running kernel, newest first:

```http
GET /api/executions?limit=25
```

- `status` is `running`, `ok`, `error`, or `aborted`. While `running`,
  `finished_at` is `null`.
- `notebook`, `cell_id`, and `run_by` are `null` when unknown. On the
  websocket, `cell_id` comes from `metadata.cellId` (or
  `metadata.cell_id`), `notebook` from the kernel's session, and `run_by`
  from the caller's tailnet login or `header.username`.
- `?limit=` caps the number of returned records (up to 50 on
  `/api/kernels/{id}/executions`; default 50 and up to 500 on
  `/api/executions`).
- When a kernel shuts down or dies and leaves the server, its execution
  history is dropped with it so memory stays bounded.

## Run a notebook

Ganymede's own route: the notebook runs top to bottom in a fresh kernel
with `params`, and the answer carries its named results
([Notebooks as programs](programs.md)). Nothing is written to the
notebook.

```http
POST /api/notebooks/run
Authorization: token tok

{"path": "reports/package-stats.ipynb", "params": {"pkg": "hono"}}
```

```json
{"path": "reports/package-stats.ipynb", "status": "ok",
 "results": {"package": "hono", "latest": "4.13.18", "stable_releases": 415,
             "first_release": "2021-12-14", "weekly_downloads": 104726612}}
```

A run that fails after its kernel started is still `200`, with what was
published before the failure and the error:

```json
{"path": "reports/package-stats.ipynb", "status": "error", "results": {},
 "error": "cell 4 failed: TypeError: Cannot convert undefined or null to object"}
```

Add `"expect": {"results": {...}, "tolerance"?: {...}}` and the answer
also holds `"checks"`, each listed result's expected and actual value and
whether it matched. A failed check is still `200` with `"status": "ok"`;
read `checks.passed`. Unlisted keys, tolerances and errors are in
[Expected results](reference.md#expected-results). Through a machine's
mount, the machine's own server must support `expect`: an older one
ignores it and answers without `checks`, so treat a missing `checks` as
a failure.

To stop a run from the client, name it with `"id"` and send `DELETE
/api/notebooks/run/{id}`; the run answers `"status": "error"` and its
kernel goes.

A notebook that can't be read is `404` before any kernel starts:
`{"message": "cannot read reports/missing.ipynb as a notebook", "reason": null}`.
[Parameters and named results](reference.md#parameters-and-named-results)
has `timeout`, `save` and every status.

## Grant a notebook access

Ganymede's own route: what a notebook's cells may reach through the
[host API](host-api.md), set per notebook. `PUT` replaces the notebook's
own grant; each key it names replaces the server's default (`defaults`,
from `[host]` in the config).

```http
PUT /api/host/grants/reports/package-stats.ipynb
Authorization: token tok

{"read": ["reports"], "run": []}
```

```json
{"path": "reports/package-stats.ipynb",
 "grant": {"read": ["reports"], "run": []},
 "defaults": {"read": [""], "edit_self": true, "run": []}}
```

`GET` answers the same shape, and `DELETE` removes the grant
(`"grant": {}`). A `GET` of a notebook whose file was replaced outside
Ganymede drops its stale grant and answers `{}`
([Per notebook](host-api.md#grants)). A missing notebook is `404`. A server whose
[file ids](rooms.md#file-ids) live only in memory answers `409` to `PUT`
and `DELETE` before it looks for the notebook, since the grant wouldn't
outlive it. [The host API](reference.md#the-host-api) has the keys and
the rest of the errors; `ganymede grant` does the same from the command
line.

## Check for a newer release

Off by default. With `check_for_updates` on, `ganymede serve`, `lab` and
`ui` ask GitHub for the latest release's version once at start and then
once a day, and this endpoint reports what they found. It needs the
token, as the other API routes do.

```http
GET /api/update
Authorization: token ***
```

```json
{"enabled": true, "running": "0.18.0", "latest": "0.19.0",
 "update_available": true, "checked_at": "2026-11-28T01:00:00Z",
 "last_check_failed": false, "main_build": false}
```

`enabled` is `false` when `check_for_updates` is off, and when the
server was given no way to check: an app embedding the server never
checks, since the Mac app updates with Sparkle. `latest` and `checked_at`
are `null` until a check answers, and stay at the last good answer when
a check fails, which sets `last_check_failed`. `main_build` is `true`
for a build of `main`, which is not checked: its next release is the
latest main build, and that is only known once it is downloaded.
`update_available` says `latest` is newer than `running`. Nothing is
downloaded or installed; a person runs `ganymede update`.
[Security](security.md#update-check) has what the request carries.

## Restart the server

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

`ganymede serve` on Linux and macOS runs its program again and keeps its
kernels ([Restart the server and keep
kernels](kernels.md#restart-the-server-and-keep-kernels)). It takes the
same authentication, `Origin` and XSRF checks as other requests that
change state.

```http
POST /api/server/restart
Authorization: token ***
Content-Type: application/json

{"end_kernels": false}
```

The body is optional. A caller chooses neither the program nor its
arguments: they are the ones the server was started with.

| Status | Meaning |
| --- | --- |
| `202` | `{"kept": [ids], "ended": [ids]}`. The restart follows. |
| `409` | `{"message", "reason", "kernels"}`. `reason` is `busy` (`kernels` are running a cell or starting, or cells are queued or a run is under way; a run that has no kernel yet names none; `end_kernels` doesn't override it), `would_end` (`kernels` can't be carried over and `end_kernels` isn't `true`) or `restarting` (a restart or stop is under way). |
| `422` | `{"message"}`: the program at the server's path refused its arguments or config, couldn't open the log file or listen on a changed address, would serve another root directory or other mounts (which takes a full restart), failed, or took more than 10 seconds. |
| `501` | `{"message"}`: this server can't restart in place. |

While a restart is being decided or done, requests that start a kernel or
run a notebook's cells answer `503`. A [connected
machine](embedding.md#connected-machines)'s proxy does not forward this
route, so restart a machine on the machine.

After a `202`, websockets close with code 1001 and the reason `server
restarting`. `GET /api/status` gives a different `started` once the new
server answers.

## Every route

What `ganymede serve` answers, beyond the examples above:

- `jupyter_server`'s: `/api` (public), `/api/status`, `/api/me`,
  `/api/config/{section}`, `/api/nbconvert`, `/api/events/subscribe`
  ([Hear of a write](#hear-of-a-write)),
  `/login`, `/logout`, `/api/kernelspecs[/{name}]`,
  `/kernelspecs/{name}/{file}`, `/api/kernels` with `interrupt`,
  `restart` and the `channels` websocket, `/api/sessions`,
  `/api/contents/{path}` with checkpoints and `trust`, `/files/{path}`,
  `/nbconvert/{format}/{path}` for `script`, `markdown` and `html`
  ([Export](frontends.md#export)),
  `/api/terminals` and `/terminals/websocket/{name}`.
- Extensions' routes, with no Python behind them: `jupyter-lsp`'s
  `/lsp/status` and `/lsp/ws/{name}`; `jupyter-collaboration`'s
  `/api/collaboration` rooms with `/api/fileid/*`, and
  `jupyter-server-documents`' `/api/kernels/{id}/execute`, with Ganymede's
  `wait`, room-source and `by` (who runs the cells) extensions
  ([Live editing and document rooms](rooms.md)); `jupyter-resource-usage`'s `/api/metrics/v1`.
- Ganymede's own: `/api/mounts` ([List mounts](#list-mounts)),
  `/api/kernels/{id}/log`, `/api/kernels/{id}/executions`
  and `/api/executions` ([List recent executions](#list-recent-executions)),
  `/api/notebooks/run`, with `DELETE /api/notebooks/run/{id}` to stop a run
  ([Run a notebook](#run-a-notebook),
  [Parameters and named results](reference.md#parameters-and-named-results)),
  `/api/update` ([Check for a newer release](#check-for-a-newer-release)),
  `/api/collaboration/rooms`, which lists the open rooms ([Listing open
  rooms](rooms.md#listing-open-rooms)),
  `/api/collaboration/recovery`, which lists, returns and discards the
  copies of edits a room could not save ([Saving and
  recovery](rooms.md#saving-and-recovery)),
  `/api/server/restart` ([Restart the server](#restart-the-server)),
  `/api/host/grants/{path}` ([Grant a notebook access](#grant-a-notebook-access),
  [The host API](reference.md#the-host-api)),
  and `/mcp` with `--mcp` ([Agents over MCP](mcp.md)).
- With JupyterLab (`ganymede lab`): the page, `/static/lab`,
  `/lab/extensions/{name}`, and `/lab/api/` `settings`, `workspaces`,
  `translations`, `themes`, `listings`, `plugins`, `licenses`.

The kernel websocket speaks `v1.kernel.websocket.jupyter.org` when the
client offers it, and the legacy JSON framing otherwise. JSON bodies are
parsed whatever their `Content-Type`, because `@jupyterlab/services`
omits the header on some requests. [Security](security.md) has how
requests are authenticated and which `Host` and `Origin` are accepted.

### Execute checks the hash again before each run

`/api/kernels/{id}/execute` checks a cell's `source_hash` again when the
cell's turn comes, and skips a cell that changed while it was queued,
with the rest of its batch. This differs from
`jupyter-server-documents`, which runs the source the cell has then. The
`wait` answer lists such cells under `skipped`, the room shows
`execution_skipped` on them (in the room only, never saved), and a cell
that ran has the hash of its source saved as
`metadata.ganymede.ran_source_hash`. [A cell that changed while
queued](rooms.md#a-cell-that-changed-while-queued) has the details.
