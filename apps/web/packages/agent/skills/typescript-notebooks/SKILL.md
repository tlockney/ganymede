---
name: typescript-notebooks
description: Write TypeScript cells in a cdp-kernel notebook: imports, results, output helpers, tables, charts, SQL and widgets, and what each runtime can do. Use when a task needs TypeScript code in a notebook cell.
---

# TypeScript in cdp-kernel notebooks

A TypeScript notebook cell is written as TypeScript and run as
JavaScript. Types are stripped, not checked, so a type error never stops
a cell; a runtime error does.

Cells accept TypeScript, TSX, enums and top-level `await`. A later cell
can declare a name again with `const`, `let` or `import`, whichever an
earlier cell used: top-level `const` and imports run as `let`, so a
top-level `const` can be reassigned from another cell. A name declared
with `var` or `function` can only be declared again with `var` or
`function`.

## Results

A cell's last expression is its result, shown under the cell. A trailing
semicolon doesn't hide it. A cell ending in a declaration has no result.
`console.log` prints as the cell runs. On Bun, and in the browser and
in-app kernels that share its model, only an expression statement at the
very end of a cell is shown.

To keep an output out of the notebook while still running the code, run
it with the agent's `kernel_execute` tool instead of a cell.

## Check before you run

The kernel can answer questions about code before a cell runs, as an
editor's language server does. Use them before running code, instead of
running it to find out whether it works:

- `code_check` type-checks the code you are about to write, or an
  existing cell, against the cells that ran. Each error comes as
  `line:column severity TS<code>: message`. It needs the notebook's type
  errors on, and a kernel that checks.
- `code_inspect` describes the name at a code-point cursor in some code —
  its type and documentation — so you can check an API before calling it.
- `code_complete` lists the kernel's completions at a cursor, with their
  types, and says which code points a chosen one replaces.
- `code_definition` finds where a name in a cell is defined, naming each
  place by notebook cell index, line and column, with that line's text.

None of them runs the code or needs approval. A type error doesn't stop
a cell, since types are stripped, but it is usually a mistake worth
fixing before the cell runs.

To look at a data file before writing cells that read it, `data_query`
runs one read-only SQL statement on the app's in-app DuckDB: its columns
and types (`DESCRIBE 'file.csv'`) and a sample (`SELECT * FROM 'file.csv'
LIMIT 5`). Each call starts a fresh session and needs no approval. Still
put the query you keep in a notebook cell with `jupyter.sql`, so the
notebook shows the work.

## Imports

Import specifiers can be `./local.ts`, bare packages from the notebook's
`node_modules`, `node:` builtins, and `npm:pkg@range` or
`jsr:@scope/pkg@range`.

- On Node, `npm:` and `jsr:` install on first use into
  `~/.cache/cdp-kernel/npm`. An exact version (`npm:react@19.0.0`)
  installs exactly that version. A range (`npm:react@19`) is resolved the
  first time it is imported and stays at that version, even as other
  packages are installed later. Pin an exact version so the notebook
  re-runs the same way, and commit a `cdp-kernel.lock.json` beside the
  notebook when the folder has one; it records each range's resolved
  version.
- On Deno they use Deno's global cache, unless the notebook is in a
  Deno project (`deno.json` or `deno.jsonc` at or above it), whose import
  map and `compilerOptions` then apply. Deno keeps no lockfile, so write
  an exact version there.
- On Bun they install with `bun add` into `~/.cache/cdp-kernel/bun`.
- In a browser or the in-app kernel, `npm:`, `jsr:` and bare package
  names load from a CDN, esm.sh by default. Relative imports and URLs
  load as they are, and a page can map specifiers to modules it serves
  itself (Ganymede maps the chart and SQL libraries so they work
  offline).

Import in the cell that first uses the package, or in a helper cell near
the top when several cells use it, not in a probe.

## Output helpers

The global `jupyter` (a port of `Deno.jupyter`) builds rich output:

```ts
jupyter.md`## Results\n\nAverage: **${avg.toFixed(1)}**`; // Markdown
jupyter.table(rows, { title: 'Weekly failures' }); // a table
jupyter.chart(spec); // a chart, as SVG
await jupyter.sql`select …`; // SQL, shown as a table
jupyter.html`<b>${escapeHTML(text)}</b>`; // HTML, not escaped for you
jupyter.svg`<svg xmlns="http://www.w3.org/2000/svg">…</svg>`; // SVG; keep the xmlns
await jupyter.display(value); // show now, mid-cell
await jupyter.display(v, { display_id: 'p', update: true }); // update in place
jupyter.image('chart.png'); // PNG or JPEG from a file or bytes
```

Each value can be the cell's last expression or passed to
`jupyter.display`. This guide covers the common helpers; for any other
helper or option, read its entry with `reference_read` (for example
`reference_read('jupyter', 'jupyter.table')`) before using it.
cdp-kernel's
[jupyter module reference](https://ganymede-server.com/docs/cell-api/jupyter)
has every option. Check what the kernel has: `typeof jupyter.chart` is
`"undefined"` when it is missing.

`jupyter.image(path)` needs a file system: on Node, Deno and Bun it
reads the file, while in a browser or the in-app kernel pass the bytes
instead.

## Tables

`jupyter.table(value, options?)` takes an array of row objects, an array
of arrays with `options.columns`, an Arrow table, a Polars DataFrame or
a DuckDB result. Options include `columns` (names and order), `title`
and `limit`. It keeps 1,000 rows by default and up to 10,000 with
`limit`; past that it says how many the whole table has.

```ts
jupyter.table(weekly.toRecords(), { title: 'Weekly failure rate' });
```

A table's text summary lists each column's name, type and range and the
first and last rows, so the agent can read the numbers back. Aggregate
first; a table of every row is rarely the evidence for a finding. People
see an HTML table in the apps and JupyterLab.

## Charts

`jupyter.chart` draws an SVG with its title and legend inside. Pass a
Vega-Lite spec:

```ts
jupyter.chart({
  title: 'Weekly failure rate',
  data: { values: weekly.toRecords() },
  mark: 'bar',
  encoding: {
    x: { field: 'week', type: 'ordinal' },
    y: { field: 'rate', type: 'quantitative', axis: { format: '%' } },
  },
  transform: [{ calculate: 'datum.failed / datum.runs', as: 'rate' }],
});
```

or Observable Plot's module and the options you would give `Plot.plot`:
`jupyter.chart(Plot, { marks: [...] })`. No DOM is needed for either.

A chart's text summary describes its marks and scales. You can't see the
image in a tool result, so check the numbers in a table too.

## SQL

`jupyter.sql` runs SQL on an in-memory DuckDB database, one per kernel,
opened on first use. It is a tagged template, so `${value}` is a bound
parameter, never part of the query. The result shows as a table and has
`.rows` (plain objects) and `.arrow` for code that goes on with it:

```ts
await jupyter.sql.load('runs', 'https://example.com/runs.parquet'); // CSV, Parquet, JSON, or rows
const since = new Date('2026-10-01');
const { rows } = await jupyter.sql`
  select date_trunc('week', started) as week, count(*) as runs
  from runs where started >= ${since}
  group by week order by week`;
