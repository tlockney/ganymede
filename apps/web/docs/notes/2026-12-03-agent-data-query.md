## 2026-12-03, Agent: data_query (#1157)

The built-in agent could read a data file's bytes with `file_read`, but not see what a CSV or Parquet file holds before writing a cell that reads it. `data_query` answers that: one read-only SQL statement on the DuckDB wasm engine the app already ships for the DuckDB console and the Data pane, with the answer's columns, types, a sample and the total row count.

Not MotherDuck's MCP server (the other obvious way to give an agent SQL): it is Python driving native DuckDB on a machine, so it can't run in the page, has no access to the notebook's workspace, and would send the person's data to a third party. The engine here is already bundled, reads the files through the same contents service the view uses, and keeps everything local.

### The hook

`packages/agent/src/types.ts` gains `DataQueryResult`; `packages/agent/src/tools.ts`'s `NotebookTarget` gains an optional

```ts
dataQuery?(sql: string, options: { maxRows: number; signal?: AbortSignal }): Promise<DataQueryResult | 'unavailable'>;
```

so the agent package never imports DuckDB: the app owns the engine and the files, as it does for `languageService`. `'unavailable'` means DuckDB can't run here, which the tool answers as `DuckDB is not available here: it needs workspace file access and, the first time, a network connection to fetch its engine.` The tool (`packages/agent/src/data-tool.ts`) formats the result as a header (`2 rows, 2 columns`), a `name (type)` header row and one line per row, cuts a value over 80 characters with `…`, adds `Showing the first N of M rows.` when it shows fewer, and `Read: <files>` last. No columns is `OK.`; a refusal is its message with ANSI stripped; an abort is `The request was stopped.` It asks for no approval, like `file_read`, because it writes nothing.

### Read-only, and why each rule

`src/lib/agent-data.ts` runs the hook. The SQL comes from a model, so:

- **One statement** (`statementsOf`): `select 1; drop table x` runs nothing, and says how many statements it found.
- **A keyword allow list** (`select with from describe summarize show`, or a `(` subquery): a statement that starts with anything else is refused by name (`data_query only reads: COPY is not allowed.`), and a dot command likewise. The list is what DuckDB needs to look at a file; every write, `ATTACH`, `INSTALL`, `LOAD`, `PRAGMA` and `SET` is outside it.
- **No URLs, absolute paths or `~`**: only files relative to the open notebook's folder, `..` allowed but never past the contents root, and the resolved path must be inside the agent's workspace root (as `file_read` confines it); anything else is refused. Wildcards are refused too, since each file has to be checked.
- **No extension autoload**: `SET autoinstall_known_extensions = false` and `SET autoload_known_extensions = false` run first, so nothing the statement says makes DuckDB fetch `httpfs` or another extension.
- **Only the named files, and no network, while the statement runs**: the path checks above see only paths written as literals, and DuckDB's browser file system fetches an `http(s)` name with XHR without `httpfs`, so a URL built in SQL (`read_text('http://…' || 'x')`) or a reader whose path `filePaths` doesn't recognise would reach the network or another file. So after the files are registered, the hook `LOAD`s the Parquet or JSON reader the files need (DuckDB wasm fetches those from its extension repository, as the console's autoload does), then runs `SET allowed_paths = [<the registered names>]` and `SET enable_external_access = false`. From then on DuckDB reads only those buffers, and no setting can turn access back on. The real-engine test shows the Node build reading a local file before the lock and refusing it, a built URL and a plain one after.
- **A fresh session each call**, closed in `finally`: nothing carries over between calls, and closing the worker ends a query that's still running.
- **The statement runs as one piece**: the hook wraps `statementsOf(sql)[0]`, without its `;` or a comment after it, so `select … ;` and `select …; -- note` count and describe like any other.

Files are read and registered by `registerWorkspaceFile`, factored out of `ConsoleSession.register` in `duckdb-console.ts` so the console and the tool read a file the same way, with the console's size message. A file that's missing is left for DuckDB to report, as the console does (with the lock, DuckDB says it may not read it). The workspace root is normalised as `file_read` normalises it (`./work/` is `work`).

