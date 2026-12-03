---
name: notebook-programs
description: Make a notebook act like a function: parameters in, named results out, run from the CLI, HTTP, a link, a Shortcut or another notebook. Use when the person wants a notebook to take inputs, return results, or call another notebook.
---

# Notebooks as programs

A notebook can take parameters and hand back named results, so it runs
like a function: from the command line, from CI, over HTTP, from a link
or a Shortcut on a Mac, and from another notebook. Every one of those
callers uses the same run: a fresh kernel from the notebook's own
kernelspec, the parameters as JSON, and the named results back as JSON.

A run writes nothing back into the notebook unless you ask it to, so the
file on disk keeps its defaults.

## Parameters

The first cell reads the parameters, with defaults so the notebook
still runs on its own. In TypeScript on cdp-kernel:

```ts
const { counter = 'Fremont', days = 30 } = jupyter.params as { counter?: string; days?: number };
```

`jupyter.params` reads the `GANYMEDE_PARAMS` variable the run sets. It
isn't specific to TypeScript: a Python notebook reads the variable and
parses the same JSON. The server knows no language; it passes JSON in.

## Named results

Publish a result by name instead of relying on the last expression:

```ts
// ... the analysis ...
jupyter.result('weekday_drop', -0.19);
```

`jupyter.result` writes an output with the MIME type
`application/vnd.ganymede.result+json`, holding `{ "name":
"weekday_drop", "value": -0.19 }`. A Python notebook writes the same
MIME type, or uses scrapbook's `glue`, which Ganymede reads too. When a
name appears more than once, the last output wins.

## From the command line

```sh
ganymede execute fremont.ipynb -p counter="2nd Ave" -p days=7 --results
# {"path":"fremont.ipynb","status":"ok","results":{"weekday_drop":-0.19}}
```

`-p NAME=VALUE` is repeatable, and a value that parses as JSON is JSON.
`--params-file` takes a JSON object. `--results` prints one JSON line
per notebook, so a script can pipe it to `jq`. Add `-o out.ipynb` or
`--inplace` to keep the executed notebook. In CI, a notebook that fails
fails the job, so a folder of notebooks can be a test suite or a
scheduled report.

## Over HTTP

A running server takes the same run as a request, with its token:

```http
POST /api/notebooks/run
{"path": "fremont.ipynb", "params": {"counter": "2nd Ave", "days": 7}}
```

The answer is the `--results` line: `{ path, status, results, error? }`.
The notebook is read from its open document when someone has it open, so
unsaved edits run, and nothing is written. Pass `"save": "copy"` to keep
the executed notebook under `runs/` (and get its path back as `copy`).

## From a link or a Shortcut

The Mac app opens `ganymede://` links and gives Shortcuts a Run
Notebook with Parameters action. Both use the endpoint above in the
app's own server:

```text
ganymede://run?path=~/notebooks/fremont.ipynb&p.counter=2nd%20Ave&p.days=7
```

The first time a link runs a notebook, the app asks; "Always allow"
covers that notebook and that caller only. With an
[x-callback-url](https://x-callback-url.com) reply, the named results go
back to the caller as JSON, so a Shortcut can run the notebook and use
`weekday_drop` in its next action.

## From another notebook

A notebook can run another one through the server's host API, if it has
been granted that notebook:

```ts
const host = await jupyter.host();
const run = await host!.notebooks.run({ path: 'fremont.ipynb', params: { counter: '2nd Ave' } });
run.results.weekday_drop;
```

`jupyter.host()` is `null` when no server answers. `host.has(method)`
says whether a call is granted. `host.notebooks.results` reads the
results a notebook saved without running it, and `list`, `read` and
`search` find notebooks to run.

`notebooks.run` runs the notebook in a fresh kernel from its own
kernelspec, with `params`, and returns `{ status, results, error?, path?,
copy? }`. `save` is `false` by default: the run's outputs go nowhere but
the result. Pass `{ signal: jupyter.signal }` to let an interrupt stop
the run. A TypeScript notebook can run a Python one if the server has a
Python kernel.

## Grants

A grant says what a notebook's kernel may ask the server for. The
server keeps grants; a notebook can't grant itself. Out of the box a
notebook may list, read, search and read the results of notebooks under
the root, may edit its own cells, and may run none:

```sh
ganymede grant journal/index.ipynb run=reports   # may run notebooks in reports/
ganymede grant journal/index.ipynb read=journal  # reads only journal/ and itself
ganymede grant --list
ganymede grant --revoke journal/index.ipynb run=reports
```

A notebook's own grant replaces the defaults key by key, so it can add
access as well as remove it. A run never widens what its caller holds: a
notebook run from another gets the intersection of both grants, so it
can't reach more than its caller. Runs nest at most 3 deep. The apps set
the same grants under Kernel > Notebook Access….

A notebook may ask for a grant in `metadata.ganymede.host.wants`, for
example `["notebooks.run"]`. That grants nothing: a client shows it and
the person approves it, as trusting a notebook does for outputs.

What comes back from another notebook is data written by whoever ran
it, possibly an agent reading a web page. Treat results as untrusted
input: they are JSON, never HTML.