```

DuckDB reads Parquet over HTTP in ranges, so a query fetches only the
columns it needs. `jupyter.sql.db` is the connection for anything else.

## Data output

Keep a result as an output the notebook holds, not as printed text: a
table through `jupyter.table`, a chart through `jupyter.chart`. Each
writes ordinary MIME bundle output: a table writes
`application/vnd.dataresource+json` (schema and capped JSON rows),
`text/html` and `text/plain`; a chart writes `image/svg+xml` and
`text/plain`. The file stays valid `.ipynb`, other frontends show their
own fallback, and the text part is what an agent reads. Printed output
has only text and can't be sorted, paged or rendered as a chart.

## Widgets

`jupyter.widget` makes an [anywidget](https://anywidget.dev) model the
person can drive. The model lives in the kernel with `get`, `set` and
`on`; the `esm` view is a JavaScript module the frontend runs, and
`render({ model, el })` draws into an element. A change in the view goes
to the kernel after `model.save_changes()`.

```ts
const counter = jupyter.widget({
  esm: `export default {
    render({ model, el }) {
      const button = document.createElement("button");
      const update = () => { button.textContent = "count is " + model.get("count"); };
      button.onclick = () => { model.set("count", model.get("count") + 1); model.save_changes(); };
      model.on("change:count", update);
      update();
      el.append(button);
    },
  };`,
  state: { count: 0 },
});
counter;
```

An agent sees only a widget's `text/plain`, so follow a widget with a
static output (a chart or table) for any value a finding rests on.

## Runtimes

The kernel the notebook runs on decides what a cell can use. The same
notebook usually runs unchanged on all of them.

| Kernel            | Runtime                      | What to know                                                                                                      |
| ----------------- | ---------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| `cdp-node`        | Node                         | The default. Node APIs, npm packages and native add-ons, the debugger.                                            |
| `cdp-deno`        | Deno                         | `Deno.*`, `Deno.jupyter`, Deno projects, Deno's cache.                                                            |
| `cdp-node-deno`   | Node with a `Deno` namespace | Running a notebook written for Deno on Node.                                                                      |
| `cdp-bun`         | Bun                          | Bun's globals and fast installs. A busy cell's interrupt restarts Bun and loses state.                            |
| `cdp-workerd`     | workerd                      | Workers' `fetch`, `Request`, `caches`, timers and `crypto`. No file system. Interrupting a busy cell restarts it. |
| `cdp-celld`       | celld                        | Workers and Durable Objects on celld. Behaves as workerd.                                                         |
| the in-app kernel | a browser Worker             | No server needed. See below.                                                                                      |

Node and Deno run cells as a module: top-level `const` stays constant,
and interrupt keeps state. On Bun, workerd, celld and the in-app kernel,
top-level declarations become `globalThis` properties, and a busy cell's
interrupt restarts the runtime.

## The in-app kernel

In the Ganymede apps the notebook may run on a kernel inside the app
page, in a Web Worker, with no server or Jupyter install. It has:

- no file system: `jupyter.image(path)` can't read a file, and
  `node:fs` and child processes aren't available;
- no `Deno.*` or Node builtins, beyond what esm.sh polyfills for `node:`
  imports;
- imports of `npm:`, `jsr:` and bare packages from a CDN, so a package
  that needs native code doesn't load;
- `prompt()` and `confirm()` that answer as when there is no input;
- no debugger.

`jupyter.table`, `jupyter.chart` and `jupyter.sql` work, with the app
mapping their libraries so they draw offline. Interrupting a cell that
is waiting on a promise keeps the Worker's state; a busy cell can't be
stopped in place, so the Worker is terminated and the next cell starts
without the earlier cells' state.

## Interrupt and errors

**Kernel > Interrupt** stops the running cell. On Node and Deno it keeps
the kernel's variables; on Bun, workerd, celld and a busy cell in the
app, the runtime restarts and the state is gone.

When a cell throws, the traceback names cells by execution count and
points at the line you wrote, TypeScript types included, even for a
function an earlier cell defined:

```text
RangeError: tb 2
    at failing (In[3]:3)
    at In[4]:3
```

Fix the cell and run it again. Running a batch of cells stops on the
first error, and the cells after it don't run.
