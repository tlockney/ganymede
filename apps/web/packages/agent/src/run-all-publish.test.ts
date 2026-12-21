// @vitest-environment node
import { YNotebook } from '@jupyter/ydoc';
import { type Contents, type Kernel, type KernelMessage } from '@jupyterlab/services';
import {
  createModels,
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from '@earendil-works/pi-ai';
import { MemoryStorage, ToolResultEntry } from '@earendil-works/pi-durable';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  createNotebookExtension,
  openAgent,
  type Approve,
  type NotebookTarget,
  type RunCellsResult,
} from './index';
import { RUNS_CODE, defaultByline } from './tools';
import { AGENT_CELL_METADATA_KEY } from './settings';

function call(name: string, args: Parameters<typeof fauxToolCall>[1]) {
  return fauxAssistantMessage(fauxToolCall(name, args), { stopReason: 'toolUse' });
}

async function runTools(
  responses: ReturnType<typeof fauxAssistantMessage>[],
  target: NotebookTarget,
  approve: Approve = async () => true,
) {
  const faux = fauxProvider();
  const models = createModels();
  models.setProvider(faux.provider);
  const model = faux.getModel();
  faux.setResponses([...responses, fauxAssistantMessage(fauxText('Done.'))]);

  const { root, context } = await openAgent({
    storage: new MemoryStorage(),
    models,
    model: { provider: model.provider, modelId: model.id },
    target,
    approve,
  });

  await (await root.submit({ type: 'input', content: 'go' }, context)).wait(context);
  const page = await root.entries({ order: 'ascending' }, 100, undefined, context);
  const results = page.items
    .filter(entry => ToolResultEntry.is(entry))
    .map(entry => {
      const model = entry.model?.[0] as {
        toolName: string;
        isError: boolean;
        content: { text: string }[];
      };
      return {
        tool: model.toolName,
        error: model.isError,
        text: model.content[0]?.text ?? '',
      };
    });
  return { results };
}

/** A kernel that records what it ran and can be told to fail on a cell. */
function runKernel(failOn?: string) {
  const ran: string[] = [];
  const restart = vi.fn(async () => {});
  const kernel = {
    restart,
    interrupt: vi.fn(async () => {}),
    requestExecute(content: { code: string }) {
      ran.push(content.code);
      const failThis = content.code === failOn;
      const future: {
        onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
        done: Promise<unknown>;
      } = {
        done: Promise.resolve().then(() => {
          future.onIOPub?.({
            header: { msg_type: failThis ? 'error' : 'stream' },
            content: failThis
              ? { ename: 'Error', evalue: 'boom' }
              : { name: 'stdout', text: `out:${content.code}\n` },
          } as unknown as KernelMessage.IIOPubMessage);
          return { content: { status: failThis ? 'error' : 'ok' } };
        }),
      };
      return future;
    },
  } as unknown as Kernel.IKernelConnection;
  return { kernel, ran, restart };
}

function notebookWith(...cells: { cell_type: 'code' | 'markdown' | 'raw'; source: string }[]) {
  const notebook = YNotebook.create();
  cells.forEach((cell, idx) => notebook.insertCell(idx, cell));
  return notebook;
}

/** Contents that can save and make folders, recording both. */
function publishContents(options: { failSave?: boolean; failRename?: boolean } = {}) {
  const folders = new Set<string>(['']);
  const saved: { path: string; model: Partial<Contents.IModel> }[] = [];
  const created: { path?: string; type?: string }[] = [];
  const renamed: [string, string][] = [];
  const deleted: string[] = [];
  const contents = {
    async get(path: string) {
      if (!folders.has(path)) throw new Error(`No such directory: ${path}`);
      return { path, name: path.split('/').pop() ?? '', type: 'directory' };
    },
    async save(path: string, model: Partial<Contents.IModel>) {
      if (options.failSave) throw new Error('disk is full');
      saved.push({ path, model });
      return { path, name: path.split('/').pop() ?? path, ...model };
    },
    async newUntitled(opts: { path?: string; type?: string } = {}) {
      created.push(opts);
      const createdPath = opts.path ? `${opts.path}/Untitled Folder` : 'Untitled Folder';
      folders.add(createdPath);
      return { path: createdPath, name: 'Untitled Folder', type: 'directory' };
    },
    async rename(from: string, to: string) {
      if (options.failRename) throw new Error(`${to} already exists`);
      renamed.push([from, to]);
      folders.delete(from);
      folders.add(to);
      return { path: to, name: to.split('/').pop() ?? '', type: 'directory' };
    },
    async delete(path: string) {
      deleted.push(path);
      folders.delete(path);
    },
  };
  return {
    contents: contents as unknown as Contents.IManager,
    saved,
    created,
    renamed,
    deleted,
    folders,
  };
}