### Limits

`max_rows` defaults to 20 and is capped at 200; the engine streams at most that many rows (`fromStream`), so the rest stays in the worker. `total` comes from `select count(*) from (<sql>)` for SELECT-like statements; `DESCRIBE`, `SUMMARIZE` and `SHOW` count the rows they return. Types come from `describe select * from (<sql>)` as the console's table shows them, falling back to the Arrow field type's `toString()`. Everything after DuckDB starts (the settings, reading the files, the statement) has 15 seconds (`DATA_QUERY_TIMEOUT_MS`), and the whole call, starting DuckDB too, honours the run's abort signal; either one closes the engine and rejects with `The query did not finish in 15 seconds.` or `The request was stopped.` Starting DuckDB is outside the time limit, since the first start fetches its files; an engine that starts after a stop is closed at once. Paths are checked before DuckDB starts, so a refused path costs nothing. For `DESCRIBE`, `SUMMARIZE` and `SHOW` the total is the rows read, which is exact as long as they return no more than `max_rows` rows plus a batch; their results are small.

The agent's module, DuckDB and all, loads on the first query (`App.tsx` imports `./lib/agent-data` inside the hook), so the page's start-up doesn't change.

### Tests

- `packages/agent/src/data-tool.test.ts`: the table and header in singular and plural, the row cap and `Showing the first` line, the 80-character cut, `Read:`, `OK.`, the clip of a huge result, a missing hook and `'unavailable'`, a rejection's message with ANSI stripped, stop before and during, the default 20 and the bounds, no approval asked, not in `RUNS_CODE`.
- `src/lib/agent-data.test.ts` with a fake engine: every refused keyword, two statements, a dot command, a URL, an absolute path, a wildcard, `..` past the contents root, a path outside the workspace root, a file over the size limit, a missing file left to DuckDB, autoload off before the query, the lock set after the files are registered (and the Parquet and JSON readers loaded before it), a statement run without its `;` and trailing comment, a stop while DuckDB starts (the late engine closed), a stop and the timeout while a file is still being read, a workspace root written `./work/`, the engine closed after success, an error, the timeout (fake timers) and an abort, and `'unavailable'` when `openEngine` fails and with no contents or no workspace root.
- `src/lib/agent-data.real.test.ts` on the real DuckDB wasm (Node blocking build): a CSV (`DESCRIBE` and a `SELECT` with a NULL shown as `NULL`, the total count right) and a Parquet file written with `COPY … (FORMAT parquet)`, a JSON file (its reader loaded before the lock), a statement ending in `;` and in `; -- comment`, the lock (a local file and URLs, literal and built with `||`, refused; the registered file still read), plus a refused `COPY`.
- `src/App.test.tsx`: the wiring test asserts `target.dataQuery` is a function; a second test, with the notebook in `Users/me/project`, sees `drop table moons` refused, `../outside.csv` refused as outside the workspace (both before DuckDB starts), and, with a stand-in engine, `moons.csv` read from beside the notebook. The `'unavailable'` answer is covered in `agent-data.test.ts` rather than through `App`, where a backend without contents breaks the sidebar.
- `src/components/AgentPanel.test.tsx` and `apple/Tests/GanymedeTests/AgentInspectorTests.swift`: `data_query` shows as **Query data**. `packages/agent/src/skills.test.ts` now also checks that the skills name `data_query`, a tool the agent has.

### Commands

`npm run check` (types, notes, unreleased notes, lint, Prettier), `npm test` (3062 tests), `npm run build`, `node scripts/check-agent-skills.mjs`. The Apple test builds and runs in Xcode on CI, not here.

### Not done

The Apple inspector shows the query in its generic pretty-printed arguments rather than as a highlighted code block, as `kernel_execute` does for its code; the label and the test are in place. `data_query` is not in `RUNS_CODE`, by design (#1157 asks for no approval, like `file_read`): it writes nothing, and the lock above keeps it to the files it names.

### By hand (#399)

On the Mac, with a CSV beside a notebook, ask the agent what columns the CSV has: it calls **Query data** without an approval card and answers from the result.
