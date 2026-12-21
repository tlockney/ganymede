/**
 * `data_query` for the built-in agent (#1157): one read-only SQL statement
 * on a fresh in-app DuckDB session, over the workspace's data files, so the
 * agent can look at a CSV, TSV, JSON or Parquet file's columns, types and a
 * sample before it writes cells that read it.
 *
 * The files come from the console's own reading (duckdb-console.ts), the
 * engine from parquet.ts, and everything a caller may keep is in
 * `types.ts`'s `DataQueryResult`. What can run is held down here, because
 * the SQL comes from a model: one statement, a keyword that only reads, no
 * URLs or absolute paths, no wildcards, no extension autoload, a fresh
 * session each call, and a time limit.
 */
import type { DataQueryResult } from '@ganymede-ui/agent/types';
import type { NotebookTarget } from '@ganymede-ui/agent';
import type { Backend } from './backends';
import {
  cellOf,
  filePaths,
  fromStream,
  locate,
  registerWorkspaceFile,
  statementsOf,
  withoutComments,
  type ResultRows,
} from './duckdb-console';
import { dataKind } from './data-files';
import { kernelModules } from './kernel-modules';
import { type Engine, plain } from './parquet';
import { messageOf } from './problems';

/** How long one `data_query` may run before its engine is closed (#1157). */
export const DATA_QUERY_TIMEOUT_MS = 15_000;

const STOPPED = 'The request was stopped.';
const TIMED_OUT = `The query did not finish in ${DATA_QUERY_TIMEOUT_MS / 1000} seconds.`;

/** The statement keywords that only read; anything else is refused. */
const READABLE = new Set(['select', 'with', 'from', 'describe', 'summarize', 'show']);

/** Statements whose total is the rows they return, not a count of them. */
const NOT_COUNTABLE = new Set(['describe', 'summarize', 'show']);

/** How a `data_query` is wired to the app: every getter reads now, not when the session was made. */
export interface AgentDataQueryDeps {
  /** The backend whose contents the files are read through; absent means `'unavailable'`. */
  backend(): Backend | null | undefined;
  /** The open notebook's folder, a contents path; '' for the contents root. */
  notebookFolder(): string | undefined;
  /**
   * The agent's workspace root, relative to the contents root, that files
   * must be inside; '' allows the whole workspace, `null` refuses it.
   */
  workspaceRoot(): string | null | undefined;
  /** The app's DuckDB module URLs (the default is the page's). */
  modules?(): { [specifier: string]: string };
  /** Starts a DuckDB engine (the default is parquet.ts's `openEngine`). */
  openEngine?(modules: () => { [specifier: string]: string }): Promise<Engine>;
}

/** A refused or stopped query: its message is what the agent is told. */
class Stopped extends Error {}