afterEach(() => {
  vi.useRealTimers();
});

describe('notebook_run_all (#1150)', () => {
  it('refuses without a notebook, on a read-only one, and without cells', async () => {
    const empty = YNotebook.create();
    const { results } = await runTools(
      [call('notebook_run_all', {}), call('notebook_run_all', {}), call('notebook_run_all', {})],
      {
        notebook: () => undefined,
        kernel: () => null,
        runCells: undefined,
      },
    );
    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(results[0]!.text).toContain('No notebook is open.');

    const readOnly = await runTools([call('notebook_run_all', {})], {
      notebook: () => empty,
      kernel: () => null,
      readOnly: () => true,
    });
    expect(readOnly.results[0]!.text).toContain(
      'This notebook is read-only; running cells is disabled.',
    );

    const noCells = await runTools([call('notebook_run_all', {})], {
      notebook: () => empty,
      kernel: () => null,
    });
    expect(noCells.results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(noCells.results[0]!.text).toContain('The notebook has no cells.');
  });

  it('refuses without the hook and without a kernel', async () => {
    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebookWith({ cell_type: 'code', source: 'x()' }),
      kernel: () => null,
    });
    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(results[0]!.text).toContain('The notebook has no running kernel.');
  });

  it('restarts through the hook and prefixes the formatted results', async () => {
    const notebook = notebookWith(
      { cell_type: 'markdown', source: '# Title' },
      { cell_type: 'code', source: 'first()' },
      { cell_type: 'code', source: 'second()' },
    );
    const restartAndRunAll = vi.fn(async (): Promise<RunCellsResult> => ({
      ok: true,
      restarted: true,
      results: [
        { index: 0, cellType: 'markdown', ok: true, output: '(markdown cell)' },
        { index: 1, cellType: 'code', ok: true, output: 'one' },
        { index: 2, cellType: 'code', ok: true, output: 'two' },
      ],
    }));
    const approve = vi.fn<Approve>(async () => 'allow_once');

    const { results } = await runTools(
      [call('notebook_run_all', {})],
      { notebook: () => notebook, kernel: () => null, restartAndRunAll },
      approve,
    );

    expect(approve).toHaveBeenCalledTimes(1);
    expect(approve.mock.calls[0]![0]).toMatchObject({ name: 'notebook_run_all', scope: 'kernel' });
    expect(restartAndRunAll).toHaveBeenCalledTimes(1);
    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: false });
    expect(results[0]!.text).toBe(
      [
        'Restarted the kernel. --- cell 0 (ok) ---',
        '(markdown cell)',
        '--- cell 1 (ok) ---',
        'one',
        '--- cell 2 (ok) ---',
        'two',
      ].join('\n'),
    );
  });

  it('reports a failing cell as an error with the stop index', async () => {
    const notebook = notebookWith(
      { cell_type: 'code', source: 'first()' },
      { cell_type: 'code', source: 'second()' },
      { cell_type: 'code', source: 'third()' },
    );
    const restartAndRunAll = vi.fn(async (): Promise<RunCellsResult> => ({
      ok: false,
      restarted: true,
      results: [
        { index: 0, cellType: 'code', ok: true, output: 'one' },
        { index: 1, cellType: 'code', ok: false, output: 'Error: boom' },
      ],
    }));

    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebook,
      kernel: () => null,
      restartAndRunAll,
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(results[0]!.text).toContain('Restarted the kernel. ');
    expect(results[0]!.text).toContain('--- cell 1 (error) ---\nError: boom');
    expect(results[0]!.text).not.toContain('cell 2');
  });

  it('rejects a failed restart without the prefix and runs nothing', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'x()' });
    const restartAndRunAll = vi.fn(async (): Promise<RunCellsResult> => {
      throw new Error('kernel is dead');
    });

    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebook,
      kernel: () => null,
      restartAndRunAll,
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(results[0]!.text).toBe('Could not restart the kernel and run all cells: kernel is dead');
    expect(results[0]!.text).not.toContain('Restarted');
  });

  it('falls back to kernel.restart() then runs code cells in order, skipping Markdown', async () => {
    const notebook = notebookWith(
      { cell_type: 'markdown', source: '# Title' },
      { cell_type: 'code', source: 'first()' },
      { cell_type: 'code', source: 'second()' },
    );
    const { kernel, ran, restart } = runKernel();

    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebook,
      kernel: () => kernel,
    });

    expect(restart).toHaveBeenCalledTimes(1);
    expect(ran).toEqual(['first()', 'second()']);
    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: false });
    expect(results[0]!.text).toContain('Restarted the kernel. ');
    expect(results[0]!.text).toContain('--- cell 0 (ok) ---\n(markdown cell)');
    expect(results[0]!.text).toContain('--- cell 2 (ok) ---\nout:second()');
  });

  it('runs nothing when the fallback restart rejects', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'x()' });
    const { kernel, ran } = runKernel();
    (kernel.restart as unknown as ReturnType<typeof vi.fn>).mockRejectedValueOnce(
      new Error('no kernel'),
    );

    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebook,
      kernel: () => kernel,
    });

    expect(ran).toEqual([]);
    expect(results[0]!.text).toBe('Could not restart the kernel and run all cells: no kernel');
  });

  it('leaves out the restart prefix when the pane refused before restarting', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'first()' });
    const restartAndRunAll = vi.fn(async (): Promise<RunCellsResult> => ({
      ok: false,
      results: [],
      error: 'Journal view can’t run cells.',
    }));

    const { results } = await runTools([call('notebook_run_all', {})], {
      notebook: () => notebook,
      kernel: () => null,
      restartAndRunAll,
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_run_all', error: true });
    expect(results[0]!.text).not.toContain('Restarted the kernel.');
    expect(results[0]!.text).toContain('Journal view can’t run cells.');
  });

  it('is a kernel-scope tool in RUNS_CODE', () => {
    expect(RUNS_CODE.has('notebook_run_all')).toBe(true);
  });
});

