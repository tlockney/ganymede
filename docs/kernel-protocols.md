# Kernel protocols

What a kernel has to do to take part in Ganymede, written so you can
implement it in any language without reading cdp-kernel. A kernel needs
none of this to run notebooks: Ganymede speaks the standard Jupyter
messaging protocol to any kernel ([Other kernels](kernels.md)). Each
section here adds one feature, and a kernel can implement any of them
alone.

| Protocol | Name | What it gives a notebook | Needs kernel subshells |
| --- | --- | --- | --- |
| [Run contract](#run-contract) | `GANYMEDE_PARAMS`, `application/vnd.ganymede.result+json` | Parameters in, named results out | No |
| [Table output](#table-output) | `application/vnd.dataresource+json` | A table the apps show with sorting and typed columns | No |
| [Table paging](#table-paging) | comm target `ganymede.table.v1` | The rest of a cut table, a page at a time | No |
| [Host API](#host-api) | comm target `ganymede.host.v1` | A cell asks the server for notebooks | Yes |
| [Device API](#device-api) | comm targets `ganymede.device.v1`, `ganymede.device.v1.calls` | A cell asks the app for the device's features | Yes |

A kernel that implements none of these still works. A kernel that
ignores one loses only that feature: its notebooks show plain output.

## Run contract

A run is a notebook executed top to bottom in a fresh kernel, from
`ganymede execute`, `POST /api/notebooks/run` or the host API's
`notebooks.run`. [Notebooks as programs](programs.md) is the user's view.
This is the kernel's.

**Version:** unversioned. The MIME types and the variable carry no
version; new fields are optional, and a breaking change would take a new
name.

### Parameters

The server sets the environment variable `GANYMEDE_PARAMS` when it
launches the kernel for a run.

- **Value:** one JSON object, written compactly (`{"day":"mon","n":7}`),
  as text. It is `{}` for a run with no parameters, so a kernel never
  inherits a parent run's value. A kernel the server starts for a person
  at a notebook, not for a run, may not have the variable at all.
- **Types:** any JSON value under each key. The command line's
  `-p NAME=VALUE` reads VALUE as JSON when it parses and as a string
  otherwise, so `-p n=7` gives the number 7 and `-p n=seven` the string
  `"seven"`. Over HTTP and the host API, `params` is a JSON object and
  its values arrive as sent. A `params` that is not an object is
  refused: `400` over HTTP, error code `failed` from the host API's
  `notebooks.run`, and an error exit from the command line.
- **Limit:** 32,767 bytes of JSON. A larger set fails the run before a
  kernel starts, with "pass a path to a file instead": `400` over HTTP,
  `failed` from `notebooks.run`, an error exit from the command line.
- **Record:** the executed notebook keeps the parameters in
  `metadata.ganymede.params`. The kernel doesn't write this.

A kernel reads the variable when a cell first asks for it, not when it
starts. An empty or missing variable means `{}`. A value that isn't JSON,
or isn't an object, should fail the cell that reads it with a message
that says so, as cdp-kernel's does, and not fail the kernel.

### Named results

A kernel publishes a result as a `display_data` (or `execute_result`)
output whose bundle holds the MIME type
`application/vnd.ganymede.result+json`:

```json
{
  "output_type": "display_data",
  "metadata": {},
  "data": {
    "application/vnd.ganymede.result+json": { "name": "weekday_drop", "value": -0.19 },
    "text/plain": "weekday_drop = -0.19"
  }
}
```

| Field | Type | Rule |
| --- | --- | --- |
| `name` | string | Required, not empty. An entry without one is ignored. |
| `value` | any JSON | Optional. A missing `value` reads as `null`. Send JSON only: no `NaN`, no functions. |

- Add a `text/plain` entry, so a frontend that doesn't know the type
  shows something.
- When a name appears more than once in a run, the last output wins.
- The server reads results from the cells the run executed, in order. A
  failed run reports what its cells published before the failure.
- Python scrapbook's `application/scrapbook.scrap.json+json` and
  `application/scrapbook.scrap.text+json` bundles, `{ "name", "data" }`,
  are read too, as a result named `name` with value `data`. When one
  bundle holds both, the Ganymede type wins. A kernel that is not Python
  has no reason to write them.
- A result is data written by whoever ran the notebook, possibly an
  agent reading a web page. Readers treat it as untrusted JSON, never
  HTML.

### What the server answers

`ganymede execute --results` prints one line per notebook, and `POST
/api/notebooks/run` and `notebooks.run` answer with the same object:

```json
{ "path": "reports/daily.ipynb", "status": "ok", "results": { "weekday_drop": -0.19 } }
```

`status` is `"ok"` or `"error"`. An error adds `error` (a string), and
`results` holds what the cells published before it. `"save": "copy"` in
the request adds `copy`, the path of the executed notebook under `runs/`.

## Table output

**Version:** unversioned. The MIME types carry no version; new fields,
including new keys under `ganymede`, are optional, and a breaking change
would take a new name.

A table is one output with three representations in one MIME bundle, so
every reader has something to show:

| MIME type | For |
| --- | --- |
| `application/vnd.dataresource+json` | The Ganymede apps, which draw a sortable table, and `ganymede nb publish` |
| `text/html` | JupyterLab, VS Code, GitHub: a plain table of head and tail rows |
| `text/plain` | Agents and consoles: shape, column types, head and tail rows |

[Tables and charts](data-output.md) is the design. The data resource is
the Frictionless Table Schema with Ganymede's own `ganymede` key:

```json
{
  "schema": { "fields": [{ "name": "day", "type": "string" }, { "name": "count", "type": "integer" }] },
  "data": [{ "day": "Mon", "count": 412 }, { "day": "Tue", "count": 398 }],
  "ganymede": { "rows": 52410, "shown": 2, "title": "Crossings", "page": "3f5a…" }
}
```

| Key | Type | Meaning |
| --- | --- | --- |
| `schema.fields` | array of `{ name, type }` | The columns, in order. The apps need `name`; `type` is optional. |
| `data` | array | The embedded rows. Each row is an object keyed by field name, or an array in field order; the apps read both. |
| `ganymede.rows` | integer | The source's row count. When it is more than `data` holds, the table is cut. |
| `ganymede.shown` | integer | How many rows `data` holds. |
| `ganymede.title` | string, optional | A caption. |
| `ganymede.page` | string, optional | The id of the kernel's copy of a cut table, for [paging](#table-paging). |

`type` is one of the Table Schema types a kernel writes: `string`,
`integer`, `number`, `boolean`, `date`, `datetime`, `time`, `duration`,
`array`, `object`. The apps right-align `integer` and `number` columns,
sort them as numbers, and sort other columns as text unless both values are numbers (booleans as false, then true). A column name is
unique: the second `id` in a join is `id_1`.

Cell values follow Table Schema JSON, with these rules, which paging
repeats:

- `null` for a missing value.
- `date` as `YYYY-MM-DD`, `datetime` as an ISO 8601 UTC string, `time` as
  `HH:MM:SS[.fraction]`.
- An integer past 2^53 as a decimal string, so no digit is lost. `NaN`,
  `Infinity` and `-Infinity` are the strings `"NaN"`, `"Infinity"` and
  `"-Infinity"`.
- A nested value (`array`, `object`) as JSON.
- A string is cut at 1,000 characters, with `…`.

### The cap

cdp-kernel embeds 1,000 rows by default, up to 10,000 when asked, and
stops earlier at 1,000,000 bytes of JSON. Another kernel may pick its own
cap, but it must set `ganymede.rows` above `ganymede.shown` when it cuts,
so the footer never presents a cut table as the whole.

## Table paging

A kernel that keeps a cut table can serve the rest of it. The viewer
opens a Jupyter comm to the target `ganymede.table.v1` and asks for rows
by offset, with an optional sort. The target name carries the version: a
change that old viewers can't read would be `ganymede.table.v2`, which a
kernel can serve beside this one, and a viewer opens only the version it
knows. A kernel with no `ganymede.table.v1` target answers the open with
`comm_close`, and the viewer keeps to the embedded rows.

### Opening

The viewer sends `comm_open` with `target_name: "ganymede.table.v1"` and
this data, `id` being the output's `ganymede.page`:

```json
{ "id": "3f5a…" }
```

If `id` is not a string the kernel holds, the kernel replies on the new
comm and then closes it:

```json
{ "error": "The kernel no longer has this table: run the cell again to page through it." }
```

This reply has no `request`. The viewer takes an error without a
`request` as the kernel refusing the table.

### Request

Over the open comm, as `comm_msg` data:

```json
{ "request": 7, "offset": 100, "limit": 50, "sort": { "column": "count", "descending": true } }
```

| Field | Type | Rule |
| --- | --- | --- |
| `request` | integer, chosen by the viewer | Echoed in the reply. The viewer counts up from 1 and matches replies to requests by it. |
| `offset` | integer, at least 0 | First row, in the sorted order when `sort` is given. Required. A value past the end gets an empty page. |
| `limit` | integer, at least 1 | Rows wanted. Optional, 1,000 when missing; the kernel gives at most 1,000. The apps ask for 50. |
| `sort` | object, optional | Absent or `null` is the source's order. |
| `sort.column` | string | A field name. |
| `sort.descending` | boolean | `true` for descending; anything else is ascending. |

### Reply

Success:

```json
{ "request": 7, "offset": 100, "total": 52410, "rows": [[ "Mon", 412 ], [ "Tue", 398 ]] }
```

| Field | Meaning |
| --- | --- |
| `request` | The request's. |
| `offset` | The request's `offset`, as asked. When the offset was past the end, the page is empty. |
| `total` | The table's row count now. The table is the live value, so a later cell can change it; the viewer takes `total` over the output's `ganymede.rows`, and when it differs, treats the embedded rows as out of date and takes every page from the kernel. |
| `rows` | An array of rows, each an array in field order, with cells encoded as in [Table output](#table-output). |

Failure, for one request:

```json
{ "request": 7, "error": "offset and limit must be whole numbers" }
```

The comm stays open after these errors:

- `offset and limit must be whole numbers`: `offset` or `limit` is not
  an integer in range.
- `no column "x"`: `sort.column` names no field.
- `sorting is offered up to 1,000,000 rows`: the table is too big to
  sort. The apps show the message, drop the sort and go on paging in the
  source's order.
- Any other message from reading the table.

When the kernel has dropped the table since the open (it keeps the last
16 tables it showed, and a restart loses all), the reply is `{ "request",
"error": "The kernel no longer has this table: ..." }` and the kernel
closes the comm. The viewer tells this error by its first words, "The
kernel no longer has this table", and keeps to the embedded rows. A
kernel that serves paging should begin its message with those words.

### What the kernel keeps

- A table is kept under its id when it is cut and shown, not when it is
  only built. A redisplay (an update of the same display id) keeps its
  id. The Python client gives the new table its own id when another
  output was given the old one too.
- The last 16 tables are kept; the oldest goes first. Each request looks
  its table up again, so an open comm doesn't keep an evicted table.
- Sorting reads the whole column and is offered up to 1,000,000 rows.
  Ties keep the source's order. Nulls, and values that are not numbers in
  a numeric column, sort last in either direction; integers sent as
  strings compare exactly. cdp-kernel keeps the last two sort orders.
- A kernel without subshells, or a cell holding the thread, answers
  after the cell ends. The viewer starts a 30 second timer for the first
  reply only while the kernel is idle, and after one reply waits as long
  as it takes. Paging doesn't need a subshell: the apps put the comm on
  one when the kernel lists `kernel subshells`, and cdp-kernel answers
  there while an awaiting cell runs.

### What the viewer does

Only a trusted output pages through the kernel: an output from a file
nobody trusted opens no comm. The apps page when `ganymede.page` is set
and `ganymede.rows` is more than `data` holds. A comm that closes, a
kernel restart, or no answer in time sends the table back to its embedded
rows, and the next page or sort tries the kernel again where the cause
was no kernel or no answer.

After any error on an unsorted request, the viewer closes its comm and
falls back to the embedded rows, with no retry (the retry above is only
for no kernel or no answer). A closed comm on a sorted request does the
same. Any other error on a sorted request drops the sort
and shows the error's message, and the viewer goes on paging in the
source's order.

## Host API

`ganymede.host.v1` lets a cell ask the Ganymede server for things: list,
read, search and run notebooks, and edit its own cells, under a grant
the server checks. The kernel holds no token.

- **Comm target:** `ganymede.host.v1`. The server opens it with
  `comm_open` after the kernel's first `kernel_info_reply`, with its
  `hello` reply as the open's data. A kernel with no such target answers
  with `comm_close`.
- **Messages:** calls `{ id, method, params }` and `{ id, cancel: true }`
  go from the kernel on iopub; replies `{ id, result }` or `{ id, error:
  { code, message } }` come back on shell.
- **Needs subshells:** yes. A cell awaiting a call is still running, so
  the server sends its open and replies on a kernel subshell, and only
  to a kernel that lists `kernel subshells` in its `supported_features`.
  Ganymede's in-app Python (Pyodide) kernel lists it. It has one event
  loop, so a subshell there handles comm messages while a cell awaits,
  and queues cells as the main shell does.

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release, where the in-app Python kernel lists no
  > `kernel subshells` and gets no host comm.

- **Version:** the target name, and `protocol` in `hello`. New methods
  are added to `hello`'s `methods` list, and a client asks `hello` before
  it calls.

The message shapes, methods, grants and errors are in
[A host API for kernels](host-api.md#transport-a-comm-the-server-opens)
and its [calls](host-api.md#the-calls).

## Device API

`ganymede.device.v1` lets a cell ask the app it is shown in for the
device's features: the clipboard, dialogs, sounds, files and so on. A
kernel inside the app calls the native host directly. A kernel behind a
server reaches the app through the notebook page that shows it.

- **Comm targets:** `ganymede.device.v1` for the kernel's announce
  (`{ protocol: 1 }`), and `ganymede.device.v1.calls`, which the kernel
  registers and the app opens, for the calls. The kernel doesn't open the
  comm that carries calls, because a comm a kernel opens goes to every
  client on it.
- **Messages:** `{ id, method, params }` and `{ id, cancel: true }` from
  the kernel; `{ id, result }` or `{ id, error: { code, message } }`
  back; `{ ping: n }` from the kernel and `{ pong: n }` back, to notice a frontend that vanished.
- **Needs subshells:** yes, for a cell that awaits a call. Kernels without
  them get calls that reject `unavailable`.
- **Version:** the target name, and `protocol` in the announce.

The methods, the error codes and the announce handshake are in
[the device protocol](https://github.com/tlockney/ganymede/blob/main/apps/web/packages/device/docs/protocol.md#over-a-jupyter-comm-remote-kernels).

## Implementing a kernel

Which parts to do first:

1. Read `GANYMEDE_PARAMS` and write named results. Both are a few lines
   and make a notebook runnable as a program.
2. Write `application/vnd.dataresource+json` for tables, with
   `text/plain` and `text/html` beside it.
3. Add paging if your tables can be large and held in the kernel.
4. Add the host and device clients if cells should call the server or
   the app. They need subshells (JEP 91).

[cdp-kernel](https://cdp-kernel.org) is the reference implementation of
the run contract, tables, paging and the host client. For Python, [the
Python client](python-client.md) has the run contract, tables and
paging. The device client is `@tlockney/ganymede-device/remote` in
[`apps/web/packages/device`](https://github.com/tlockney/ganymede/tree/main/apps/web/packages/device).
[Other kernels](kernels.md) lists what a kernel like ipykernel gets
without them.

> [!NOTE]
> **Unreleased.** The Python client is available only from a build of
> `main` (HEAD), not in the latest release.