/** The statement's first keyword after its comments, lowercased; '(' when it starts with one. */
function firstKeyword(sql: string): string | undefined {
  const text = withoutComments(sql).trimStart();
  return text.startsWith('(') ? '(' : /^[^\s(;]+/.exec(text)?.[0].toLowerCase();
}

/** Everything the statement may not do, said so the agent can correct the SQL. */
function readStatement(sql: string): { keyword: string } | { error: string } {
  const statements = statementsOf(sql);
  if (statements.length !== 1) {
    return { error: `Give one statement; this has ${statements.length}.` };
  }
  const keyword = firstKeyword(sql);
  if (keyword === '(' || (keyword !== undefined && READABLE.has(keyword))) {
    return { keyword: keyword! };
  }
  // A dot command has no keyword; name it as it was written.
  const name = keyword?.startsWith('.') ? keyword : (keyword ?? '').toUpperCase();
  return { error: `data_query only reads: ${name} is not allowed.` };
}

/**
 * The workspace root as a contents path, `.` and empty parts dropped as
 * `file_read` drops them; undefined when it climbs with `..`.
 */
function normalRoot(root: string): string | undefined {
  const parts = root.split('/').filter(part => part !== '' && part !== '.');
  return parts.includes('..') ? undefined : parts.join('/');
}

/** Whether a contents path is the workspace root or below it; an empty root allows all. */
function insideRoot(path: string, root: string): boolean {
  return !root || path === root || path.startsWith(`${root}/`);
}

/** A SQL string literal. */
const quoted = (text: string) => `'${text.replaceAll("'", "''")}'`;

/**
 * Every file the statement names, as written and as a contents path,
 * checked to be a workspace file the agent may read; throws with what to
 * tell the agent for the first that isn't.
 */
function workspaceFiles(
  sql: string,
  folder: string,
  root: string,
): { written: string; path: string }[] {
  return filePaths(sql).map(written => {
    if (/[*?[]/.test(written)) {
      throw new Error(`${written}: wildcards aren't supported; name each file.`);
    }
    const at = locate(written, folder, true);
    if ('other' in at) {
      throw new Error(`${written}: only workspace files can be read, not URLs or absolute paths.`);
    }
    if ('outside' in at || !insideRoot(at.local, root)) {
      throw new Error(`${written} is outside the workspace.`);
    }
    return { written, path: at.local };
  });
}

/**
 * Reads and registers `files`, and answers the contents paths it read and
 * the names it registered them under. Missing files are left to DuckDB to
 * report, as the console does.
 */
async function readFiles(
  files: { written: string; path: string }[],
  backend: Backend,
  engine: Engine,
): Promise<{ read: string[]; names: string[] }> {
  const read: string[] = [];
  const names: string[] = [];
  for (const { written, path } of files) {
    if (await registerWorkspaceFile(engine, backend, written, path)) {
      read.push(path);
      names.push(written);
    }
  }
  return { read, names };
}

/** The rows in the whole result, for a statement `select count(*)` can wrap. */
async function countRows(engine: Engine, sql: string): Promise<number> {
  const counted = await engine.query(`select count(*) as n from (\n${sql}\n)`);
  return Number(plain(counted.toArray()[0]?.toJSON().n ?? 0));
}

/** The result's columns, as DESCRIBE names them; undefined when it can't be described. */
async function describeColumns(
  engine: Engine,
  sql: string,
): Promise<{ name: string; type: string }[] | undefined> {
  try {
    const described = await engine.query(`describe select * from (\n${sql}\n)`);
    return described
      .toArray()
      .map(row => row.toJSON())
      .map(row => ({ name: String(row.column_name), type: String(row.column_type) }));
  } catch {
    return undefined;
  }
}

/** The start of the result, streamed where the engine can so the rest stays in the worker. */
async function readRows(engine: Engine, sql: string, maxRows: number): Promise<ResultRows> {
  if (engine.stream) return fromStream(await engine.stream(sql, maxRows));
  return (await engine.query(sql)) as unknown as ResultRows;
}

/** A cell as the console's table shows it: null as `NULL`, everything else as text. */
function cellText(value: unknown, type: { toString(): string; scale?: number }): string {
  const cell = cellOf(value, type).value;
  return cell === null || cell === undefined ? 'NULL' : String(cell);
}

/** One statement's result, in the shape `DataQueryResult` keeps. */
async function runStatement(
  engine: Engine,
  sql: string,
  keyword: string,
  maxRows: number,
): Promise<Omit<DataQueryResult, 'files'>> {
  const counted = !NOT_COUNTABLE.has(keyword);
  const total = counted ? await countRows(engine, sql) : undefined;
  const described = await describeColumns(engine, sql);
  const result = await readRows(engine, sql, maxRows);
  const fields = result.schema.fields;
  const columns =
    described ?? fields.map(field => ({ name: field.name, type: field.type.toString() }));
  const shown = Math.min(result.numRows, maxRows);
  const rows: string[][] = [];
  for (let r = 0; r < shown; r++) {
    rows.push(fields.map((field, i) => cellText(result.getChildAt(i)?.get(r), field.type)));
  }
  // A DESCRIBE, SUMMARIZE or SHOW that ran past `maxRows` is counted only
  // so far; their results are small, so the rows read are the total.
  return { columns, rows, total: total ?? result.numRows };
}

/**
 * Runs `work`, or stops it when the run's signal aborts or, with
 * `timeoutMs`, it goes past that; either way the caller closes the engine,
 * which ends the query.
 */
function stopAfter<T>(
  work: () => Promise<T>,
  signal: AbortSignal | undefined,
  timeoutMs?: number,
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const finish = (done: () => void) => {
      if (settled) return;
      settled = true;
      if (timer !== undefined) clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
      done();
    };
    const onAbort = () => finish(() => reject(new Stopped(STOPPED)));
    const timer =
      timeoutMs === undefined
        ? undefined
        : setTimeout(() => finish(() => reject(new Stopped(TIMED_OUT))), timeoutMs);
    if (signal?.aborted) {
      finish(() => reject(new Stopped(STOPPED)));
      return;
    }
    signal?.addEventListener('abort', onAbort, { once: true });
    // A stopped query's rejection still lands here, where `finish` ignores it.
    work().then(
      value => finish(() => resolve(value)),
      (error: unknown) => finish(() => reject(error)),
    );
  });
}