describe('notebook_edit collapse (#1150)', () => {
  it('inserts a collapsed code cell and keeps other jupyter keys when folding', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'x()' });
    notebook.cells[0]!.setMetadata('jupyter', { other: 'kept' });

    const inserted = await runTools(
      [
        call('notebook_edit', {
          op: 'insert',
          index: 1,
          cell_type: 'code',
          source: 'helper()',
          collapse: true,
        }),
      ],
      { notebook: () => notebook, kernel: () => null },
    );

    expect(inserted.results[0]!.text).toContain('Inserted a code cell at 1. (collapsed)');
    expect(notebook.cells[1]!.getMetadata('jupyter')).toMatchObject({ source_hidden: true });
    expect(notebook.cells[1]!.getMetadata(AGENT_CELL_METADATA_KEY)).toBe(true);
    expect(notebook.cells[0]!.getMetadata('jupyter')).toEqual({ other: 'kept' });

    // Folding a cell that already has jupyter keys keeps them.
    const folded = await runTools(
      [call('notebook_edit', { op: 'replace', index: 0, collapse: true })],
      { notebook: () => notebook, kernel: () => null },
    );
    expect(folded.results[0]!.text).toContain('Replaced the source of cell 0. (collapsed)');
    expect(notebook.cells[0]!.getSource()).toBe('x()');
    expect(notebook.cells[0]!.getMetadata('jupyter')).toMatchObject({
      other: 'kept',
      source_hidden: true,
    });
  });

  it('replace with only collapse: false keeps the source and empties jupyter', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'helper()' });
    notebook.cells[0]!.setMetadata('jupyter', { source_hidden: true });

    const { results } = await runTools(
      [call('notebook_edit', { op: 'replace', index: 0, collapse: false })],
      { notebook: () => notebook, kernel: () => null },
    );

    expect(results[0]!.error).toBe(false);
    expect(results[0]!.text).toContain('Replaced the source of cell 0. (expanded)');
    expect(notebook.cells[0]!.getSource()).toBe('helper()');
    expect(notebook.cells[0]!.getMetadata('jupyter')).toBeUndefined();
  });

  it('fails on a Markdown cell and on delete', async () => {
    const notebook = notebookWith(
      { cell_type: 'markdown', source: 'text' },
      { cell_type: 'code', source: 'x()' },
    );

    const { results } = await runTools(
      [
        call('notebook_edit', {
          op: 'insert',
          index: 1,
          cell_type: 'markdown',
          source: '# t',
          collapse: true,
        }),
        call('notebook_edit', { op: 'replace', index: 0, source: 'text', collapse: true }),
        call('notebook_edit', { op: 'delete', index: 1, collapse: true }),
      ],
      { notebook: () => notebook, kernel: () => null },
    );

    expect(results[0]!.text).toContain('collapse applies only to code cells.');
    expect(results[1]!.text).toContain('collapse applies only to code cells.');
    expect(results[2]!.text).toContain('collapse does not apply to delete.');
  });

  it('proposes the original source when only collapse is given', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'helper()' });
    const proposals: { proposedSource?: string }[] = [];
    const proposeEdit = vi.fn(async request => {
      proposals.push(request);
      return 'accept' as const;
    });

    await runTools([call('notebook_edit', { op: 'replace', index: 0, collapse: true })], {
      notebook: () => notebook,
      kernel: () => null,
      proposeEdit,
    });

    expect(proposals[0]!.proposedSource).toBe('helper()');
    const jupyter = notebook.cells[0]!.getMetadata('jupyter') as { source_hidden?: boolean };
    expect(jupyter.source_hidden).toBe(true);
  });

  it('fails on a raw cell', async () => {
    const notebook = notebookWith({ cell_type: 'raw', source: 'raw text' });

    const { results } = await runTools(
      [call('notebook_edit', { op: 'replace', index: 0, collapse: true })],
      { notebook: () => notebook, kernel: () => null },
    );

    expect(results[0]!.text).toContain('collapse applies only to code cells.');
    expect(notebook.cells[0]!.getMetadata('jupyter')).toBeUndefined();
  });

  it('keeps an edit the person made while a fold-only proposal was up', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'helper()' });
    const proposals: { collapse?: boolean }[] = [];
    const proposeEdit = vi.fn(async (request: { collapse?: boolean }) => {
      proposals.push(request);
      notebook.cells[0]!.setSource('helper()  # person edited');
      return 'accept' as const;
    });

    await runTools([call('notebook_edit', { op: 'replace', index: 0, collapse: true })], {
      notebook: () => notebook,
      kernel: () => null,
      proposeEdit,
    });

    expect(proposals[0]!.collapse).toBe(true);
    expect(notebook.cells[0]!.getSource()).toBe('helper()  # person edited');
    const jupyter = notebook.cells[0]!.getMetadata('jupyter') as { source_hidden?: boolean };
    expect(jupyter.source_hidden).toBe(true);
  });

  it('notebook_read marks a collapsed cell', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'helper()' });
    notebook.cells[0]!.setMetadata('jupyter', { source_hidden: true });

    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });

    expect(results[0]!.text).toContain('--- cell 0 (code, unrun, collapsed) ---');
  });
});

