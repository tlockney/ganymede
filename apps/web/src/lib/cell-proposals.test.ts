import '../test/notebook-env';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type * as nbformat from '@jupyterlab/nbformat';
import type { Notebook } from '@jupyterlab/notebook';
import type { Contents } from '@jupyterlab/services';
import type { CellProposals } from './cell-proposals';

globalThis.requestIdleCallback ??= ((cb: () => void) =>
  setTimeout(cb, 0)) as unknown as typeof requestIdleCallback;
Range.prototype.getClientRects ??= () => [] as unknown as DOMRectList;
Range.prototype.getBoundingClientRect ??= () => new DOMRect();

const { createNotebook, createRendermime } = await import('./jupyterlab');
const { attachCellProposals, CELL_HAS_PROPOSAL, computeLineDiff, PROPOSAL_BANNER } =
  await import('./cell-proposals');
const { NotebookModel } = await import('@jupyterlab/notebook');
const { Widget } = await import('@lumino/widgets');

const CONTENT: nbformat.INotebookContent = {
  nbformat: 4,
  nbformat_minor: 5,
  metadata: {},
  cells: [
    {
      cell_type: 'code',
      id: 'c0',
      source: 'const x = 1;\nconsole.log(x);',
      metadata: {},
      outputs: [],
      execution_count: null,
    },
    {
      cell_type: 'markdown',
      id: 'c1',
      source: '# Heading',
      metadata: {},
    },
  ],
};

let notebook: Notebook;
let holder: HTMLDivElement;
let proposals: CellProposals;
let onResolve: ReturnType<typeof vi.fn<(id: string, decision: 'accept' | 'reject') => void>>;

beforeEach(() => {
  notebook = createNotebook(createRendermime('', {} as Contents.IManager));
  const model = new NotebookModel();
  model.fromJSON(CONTENT);
  notebook.model = model;
  holder = document.createElement('div');
  document.body.append(holder);
  Widget.attach(notebook, holder);
  onResolve = vi.fn();
  proposals = attachCellProposals(notebook, { onResolve });
});

afterEach(() => {
  proposals.dispose();
  const model = notebook.model;
  notebook.dispose();
  model?.dispose();
  holder.remove();
});

describe('computeLineDiff', () => {
  it('produces context, remove, and add lines', () => {
    expect(computeLineDiff('a\nb\nc', 'a\nB\nc\nd')).toEqual([
      { kind: 'context', text: 'a' },
      { kind: 'remove', text: 'b' },
      { kind: 'add', text: 'B' },
      { kind: 'context', text: 'c' },
      { kind: 'add', text: 'd' },
    ]);
  });
});