/** `openEngine` from parquet.ts, imported only when a query runs, so DuckDB stays out of the page's start-up. */
async function openDuckdb(modules: () => { [specifier: string]: string }) {
  const { openEngine } = await import('./parquet');
  return openEngine(modules);
}

/**
 * The `NotebookTarget.dataQuery` hook (#1157): validates the statement,
 * reads the files it names from the notebook's folder, runs it on a fresh
 * engine, and closes that engine whatever happens. Rejects with what to
 * tell the agent; resolves `'unavailable'` when DuckDB can't run here.
 */
export function createAgentDataQuery(
  deps: AgentDataQueryDeps,
): NonNullable<NotebookTarget['dataQuery']> {
  return async (sql, options) => {
    const backend = deps.backend();
    const workspaceRoot = deps.workspaceRoot();
    if (!backend?.services.contents || typeof workspaceRoot !== 'string') return 'unavailable';
    const statement = readStatement(sql);
    if ('error' in statement) throw new Error(statement.error);
    const root = normalRoot(workspaceRoot);
    if (root === undefined) throw new Error('The workspace root is not a workspace path.');
    // Checked before DuckDB starts, so a refused path costs nothing.
    const files = workspaceFiles(sql, deps.notebookFolder() ?? '', root);
    // The statement as one piece, without its `;` or a comment after it, so it can be wrapped.
    const query = statementsOf(sql)[0]!;
    const keyword = statement.keyword;
    if (options.signal?.aborted) throw new Error(STOPPED);

    // Set once the call is over: an engine that starts after that is closed at once.
    let over = false;
    let engine: Engine | undefined;
    const close = async (closing: Engine) => {
      try {
        await closing.close?.();
      } catch {
        // The worker is ending either way.
      }
    };
    try {
      // Starting DuckDB may first fetch its files, so only a stop ends it, not the time limit.
      const opened = await stopAfter(async () => {
        let started: Engine;
        try {
          started = await (deps.openEngine ?? openDuckdb)(deps.modules ?? kernelModules);
        } catch {
          return undefined;
        }
        if (over) {
          await close(started);
          throw new Stopped(STOPPED);
        }
        engine = started;
        return started;
      }, options.signal);
      if (!opened) return 'unavailable';
      const result = await stopAfter(
        async () => {
          // No statement may fetch an extension, even one `filePaths` missed.
          await opened.query('SET autoinstall_known_extensions = false');
          await opened.query('SET autoload_known_extensions = false');
          const { read, names } = await readFiles(files, backend, opened);
          // DuckDB reads Parquet and JSON through extensions it fetches from
          // its own repository; load those now, while it still may.
          const kinds = new Set(read.map(path => dataKind(path)));
          for (const kind of ['parquet', 'json'] as const) {
            if (kinds.has(kind)) await opened.query(`LOAD ${kind}`);
          }
          // Only the files just registered may be read: no other file, and no
          // URL, even one built in SQL (`'http://' || ...`) that `filePaths`
          // can't see. Once external access is off, no setting can turn it on.
          await opened.query(`SET allowed_paths = [${names.map(quoted).join(', ')}]`);
          await opened.query('SET enable_external_access = false');
          return { ...(await runStatement(opened, query, keyword, options.maxRows)), files: read };
        },
        options.signal,
        DATA_QUERY_TIMEOUT_MS,
      );
      return result;
    } catch (error) {
      throw new Error(error instanceof Stopped ? error.message : messageOf(error), {
        cause: error,
      });
    } finally {
      over = true;
      if (engine) await close(engine);
    }
  };
}
