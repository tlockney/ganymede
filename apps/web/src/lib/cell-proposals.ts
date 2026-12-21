/**
 * Inline Accept / Reject proposal banners mounted directly on notebook cells
 * while the built-in agent proposes edits (`notebook_edit`, #123, #249).
 *
 * Pure DOM + JupyterLab Notebook attachment (no Pi runtime imports) so it
 * stays lightweight in the notebook pane and never pulls agent chunks into the
 * main bundle.
 */
import type { Notebook } from '@jupyterlab/notebook';
import { DisposableDelegate, type IDisposable } from '@lumino/disposable';
import type { EditDecision, PendingEdit } from '@ganymede-ui/agent/types';

export const PROPOSAL_BANNER = 'gn-agent-proposal';
export const CELL_HAS_PROPOSAL = 'gn-cell-has-proposal';

const MAX_DIFF_LINES = 24;

export interface DiffLine {
  kind: 'context' | 'add' | 'remove';
  text: string;
}

/**
 * Concise line-level diff between `original` and `proposed`. Falls back to a
 * simple remove-all / add-all diff for very large cells to keep rendering O(1).
 */
export function computeLineDiff(original: string, proposed: string): DiffLine[] {
  const a = original === '' ? [] : original.split('\n');
  const b = proposed === '' ? [] : proposed.split('\n');

  if (a.length * b.length > 40_000) {
    return [
      ...a.map(text => ({ kind: 'remove' as const, text })),
      ...b.map(text => ({ kind: 'add' as const, text })),
    ];
  }

  const m = a.length;
  const n = b.length;
  const dp: Uint16Array[] = Array.from({ length: m + 1 }, () => new Uint16Array(n + 1));
  for (let i = m - 1; i >= 0; i--) {
    for (let j = n - 1; j >= 0; j--) {
      dp[i]![j] = a[i] === b[j] ? dp[i + 1]![j + 1]! + 1 : Math.max(dp[i + 1]![j]!, dp[i]![j + 1]!);
    }
  }

  const out: DiffLine[] = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (a[i] === b[j]) {
      out.push({ kind: 'context', text: a[i]! });
      i++;
      j++;
    } else if (dp[i + 1]![j]! >= dp[i]![j + 1]!) {
      out.push({ kind: 'remove', text: a[i]! });
      i++;
    } else {
      out.push({ kind: 'add', text: b[j]! });
      j++;
    }
  }
  while (i < m) out.push({ kind: 'remove', text: a[i++]! });
  while (j < n) out.push({ kind: 'add', text: b[j++]! });
  return out;
}

function diffLinesFor(edit: PendingEdit): DiffLine[] {
  if (edit.op === 'insert') {
    const src = edit.proposedSource ?? '';
    return src === '' ? [] : src.split('\n').map(text => ({ kind: 'add' as const, text }));
  }
  if (edit.op === 'delete') {
    const src = edit.originalSource ?? '';
    return src === '' ? [] : src.split('\n').map(text => ({ kind: 'remove' as const, text }));
  }
  return computeLineDiff(edit.originalSource ?? '', edit.proposedSource ?? '');
}

function headingFor(edit: PendingEdit, placement: 'cell' | 'before' | 'after' | 'empty'): string {
  const kind = edit.cellType === 'markdown' ? 'Markdown' : 'code';
  if (edit.op === 'insert') {
    if (placement === 'after') return `Agent proposes inserting a ${kind} cell below`;
    if (placement === 'before') return `Agent proposes inserting a ${kind} cell above`;
    return `Agent proposes inserting a ${kind} cell`;
  }
  if (edit.op === 'delete') {
    return `Agent proposes deleting this ${kind} cell`;
  }
  return `Agent proposes editing this ${kind} cell`;
}

export interface CellProposals extends IDisposable {
  update(edits: readonly PendingEdit[]): void;
}