describe('attachCellProposals (#123, #249)', () => {
  it('renders a replace diff banner on the target cell and invokes Accept / Reject', () => {
    proposals.update([
      {
        id: 'edit-1',
        op: 'replace',
        index: 0,
        cellId: 'c0',
        cellType: 'code',
        originalSource: 'const x = 1;\nconsole.log(x);',
        proposedSource: 'const x = 42;\nconsole.log(x);',
      },
    ]);

    const cell0 = notebook.widgets[0]!.node;
    expect(cell0.classList.contains(CELL_HAS_PROPOSAL)).toBe(true);
    const banner = cell0.querySelector(`.${PROPOSAL_BANNER}`)!;
    expect(banner).not.toBeNull();
    expect(banner.textContent).toContain('- const x = 1;');
    expect(banner.textContent).toContain('+ const x = 42;');

    banner.querySelector<HTMLButtonElement>('.gn-proposal-accept')!.click();
    expect(onResolve).toHaveBeenCalledWith('edit-1', 'accept');

    banner.querySelector<HTMLButtonElement>('.gn-proposal-reject')!.click();
    expect(onResolve).toHaveBeenCalledWith('edit-1', 'reject');

    proposals.update([]);
    expect(cell0.classList.contains(CELL_HAS_PROPOSAL)).toBe(false);
    expect(cell0.querySelector(`.${PROPOSAL_BANNER}`)).toBeNull();
  });

  it('mounts insert proposals at the right insertion boundary and cleans up on dispose', () => {
    proposals.update([
      {
        id: 'edit-2',
        op: 'insert',
        index: 2,
        cellType: 'code',
        proposedSource: 'print("tail")',
      },
    ]);

    const lastCell = notebook.widgets[1]!.node;
    const banner = lastCell.querySelector(`.${PROPOSAL_BANNER}`)!;
    expect(banner).not.toBeNull();
    expect(banner.textContent).toContain('inserting a code cell below');
    expect(banner.textContent).toContain('+ print("tail")');

    proposals.dispose();
    expect(document.querySelector(`.${PROPOSAL_BANNER}`)).toBeNull();
  });

  it('renders delete proposal banners, insert-before-cell banners, empty-notebook inserts, and 24-line truncation', () => {
    // Delete proposal banner shows removed source lines and Accept/Reject.
    proposals.update([
      {
        id: 'edit-del',
        op: 'delete',
        index: 1,
        cellId: 'c1',
        cellType: 'markdown',
        originalSource: '# Heading\nLine 2',
      },
    ]);
    const cell1 = notebook.widgets[1]!.node;
    const delBanner = cell1.querySelector(`.${PROPOSAL_BANNER}`)!;
    expect(delBanner).not.toBeNull();
    expect(delBanner.textContent).toContain('deleting this Markdown cell');
    expect(delBanner.textContent).toContain('- # Heading');
    expect(delBanner.textContent).toContain('- Line 2');
    delBanner.querySelector<HTMLButtonElement>('.gn-proposal-accept')!.click();
    expect(onResolve).toHaveBeenCalledWith('edit-del', 'accept');

    // Insert before an existing cell (index 0) + 24-line truncation.
    const longSource = Array.from({ length: 30 }, (_, i) => `line_${i}`).join('\n');
    proposals.update([
      {
        id: 'edit-before',
        op: 'insert',
        index: 0,
        cellType: 'code',
        proposedSource: longSource,
      },
    ]);
    const cell0 = notebook.widgets[0]!.node;
    const beforeBanner = cell0.querySelector(`.${PROPOSAL_BANNER}`)!;
    expect(beforeBanner).not.toBeNull();
    expect(beforeBanner.textContent).toContain('inserting a code cell above');
    expect(beforeBanner.querySelectorAll('.gn-diff-add')).toHaveLength(24);
    expect(beforeBanner.textContent).toContain('… 6 more lines');

    // Empty notebook mounts insert banner directly on notebook.node.
    notebook.model!.sharedModel.deleteCell(1);
    notebook.model!.sharedModel.deleteCell(0);
    proposals.update([
      {
        id: 'edit-empty',
        op: 'insert',
        index: 0,
        cellType: 'code',
        proposedSource: 'print(1)',
      },
    ]);
    const emptyBanner = notebook.node.querySelector(`.${PROPOSAL_BANNER}`)!;
    expect(emptyBanner).not.toBeNull();
    expect(emptyBanner.textContent).toContain('Agent proposes inserting a code cell');
    expect(emptyBanner.textContent).not.toContain('above');
    expect(emptyBanner.textContent).not.toContain('below');
  });

  it('does not fall back to widgets[edit.index] when the target cellId was deleted', () => {
    proposals.update([
      {
        id: 'edit-stale',
        op: 'delete',
        index: 0,
        cellId: 'c0',
        cellType: 'code',
        originalSource: 'const x = 1;',
      },
    ]);
    expect(notebook.widgets[0]!.node.querySelector(`.${PROPOSAL_BANNER}`)).not.toBeNull();

    // User deletes cell c0; c1 shifts into index 0. Re-rendering the stale proposal must NOT
    // attach its delete banner to c1.
    notebook.model!.sharedModel.deleteCell(0);
    proposals.update([
      {
        id: 'edit-stale',
        op: 'delete',
        index: 0,
        cellId: 'c0',
        cellType: 'code',
        originalSource: 'const x = 1;',
      },
    ]);

    expect(notebook.widgets).toHaveLength(1);
    expect(notebook.widgets[0]!.model.id).toBe('c1');
    expect(notebook.widgets[0]!.node.classList.contains(CELL_HAS_PROPOSAL)).toBe(false);
    expect(notebook.node.querySelector(`.${PROPOSAL_BANNER}`)).toBeNull();
  });
});
