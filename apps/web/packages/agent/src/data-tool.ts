// Read-only SQL over the workspace's data files for the built-in agent
// (#1157): look at a CSV, TSV, JSON or Parquet file's columns, types and a
// sample before writing cells that read it, on the in-app DuckDB engine the
// console and the Data pane already use.
//
// Nothing here writes: `data_query` asks the app (`NotebookTarget.dataQuery`)
// for one statement's result on a fresh session it closes afterwards, and
// the app refuses everything that isn't a read and every file that isn't in
// the workspace. So it needs no approval, like `file_read`.

import { defineTool } from '@earendil-works/pi-durable';
import { int, obj, opt, str } from '@earendil-works/pi-schema';
import { stripAnsi } from './ansi';
import { clip, fail, text } from './output';
import type { NotebookTarget } from './tools';
import type { DataQueryResult } from './types';

/** The rows a `data_query` result shows unless it asks for another count (#1157). */
export const DEFAULT_DATA_ROWS = 20;

/** The most rows `max_rows` may ask for (#1157). */
export const MAX_DATA_ROWS = 200;

/** A value longer than this is cut in a `data_query` result (#1157). */
export const MAX_DATA_CELL_CHARS = 80;

const NO_DUCKDB =
  'DuckDB is not available here: it needs workspace file access and, the first time, a network ' +
  'connection to fetch its engine.';

const STOPPED = 'The request was stopped.';

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/** `n` with its noun in the singular or the plural. */
function counted(n: number, noun: string): string {
  return `${n} ${noun}${n === 1 ? '' : 's'}`;
}

/** A value as a cell of the result table: over the limit, cut with `…`. */
function cell(value: string): string {
  return value.length > MAX_DATA_CELL_CHARS ? `${value.slice(0, MAX_DATA_CELL_CHARS)}…` : value;
}

/**
 * A result as the tool answers it: a header, the table, how many rows it
 * left out, and the files it read. A statement with no result set (no
 * columns) is `OK.`.
 */
export function formatDataQuery(result: DataQueryResult): string {
  const lines: string[] = [];
  if (result.columns.length === 0) {
    lines.push('OK.');
  } else {
    lines.push(`${counted(result.total, 'row')}, ${counted(result.columns.length, 'column')}`);
    lines.push(result.columns.map(column => `${column.name} (${column.type})`).join(' | '));
    for (const row of result.rows) lines.push(row.map(cell).join(' | '));
    if (result.rows.length < result.total) {
      lines.push(`Showing the first ${result.rows.length} of ${result.total} rows.`);
    }
  }
  if (result.files.length > 0) lines.push(`Read: ${result.files.join(', ')}`);
  return lines.join('\n');
}

/**
 * `data_query` (#1157), next to the code tools. The app answers it from a
 * fresh in-app DuckDB session; when there is no such session, or DuckDB
 * can't start, the tool says what it needs rather than guess.
 */
export function createDataTool(target: Pick<NotebookTarget, 'dataQuery'>) {
  return defineTool({
    name: 'data_query',
    description:
      'Run one read-only SQL query (SELECT, WITH, FROM, DESCRIBE, SUMMARIZE, SHOW) on the in-app ' +
      'DuckDB engine to look at a data file before writing cells: its columns, types, a sample, ' +
      "counts. Files are paths in quotes relative to the open notebook's folder, e.g. " +
      "`SELECT * FROM 'sales.csv' LIMIT 5` or `DESCRIBE 'data/events.parquet'`. Each call starts " +
      'a fresh session; nothing carries over. Only the files it names can be read: no URLs or ' +
      'other files. Put the query you keep in a notebook ' +
      'cell with jupyter.sql so the notebook shows the work.',
    parameters: obj({
      sql: str(),
      max_rows: opt(int({ minimum: 1, maximum: MAX_DATA_ROWS })),
    }),
    replay: 'safe',
    execute: async (args, _api, context) => {
      const query = target.dataQuery;
      if (!query) return fail(NO_DUCKDB);
      if (context.abortSignal?.aborted) return fail(STOPPED);
      let result: DataQueryResult | 'unavailable';
      try {
        result = await query(args.sql, {
          maxRows: args.max_rows ?? DEFAULT_DATA_ROWS,
          signal: context.abortSignal,
        });
      } catch (err) {
        if (context.abortSignal?.aborted) return fail(STOPPED);
        return fail(stripAnsi(errorMessage(err)));
      }
      // A stopped query answers late; say it stopped, not what it found.
      if (context.abortSignal?.aborted) return fail(STOPPED);
      if (result === 'unavailable') return fail(NO_DUCKDB);
      return text(clip(formatDataQuery(result)));
    },
  });
}
