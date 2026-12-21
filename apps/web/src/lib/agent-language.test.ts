import '../test/notebook-env';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type * as nbformat from '@jupyterlab/nbformat';
import type { Notebook } from '@jupyterlab/notebook';
import type { Contents } from '@jupyterlab/services';
import { Widget } from '@lumino/widgets';
import { createAgentLanguageService } from './agent-language';
import { createNotebook, createRendermime } from './jupyterlab';

const code = (id: string, source: string): nbformat.ICodeCell => ({
  cell_type: 'code',
  id,
  source,
  metadata: {},
  outputs: [],
  execution_count: null,
});

// Widget 1 is Markdown: a code cell's index is not the notebook's.
const CONTENT: nbformat.INotebookContent = {
  nbformat: 4,
  nbformat_minor: 5,
  metadata: {},
  cells: [
    code('a', 'const total = 1;'),
    { cell_type: 'markdown', id: 'b', source: 'total is one', metadata: {} },
    code('c', 'console.log(total);'),
  ],
};

const { NotebookModel } = await import('@jupyterlab/notebook');

let notebook: Notebook | undefined;
let holder: HTMLDivElement | undefined;

function start() {
  notebook = createNotebook(createRendermime('', {} as Contents.IManager));
  const model = new NotebookModel();
  model.fromJSON(CONTENT);
  notebook.model = model;
  holder = document.createElement('div');
  document.body.append(holder);
  Widget.attach(notebook, holder);
  return notebook;
}

afterEach(() => {
  const model = notebook?.model;
  notebook?.dispose();
  model?.dispose();
  holder?.remove();
});

describe('the agent’s language service (#1151)', () => {
  it('passes a check straight through', async () => {
    const check = vi.fn(async () => []);
    const service = createAgentLanguageService(start(), { check }, { definitionAt: vi.fn() });
    const controller = new AbortController();
    expect(await service.check('x', controller.signal)).toEqual([]);
    expect(check).toHaveBeenCalledWith('x', controller.signal);
  });

  it('asks for a definition by the code cell’s index and answers by the notebook’s', async () => {
    const definitionAt = vi.fn(async () => [{ cell: 1, start: 12, end: 17 }]);
    const at = start();
    const service = createAgentLanguageService(at, { check: vi.fn() }, { definitionAt });
    expect(await service.definition(2, 12)).toEqual([{ cell: 2, start: 12, end: 17 }]);
    expect(definitionAt).toHaveBeenCalledWith(at.widgets[2], 12, undefined);

    // A spot in the first code cell names notebook cell 0.
    definitionAt.mockResolvedValueOnce([{ cell: 0, start: 6, end: 11 }]);
    expect(await service.definition(2, 12)).toEqual([{ cell: 0, start: 6, end: 11 }]);
  });

  it('answers null for a Markdown cell, an index past the end, and a cell it cannot name', async () => {
    const definitionAt = vi.fn(async () => [{ cell: 9, start: 0, end: 1 }]);
    const service = createAgentLanguageService(start(), { check: vi.fn() }, { definitionAt });
    expect(await service.definition(1, 0)).toBeNull();
    expect(await service.definition(7, 0)).toBeNull();
    // The answer names a code cell the notebook does not have.
    expect(await service.definition(0, 0)).toEqual([]);
    expect(definitionAt).toHaveBeenCalledTimes(1);
  });

  it('passes unavailable through', async () => {
    const service = createAgentLanguageService(
      start(),
      { check: vi.fn() },
      { definitionAt: async () => 'unavailable' },
    );
    expect(await service.definition(0, 0)).toBe('unavailable');
  });
});
