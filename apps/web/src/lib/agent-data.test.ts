import type { Backend } from './backends';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { fakeBackend, fakeServices } from '../test/fakes';
import { DATA_QUERY_TIMEOUT_MS, createAgentDataQuery } from './agent-data';
import type { Engine, Streamed } from './parquet';

type File = { text?: string; size?: number };

function backendWith(files: Record<string, File>): Backend {
  const fake = fakeServices({ '': [] });
  fake.contents.get.mockImplementation((async (path: string, opts?: { content?: boolean }) => {
    const file = files[path];
    if (!file) throw Object.assign(new Error('nf'), { response: { status: 404 } });
    const bytes = new TextEncoder().encode(file.text ?? '');
    if (opts?.content === false) {
      return { path, name: path.split('/').pop(), type: 'file', size: file.size ?? bytes.length };
    }
    return {
      path,
      name: path.split('/').pop(),
      type: 'file',
      format: 'text',
      content: file.text ?? '',
    };
  }) as never);
  return fakeBackend(fake.services, { kind: 'browser' });
}

const csv: Record<string, File> = { 'moons.csv': { text: 'name,radius\nIo,1821.6\n' } };

type Options = {
  /** Rows in the whole result, as `select count(*)` says. */
  count?: number;
  /** What `describe select * from (...)` answers. */
  describe?: { name: string; type: string }[];
  describeError?: boolean;
  /** The Arrow schema the rows come back with. */
  fields?: { name: string; type: string }[];
  rows?: unknown[][];
  streamError?: string;
  hang?: boolean;
};

function engineWith(options: Options = {}) {
  const queries: string[] = [];
  const rows = options.rows ?? [];
  const engine = {
    register: vi.fn(async (_name: string, _bytes: Uint8Array) => {}),
    query: vi.fn(async (sql: string) => {
      queries.push(sql);
      const table = (values: Record<string, unknown>[]) => ({
        schema: { fields: [] },
        toArray: () => values.map(value => ({ toJSON: () => value })),
      });
      if (sql.startsWith('SET ') || sql.startsWith('LOAD ')) return table([]);
      if (sql.startsWith('select count(*)')) return table([{ n: BigInt(options.count ?? 0) }]);
      if (sql.startsWith('describe')) {
        if (options.describeError) throw new Error('no describe');
        return table(
          (options.describe ?? []).map(column => ({
            column_name: column.name,
            column_type: column.type,
          })),
        );
      }
      throw new Error(`Unexpected query: ${sql}`);
    }),
    stream: vi.fn(async (): Promise<Streamed> => {
      if (options.hang) return new Promise<never>(() => {});
      if (options.streamError) throw new Error(options.streamError);
      const fields = (options.fields ?? []).map(field => ({
        name: field.name,
        type: { toString: () => field.type },
      }));
      return {
        schema: { fields },
        batches: [
          {
            numRows: rows.length,
            getChildAt: (i: number) => ({ get: (r: number) => rows[r]?.[i] }),
          },
        ],
        more: false,
      };
    }),
    close: vi.fn(async () => {}),
  };
  return { engine: engine as unknown as Engine, mock: engine, queries };
}

function hookFor(
  options: Options,
  overrides: {
    backend?: () => Backend;
    folder?: () => string | undefined;
    root?: () => string | null | undefined;
    openEngine?: () => Promise<Engine>;
    engine?: { engine: Engine; mock: ReturnType<typeof engineWith>['mock']; queries: string[] };
  } = {},
) {
  const built = overrides.engine ?? engineWith(options);
  const openEngine = vi.fn(overrides.openEngine ?? (async () => built.engine));
  const hook = createAgentDataQuery({
    backend: overrides.backend ?? (() => backendWith(csv)),
    notebookFolder: overrides.folder ?? (() => ''),
    workspaceRoot: overrides.root ?? (() => ''),
    openEngine,
  });
  return { hook, openEngine, ...built };
}

afterEach(() => {
  vi.useRealTimers();
});