describe('notebook_run_all and notebook_publish approval gate (#1150)', () => {
  it('refuses before asking for approval when the call cannot run', async () => {
    const approve = vi.fn(async () => true);
    const { results } = await runTools(
      [call('notebook_run_all', {}), call('notebook_publish', {})],
      {
        notebook: () => notebookWith({ cell_type: 'code', source: 'x()' }),
        kernel: () => null,
      },
      approve,
    );
    expect(approve).not.toHaveBeenCalled();
    expect(results.map(r => r.tool)).toEqual(['notebook_run_all', 'notebook_publish']);
    expect(results[0]!.text).toContain('The notebook has no running kernel.');
    expect(results[1]!.text).toContain(
      "Publishing needs a Ganymede server; this notebook's backend can't make the page.",
    );
  });
});

describe('notebook_run_all stopped during a restart (#1150)', () => {
  it('ends the wait on a restart that never settles and runs no cell', async () => {
    const notebook = notebookWith({ cell_type: 'code', source: 'x()' });
    const { kernel, ran } = runKernel();
    let restartCalled!: () => void;
    const started = new Promise<void>(resolve => (restartCalled = resolve));
    (kernel as unknown as { restart: () => Promise<void> }).restart = () => {
      restartCalled();
      return new Promise<void>(() => {});
    };
    const ext = createNotebookExtension(
      { notebook: () => notebook, kernel: () => kernel },
      async () => 'allow_once',
    );
    const tool = ext.tools?.find(t => t.name === 'notebook_run_all') as unknown as {
      execute: (
        args: Record<string, never>,
        api: unknown,
        ctx: { abortSignal: AbortSignal },
      ) => Promise<{ isError?: boolean; output: { text: string }[] }>;
    };
    const ac = new AbortController();
    const pending = tool.execute({}, {}, { abortSignal: ac.signal });
    await started;
    ac.abort();
    const result = await pending;
    expect(result.isError).toBe(true);
    expect(result.output[0]?.text).toContain('Execution aborted.');
    expect(ran).toEqual([]);
  });
});

