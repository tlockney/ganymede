// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import { DEFAULT_DATA_ROWS, MAX_DATA_CELL_CHARS } from './data-tool';
import { createNotebookExtension, RUNS_CODE, type NotebookTarget } from './index';
import { scopeForTool } from './policy';
import type { DataQueryResult } from './types';

type Result = { output?: { type: string; text: string }[]; isError?: boolean };

function target(overrides: Partial<NotebookTarget> = {}): NotebookTarget {
  return { notebook: () => undefined, kernel: () => null, ...overrides };
}

function extension(at: NotebookTarget, approve = vi.fn(async () => true)) {
  return { extension: createNotebookExtension(at, approve), approve };
}

async function run(
  name: string,
  args: Record<string, unknown>,
  at: NotebookTarget,
  signal?: AbortSignal,
): Promise<{ text: string; error: boolean }> {
  const found = extension(at).extension.tools!.find(tool => tool.name === name);
  if (!found) throw new Error(`No tool named ${name}`);
  const result = (await found.execute(
    args,
    {} as never,
    { abortSignal: signal } as never,
  )) as Result;
  return {
    text: (result.output ?? []).map(block => block.text).join('\n'),
    error: !!result.isError,
  };
}

const moons: DataQueryResult = {
  columns: [
    { name: 'name', type: 'VARCHAR' },
    { name: 'radius', type: 'DOUBLE' },
  ],
  rows: [
    ['Io', '1821.6'],
    ['Europa', '1560.8'],
  ],
  total: 2,
  files: ['data/moons.csv'],
};

function answering(result: DataQueryResult | 'unavailable' = moons) {
  return vi.fn(async () => result);
}