describe('createAgentDataQuery', () => {
  it('refuses every statement that is not a read', async () => {
    const refused = [
      'COPY',
      'ATTACH',
      'INSTALL',
      'LOAD',
      'CREATE',
      'INSERT',
      'UPDATE',
      'DELETE',
      'SET',
      'PRAGMA',
      'CALL',
      'EXPORT',
      'IMPORT',
      'DETACH',
      'USE',
    ];
    for (const keyword of refused) {
      const { hook, openEngine } = hookFor({});
      await expect(hook(`${keyword.toLowerCase()} x`, { maxRows: 5 })).rejects.toThrow(
        `data_query only reads: ${keyword} is not allowed.`,
      );
      expect(openEngine).not.toHaveBeenCalled();
    }
  });

  it('refuses a dot command and more than one statement', async () => {
    const { hook } = hookFor({});
    await expect(hook('.tables', { maxRows: 5 })).rejects.toThrow(
      'data_query only reads: .tables is not allowed.',
    );
    await expect(hook('select 1; drop table x', { maxRows: 5 })).rejects.toThrow(
      'Give one statement; this has 2.',
    );
  });

  it('refuses a URL, an absolute path and a wildcard', async () => {
    const { hook } = hookFor({});
    await expect(hook("select * from 'https://example.com/a.csv'", { maxRows: 5 })).rejects.toThrow(
      'https://example.com/a.csv: only workspace files can be read, not URLs or absolute paths.',
    );
    await expect(hook("select * from '/etc/a.csv'", { maxRows: 5 })).rejects.toThrow(
      '/etc/a.csv: only workspace files can be read, not URLs or absolute paths.',
    );
    await expect(hook("select * from 'data/*.csv'", { maxRows: 5 })).rejects.toThrow(
      "data/*.csv: wildcards aren't supported; name each file.",
    );
  });

  it('refuses a file above the contents root and one outside the workspace root', async () => {
    const above = hookFor({});
    await expect(above.hook("select * from '../a.csv'", { maxRows: 5 })).rejects.toThrow(
      '../a.csv is outside the workspace.',
    );

    const outside = hookFor(
      {},
      { folder: () => 'Users/me/project', root: () => 'Users/me/project' },
    );
    await expect(outside.hook("select * from '../other/a.csv'", { maxRows: 5 })).rejects.toThrow(
      '../other/a.csv is outside the workspace.',
    );

    // A root written with `./` or a trailing `/` confines as the plain path does.
    const dotted = hookFor(
      {},
      {
        backend: () => backendWith({ 'work/moons.csv': { text: 'a\n1\n' } }),
        folder: () => 'work',
        root: () => './work/',
      },
    );
    await expect(dotted.hook("select * from 'moons.csv'", { maxRows: 5 })).resolves.toMatchObject({
      files: ['work/moons.csv'],
    });
    await expect(dotted.hook("select * from '../moons.csv'", { maxRows: 5 })).rejects.toThrow(
      '../moons.csv is outside the workspace.',
    );

    const empty = hookFor({}, { folder: () => 'work', root: () => '' });
    await expect(empty.hook("select * from '../moons.csv'", { maxRows: 5 })).resolves.toMatchObject(
      { files: ['moons.csv'] },
    );
  });

  it('refuses a file over what the console reads', async () => {
    const { hook } = hookFor(
      {},
      {
        backend: () => backendWith({ 'big.csv': { text: 'x', size: 100 * 1024 * 1024 } }),
      },
    );
    await expect(hook("select * from 'big.csv'", { maxRows: 5 })).rejects.toThrow(
      /^big\.csv is .*, over the .* the console reads\./,
    );
  });

  it('leaves a missing file for DuckDB to report', async () => {
    const { hook, mock } = hookFor(
      {
        count: 0,
        describe: [{ name: 'n', type: 'INTEGER' }],
        fields: [{ name: 'n', type: 'Int32' }],
      },
      { backend: () => backendWith({}) },
    );
    const result = await hook("select * from 'gone.csv'", { maxRows: 5 });
    expect(result).toMatchObject({ files: [] });
    expect(mock.register).not.toHaveBeenCalled();
  });

  it('turns extension autoload off before it queries, and closes the engine after', async () => {
    const { hook, queries, mock } = hookFor({
      count: 3,
      describe: [{ name: 'name', type: 'VARCHAR' }],
      fields: [{ name: 'name', type: 'Utf8' }],
      rows: [['Io']],
    });
    const result = await hook("select * from 'moons.csv'", { maxRows: 5 });
    expect(queries.slice(0, 2)).toEqual([
      'SET autoinstall_known_extensions = false',
      'SET autoload_known_extensions = false',
    ]);
    expect(mock.register).toHaveBeenCalledTimes(1);
    expect(mock.register.mock.calls[0][0]).toBe('moons.csv');
    expect(Array.from(mock.register.mock.calls[0][1]).length).toBeGreaterThan(0);
    // Then only the registered file may be read, before the statement runs.
    expect(queries.slice(2, 4)).toEqual([
      "SET allowed_paths = ['moons.csv']",
      'SET enable_external_access = false',
    ]);
    expect(mock.register.mock.invocationCallOrder[0]).toBeLessThan(
      mock.query.mock.invocationCallOrder[2]!,
    );
    expect(mock.stream).toHaveBeenCalledWith("select * from 'moons.csv'", 5);
    expect(mock.close).toHaveBeenCalledTimes(1);
    expect(result).toEqual({
      columns: [{ name: 'name', type: 'VARCHAR' }],
      rows: [['Io']],
      total: 3,
      files: ['moons.csv'],
    });
  });

  it('shows values as text and nulls as NULL, and takes types from Arrow when describe fails', async () => {
    const { hook } = hookFor({
      count: 1,
      describeError: true,
      fields: [
        { name: 'n', type: 'Int64' },
        { name: 'nothing', type: 'Utf8' },
      ],
      rows: [[42n, null]],
    });
    const result = await hook('select 42 as n, null as nothing', { maxRows: 5 });
    expect(result).toMatchObject({
      columns: [
        { name: 'n', type: 'Int64' },
        { name: 'nothing', type: 'Utf8' },
      ],
      rows: [['42', 'NULL']],
      total: 1,
    });
  });

  it('counts DESCRIBE, SUMMARIZE and SHOW by the rows they return', async () => {
    const { hook, queries } = hookFor({
      describe: [{ name: 'column_name', type: 'VARCHAR' }],
      fields: [{ name: 'column_name', type: 'Utf8' }],
      rows: [['a'], ['b']],
    });
    const result = await hook("describe 'moons.csv'", { maxRows: 5 });
    expect(result).toMatchObject({ total: 2 });
    expect(queries.some(sql => sql.startsWith('select count(*)'))).toBe(false);
  });

  it('closes the engine and reports the error when the query fails', async () => {
    const { hook, mock } = hookFor({ streamError: 'Catalog Error: nope' });
    await expect(hook('select * from t', { maxRows: 5 })).rejects.toThrow('Catalog Error: nope');
    expect(mock.close).toHaveBeenCalledTimes(1);
  });

  it('closes the engine and stops after 15 seconds', async () => {
    vi.useFakeTimers();
    const { hook, mock } = hookFor({ hang: true });
    const pending = expect(hook('select * from t', { maxRows: 5 })).rejects.toThrow(
      'The query did not finish in 15 seconds.',
    );
    await vi.advanceTimersByTimeAsync(DATA_QUERY_TIMEOUT_MS);
    await pending;
    expect(mock.close).toHaveBeenCalledTimes(1);
  });

  it('closes the engine and stops when the run is aborted', async () => {
    const controller = new AbortController();
    const { hook, mock } = hookFor({ hang: true });
    const pending = expect(
      hook('select * from t', { maxRows: 5, signal: controller.signal }),
    ).rejects.toThrow('The request was stopped.');
    controller.abort();
    await pending;
    expect(mock.close).toHaveBeenCalledTimes(1);
  });

  it("answers 'unavailable' when DuckDB can't start", async () => {
    const { hook } = hookFor({}, { openEngine: async () => Promise.reject(new Error('offline')) });
    await expect(hook('select 1', { maxRows: 5 })).resolves.toBe('unavailable');
  });

  it("answers 'unavailable' with no contents or no workspace root", async () => {
    const fake = fakeServices({ '': [] });
    const noContents = {
      ...fakeBackend(fake.services, { kind: 'browser' }),
      services: { ...fake.services, contents: undefined },
    } as unknown as Backend;
    const withoutContents = hookFor({}, { backend: () => noContents });
    await expect(withoutContents.hook('select 1', { maxRows: 5 })).resolves.toBe('unavailable');
    expect(withoutContents.openEngine).not.toHaveBeenCalled();

    const noRoot = hookFor({}, { root: () => null });
    await expect(noRoot.hook('select 1', { maxRows: 5 })).resolves.toBe('unavailable');
    expect(noRoot.openEngine).not.toHaveBeenCalled();
  });
  it('loads the Parquet and JSON readers before it locks files down', async () => {
    const { hook, queries } = hookFor(
      { count: 0 },
      {
        backend: () =>
          backendWith({ 'a.parquet': { text: 'PAR1' }, 'b.json': { text: '[]' }, ...csv }),
      },
    );
    await hook("select * from 'a.parquet', 'b.json', 'moons.csv'", { maxRows: 5 });
    expect(queries.slice(2, 6)).toEqual([
      'LOAD parquet',
      'LOAD json',
      "SET allowed_paths = ['a.parquet', 'b.json', 'moons.csv']",
      'SET enable_external_access = false',
    ]);
  });

  it('runs the statement without its semicolon or a comment after it', async () => {
    const { hook, queries, mock } = hookFor({ count: 1 });
    await hook("select * from 'moons.csv'; -- the moons", { maxRows: 5 });
    expect(queries).toContain("select count(*) as n from (\nselect * from 'moons.csv'\n)");
    expect(mock.stream).toHaveBeenCalledWith("select * from 'moons.csv'", 5);
  });

  it('stops while DuckDB starts, and closes an engine that starts after that', async () => {
    const controller = new AbortController();
    const late = engineWith();
    let start!: (engine: Engine) => void;
    const { hook } = hookFor(
      {},
      { openEngine: () => new Promise<Engine>(resolve => (start = resolve)) },
    );
    const pending = hook('select 1', { maxRows: 5, signal: controller.signal });
    controller.abort();
    await expect(pending).rejects.toThrow('The request was stopped.');
    start(late.engine);
    await vi.waitFor(() => expect(late.mock.close).toHaveBeenCalledTimes(1));
    expect(late.queries).toEqual([]);
  });

  it('stops, and closes the engine, while a file is still being read', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.get.mockImplementation((() => new Promise(() => {})) as never);
    const stuck = () => fakeBackend(fake.services, { kind: 'browser' });

    const controller = new AbortController();
    const aborted = hookFor({}, { backend: stuck });
    const pending = aborted.hook("select * from 'moons.csv'", {
      maxRows: 5,
      signal: controller.signal,
    });
    await vi.waitFor(() => expect(fake.contents.get).toHaveBeenCalled());
    controller.abort();
    await expect(pending).rejects.toThrow('The request was stopped.');
    expect(aborted.mock.close).toHaveBeenCalledTimes(1);

    vi.useFakeTimers();
    const timed = hookFor({}, { backend: stuck });
    const late = expect(timed.hook("select * from 'moons.csv'", { maxRows: 5 })).rejects.toThrow(
      'The query did not finish in 15 seconds.',
    );
    await vi.advanceTimersByTimeAsync(DATA_QUERY_TIMEOUT_MS);
    await late;
    expect(timed.mock.close).toHaveBeenCalledTimes(1);
  });
});