export function attachCellProposals(
  notebook: Notebook,
  options: { onResolve(id: string, decision: EditDecision): void },
): CellProposals {
  let disposed = false;
  let current: readonly PendingEdit[] = [];
  const mounted: HTMLElement[] = [];
  const markedCells: HTMLElement[] = [];

  const clear = () => {
    for (const node of mounted) node.remove();
    mounted.length = 0;
    for (const cellNode of markedCells) cellNode.classList.remove(CELL_HAS_PROPOSAL);
    markedCells.length = 0;
  };

  const render = () => {
    clear();
    if (disposed || notebook.isDisposed || current.length === 0) return;

    for (const edit of current) {
      let host: HTMLElement | undefined;
      let placement: 'cell' | 'before' | 'after' | 'empty';
      let append = false;

      if (edit.op === 'insert') {
        const at = notebook.widgets[edit.index];
        if (at) {
          host = at.node;
          placement = 'before';
        } else if (notebook.widgets.length > 0) {
          host = notebook.widgets[notebook.widgets.length - 1]!.node;
          placement = 'after';
          append = true;
        } else {
          host = notebook.node;
          placement = 'empty';
        }
      } else {
        const target = edit.cellId
          ? notebook.widgets.find(w => w.model.id === edit.cellId)
          : notebook.widgets[edit.index];
        if (target) {
          host = target.node;
          placement = 'cell';
        } else if (edit.cellId) {
          // Target cell was deleted while awaiting review; never attach the
          // banner to an unrelated cell shifted into `edit.index`.
          continue;
        } else {
          host = notebook.node;
          placement = 'empty';
        }
      }

      if (!host) continue;

      const banner = document.createElement('div');
      banner.className = `${PROPOSAL_BANNER} gn-proposal-${edit.op}`;
      banner.setAttribute('role', 'region');
      banner.setAttribute('aria-label', headingFor(edit, placement));
      banner.dataset.proposalId = edit.id;

      const stop = (e: Event) => e.stopPropagation();
      banner.addEventListener('mousedown', stop, true);
      banner.addEventListener('focusin', stop, true);

      const header = document.createElement('div');
      header.className = 'gn-proposal-header';

      const title = document.createElement('span');
      title.className = 'gn-proposal-title';
      title.textContent = headingFor(edit, placement);

      const actions = document.createElement('div');
      actions.className = 'gn-proposal-actions';

      const reject = document.createElement('button');
      reject.type = 'button';
      reject.className = 'gn-proposal-reject';
      reject.textContent = 'Reject';
      reject.addEventListener('click', e => {
        e.preventDefault();
        e.stopPropagation();
        options.onResolve(edit.id, 'reject');
      });

      const accept = document.createElement('button');
      accept.type = 'button';
      accept.className = 'gn-proposal-accept';
      accept.textContent = 'Accept';
      accept.addEventListener('click', e => {
        e.preventDefault();
        e.stopPropagation();
        options.onResolve(edit.id, 'accept');
      });

      actions.append(reject, accept);
      header.append(title, actions);
      banner.append(header);

      const lines = diffLinesFor(edit);
      if (lines.length > 0) {
        const pre = document.createElement('pre');
        pre.className = 'gn-proposal-diff';
        const shown = lines.slice(0, MAX_DIFF_LINES);
        for (const line of shown) {
          const row = document.createElement('span');
          row.className = `gn-diff-line gn-diff-${line.kind}`;
          const prefix = line.kind === 'add' ? '+ ' : line.kind === 'remove' ? '- ' : '  ';
          row.textContent = `${prefix}${line.text}\n`;
          pre.append(row);
        }
        if (lines.length > MAX_DIFF_LINES) {
          const more = document.createElement('span');
          more.className = 'gn-diff-line gn-diff-context';
          more.textContent = `… ${lines.length - MAX_DIFF_LINES} more lines`;
          pre.append(more);
        }
        banner.append(pre);
      }

      if (append) {
        host.append(banner);
      } else {
        host.prepend(banner);
      }
      mounted.push(banner);
      if (placement === 'cell') {
        host.classList.add(CELL_HAS_PROPOSAL);
        markedCells.push(host);
      }
    }
  };

  const onCells = () => {
    if (current.length > 0) queueMicrotask(render);
  };
  const cells = notebook.model?.cells;
  cells?.changed.connect(onCells);

  const disposable = new DisposableDelegate(() => {
    disposed = true;
    cells?.changed.disconnect(onCells);
    clear();
  });

  return {
    get isDisposed() {
      return disposable.isDisposed;
    },
    dispose: () => disposable.dispose(),
    update(edits: readonly PendingEdit[]) {
      current = edits;
      render();
    },
  };
}