describe('notebook_publish (#1150)', () => {
  const notebook = notebookWith({ cell_type: 'code', source: 'x()' });

  it('writes the page beside a nested notebook and makes the folder', async () => {
    const { contents, saved, created, renamed } = publishContents();
    const publishPage = vi.fn(async () => '<html>page</html>');

    const { results } = await runTools([call('notebook_publish', {})], {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => '',
      notebookPath: () => 'notes/My notebook.ipynb',
      publishPage,
    });

    expect(created).toEqual([{ path: 'notes', type: 'directory' }]);
    expect(renamed).toEqual([['notes/Untitled Folder', 'notes/published']]);
    expect(saved).toHaveLength(1);
    expect(saved[0]!.path).toBe('notes/published/My notebook.html');
    expect(saved[0]!.model).toMatchObject({
      type: 'file',
      format: 'text',
      content: '<html>page</html>',
    });
    expect(results[0]).toMatchObject({ tool: 'notebook_publish', error: false });
    expect(results[0]!.text).toBe('Published notes/published/My notebook.html (code folded).');
  });

  it('removes the folder it made when the rename fails', async () => {
    const { contents, deleted } = publishContents({ failRename: true });

    await runTools([call('notebook_publish', {})], {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      notebookPath: () => 'Analysis.ipynb',
      publishPage: async () => '<html>page</html>',
    });

    expect(deleted).toEqual(['Untitled Folder']);
  });

  it('writes published/<name>.html for a notebook at the workspace root', async () => {
    const { contents, saved, created } = publishContents();
    saved.length = 0;

    const { results } = await runTools([call('notebook_publish', { code: 'shown' })], {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => '',
      notebookPath: () => 'demo.ipynb',
      publishPage: async () => '<html>page</html>',
    });

    expect(created).toEqual([{ path: '', type: 'directory' }]);
    expect(saved[0]!.path).toBe('published/demo.html');
    expect(results[0]!.text).toBe('Published published/demo.html (code shown).');
  });

  it('defaults to folded code, a dated byline and a copy, and hides the copy with hidden code', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(2026, 11, 3, 12));
    expect(defaultByline()).toBe('3 December 2026');

    const { contents } = publishContents();
    const publishPage = vi.fn(async () => '<html>page</html>');
    const target = {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => '',
      notebookPath: () => 'demo.ipynb',
      publishPage,
    };

    await runTools([call('notebook_publish', {})], target);
    expect(publishPage).toHaveBeenLastCalledWith({
      code: 'folded',
      byline: '3 December 2026',
      copy: true,
    });

    await runTools([call('notebook_publish', { code: 'hidden' })], target);
    expect(publishPage).toHaveBeenLastCalledWith({
      code: 'hidden',
      byline: '3 December 2026',
      copy: false,
    });

    await runTools([call('notebook_publish', { byline: 'The Io team' })], target);
    expect(publishPage).toHaveBeenLastCalledWith({
      code: 'folded',
      byline: 'The Io team',
      copy: true,
    });
  });

  it('refuses without a notebook, a hook, contents, a root, a path, or when the hook or write fails', async () => {
    const { contents } = publishContents();
    const base = {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => '',
      notebookPath: () => 'demo.ipynb',
      publishPage: async () => '<html>page</html>',
    };

    const cases: [NotebookTarget, string][] = [
      [{ ...base, notebook: () => undefined }, 'No notebook is open.'],
      [
        { ...base, publishPage: undefined },
        "Publishing needs a Ganymede server; this notebook's backend can't make the page.",
      ],
      [{ ...base, contents: () => null }, 'Workspace file access is not available.'],
      [{ ...base, workspaceRoot: () => null }, 'Workspace file access is not available.'],
      [
        { ...base, notebookPath: () => undefined },
        'The notebook has no saved path to publish beside.',
      ],
      [
        {
          ...base,
          publishPage: async () => {
            throw new Error('server said no');
          },
        },
        'Could not publish: server said no',
      ],
    ];

    for (const [target, message] of cases) {
      const { results } = await runTools([call('notebook_publish', {})], target);
      expect(results[0]).toMatchObject({ tool: 'notebook_publish', error: true });
      expect(results[0]!.text).toContain(message);
    }

    const failing = publishContents({ failSave: true });
    const { results } = await runTools([call('notebook_publish', {})], {
      ...base,
      contents: () => failing.contents,
    });
    expect(results[0]!.text).toBe('Could not write "published/demo.html": disk is full');
  });

  it('refuses a notebook path that leaves the workspace root', async () => {
    const { contents, saved } = publishContents();
    const { results } = await runTools([call('notebook_publish', {})], {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => 'notes',
      notebookPath: () => 'notes/../secret/x.ipynb',
      publishPage: async () => '<html>page</html>',
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_publish', error: true });
    expect(results[0]!.text).toContain(
      'The page would fall outside the workspace, so it is not written.',
    );
    expect(saved).toEqual([]);
  });

  it('publishes a read-only notebook', async () => {
    const { contents, saved } = publishContents();
    const { results } = await runTools([call('notebook_publish', {})], {
      notebook: () => notebook,
      kernel: () => null,
      readOnly: () => true,
      contents: () => contents,
      workspaceRoot: () => '',
      notebookPath: () => 'demo.ipynb',
      publishPage: async () => '<html>page</html>',
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_publish', error: false });
    expect(saved).toHaveLength(1);
  });

  it('is a file-write-scope tool in RUNS_CODE', () => {
    expect(RUNS_CODE.has('notebook_publish')).toBe(true);
  });
});

describe('agent extension wiring (#1150)', () => {
  it('exposes the new tools and approval titles', () => {
    const ext = createNotebookExtension(
      { notebook: () => undefined, kernel: () => null },
      async () => true,
    );
    const names = (ext.tools ?? []).map(tool => tool.name);
    expect(names).toContain('notebook_run_all');
    expect(names).toContain('notebook_publish');
  });
});