describe('data_query', () => {
  it('prints a header, the table, and the files it read', async () => {
    const { text, error } = await run(
      'data_query',
      { sql: 'select * from moons' },
      target({ dataQuery: answering() }),
    );
    expect(error).toBe(false);
    expect(text).toBe(
      [
        '2 rows, 2 columns',
        'name (VARCHAR) | radius (DOUBLE)',
        'Io | 1821.6',
        'Europa | 1560.8',
        'Read: data/moons.csv',
      ].join('\n'),
    );
  });

  it('says one row and one column in the singular', async () => {
    const { text } = await run(
      'data_query',
      { sql: 'select 1 as n' },
      target({
        dataQuery: answering({
          columns: [{ name: 'n', type: 'INTEGER' }],
          rows: [['1']],
          total: 1,
          files: [],
        }),
      }),
    );
    expect(text).toBe('1 row, 1 column\nn (INTEGER)\n1');
  });

  it('shows only the rows asked for and says how many of the whole result they are', async () => {
    const { text } = await run(
      'data_query',
      { sql: 'select * from big', max_rows: 2 },
      target({
        dataQuery: answering({ ...moons, total: 120, files: [] }),
      }),
    );
    expect(text).toContain('120 rows, 2 columns');
    expect(text).toContain('Showing the first 2 of 120 rows.');
    expect(text).not.toContain('Read:');
  });

  it('cuts a value over 80 characters with an ellipsis', async () => {
    const long = 'x'.repeat(MAX_DATA_CELL_CHARS + 20);
    const { text } = await run(
      'data_query',
      { sql: 'select * from t' },
      target({
        dataQuery: answering({
          columns: [{ name: 'v', type: 'VARCHAR' }],
          rows: [[long]],
          total: 1,
          files: [],
        }),
      }),
    );
    expect(text).toContain(`${'x'.repeat(MAX_DATA_CELL_CHARS)}…`);
    expect(text).not.toContain(long);
  });

  it('says OK for a statement with no columns', async () => {
    const { text } = await run(
      'data_query',
      { sql: 'summarize t' },
      target({ dataQuery: answering({ columns: [], rows: [], total: 0, files: [] }) }),
    );
    expect(text).toBe('OK.');
  });

  it('clips a huge result', async () => {
    const rows = Array.from({ length: 200 }, (_, i) => [`${i}`, 'y'.repeat(60)]);
    const { text } = await run(
      'data_query',
      { sql: 'select * from t' },
      target({
        dataQuery: answering({
          columns: [
            { name: 'i', type: 'BIGINT' },
            { name: 'v', type: 'VARCHAR' },
          ],
          rows,
          total: rows.length,
          files: [],
        }),
      }),
    );
    expect(text).toContain('[... ');
    expect(text.endsWith('more characters]')).toBe(true);
  });

  it('fails with what DuckDB needs when the app has no hook', async () => {
    const { text, error } = await run('data_query', { sql: 'select 1' }, target());
    expect(error).toBe(true);
    expect(text).toBe(
      'DuckDB is not available here: it needs workspace file access and, the first time, a ' +
        'network connection to fetch its engine.',
    );
  });

  it('fails the same way when the hook says it is unavailable', async () => {
    const { text, error } = await run(
      'data_query',
      { sql: 'select 1' },
      target({ dataQuery: answering('unavailable') }),
    );
    expect(error).toBe(true);
    expect(text).toContain('DuckDB is not available here');
  });

  it('reports a refusal as DuckDB wrote it, without ANSI colours', async () => {
    const dataQuery = vi.fn(async () => {
      throw new Error('\u001b[31mCatalog Error: Table with name x does not exist\u001b[0m');
    });
    const { text, error } = await run(
      'data_query',
      { sql: "select * from 'x.csv'" },
      target({ dataQuery }),
    );
    expect(error).toBe(true);
    expect(text).toBe('Catalog Error: Table with name x does not exist');
    expect(text).not.toContain('\u001b');
  });

  it('stops before the query when the run is already stopped', async () => {
    const dataQuery = answering();
    const controller = new AbortController();
    controller.abort();
    const { text, error } = await run(
      'data_query',
      { sql: 'select 1' },
      target({ dataQuery }),
      controller.signal,
    );
    expect(error).toBe(true);
    expect(text).toBe('The request was stopped.');
    expect(dataQuery).not.toHaveBeenCalled();
  });

  it('stops during the query when the run is stopped', async () => {
    const controller = new AbortController();
    const dataQuery = vi.fn(
      (_sql: string, options: { signal?: AbortSignal }) =>
        new Promise<never>((_resolve, reject) => {
          options.signal?.addEventListener('abort', () => reject(new Error('aborted by the app')));
        }),
    );
    const pending = run(
      'data_query',
      { sql: 'select * from big' },
      target({ dataQuery }),
      controller.signal,
    );
    controller.abort();
    const { text, error } = await pending;
    expect(error).toBe(true);
    expect(text).toBe('The request was stopped.');
  });

  it('asks for 20 rows unless max_rows says otherwise', async () => {
    const dataQuery = answering({ ...moons, total: 2 });
    await run('data_query', { sql: 'select * from moons' }, target({ dataQuery }));
    expect(dataQuery).toHaveBeenCalledWith('select * from moons', {
      maxRows: DEFAULT_DATA_ROWS,
      signal: undefined,
    });

    const asked = answering({ ...moons, total: 2 });
    await run(
      'data_query',
      { sql: 'select * from moons', max_rows: 5 },
      target({ dataQuery: asked }),
    );
    expect(asked).toHaveBeenCalledWith('select * from moons', { maxRows: 5, signal: undefined });
  });

  it('takes max_rows between 1 and 200, and nothing else', async () => {
    const tool = createNotebookExtension(target(), async () => true).tools!.find(
      candidate => candidate.name === 'data_query',
    )!;
    const properties = (tool.parameters as { properties: Record<string, unknown> }).properties;
    expect(properties.sql).toEqual({ type: 'string' });
    expect(properties.max_rows).toEqual({ type: 'integer', minimum: 1, maximum: 200 });
  });

  it('asks for no approval and is not in RUNS_CODE', async () => {
    const { extension: tools, approve } = extension(target({ dataQuery: answering() }));
    expect(tools.tools!.map(tool => tool.name)).toContain('data_query');
    expect(RUNS_CODE.has('data_query')).toBe(false);
    expect(scopeForTool('data_query')).toBeUndefined();
    await run('data_query', { sql: 'select 1' }, target({ dataQuery: answering() }));
    expect(approve).not.toHaveBeenCalled();
  });
});
