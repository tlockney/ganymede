/**
 * Type errors as you type (#669): cdp-kernel's language service checks the
 * cell being edited against the cells that ran and answers over the
 * `cdp-kernel.diagnostics.v1` comm (its `docs/notebooks.md`, "Type errors
 * for frontends"). Each answer becomes CodeMirror lint marks on that cell,
 * with the message and `TS<code>` on hover.
 *
 * Only code cells of a TypeScript or JavaScript kernel are checked. A
 * kernel that doesn't answer the comm closes it, and nothing is shown for
 * that kernel: other languages, and a cdp-kernel started with
 * `--no-language-service`. The in-app and browser kernels answer, from the
 * TypeScript they load (`kernel-typescript.ts`, #684). A restart closes
 * the comm without telling us; it opens again once the kernel is back. The
 * switch ("Show or Hide Type Errors") is the app's, kept in local storage
 * and on by default.
 */
import { setDiagnostics, type Diagnostic } from '@codemirror/lint';
import type { ISessionContext } from '@jupyterlab/apputils';
import type { Cell } from '@jupyterlab/cells';
import type { CodeMirrorEditor } from '@jupyterlab/codemirror';
import type { Notebook } from '@jupyterlab/notebook';
import type { IDisposable } from '@lumino/disposable';
import { Signal } from '@lumino/signaling';
import { codePointToOffset } from './code-points';
import { attachKernelComm } from './kernel-comm';
import type { KernelDiagnostic } from '@ganymede-ui/agent/types';

export { codePointToOffset };

/** The comm target cdp-kernel answers checks on. */
export const TYPE_ERRORS_TARGET = 'cdp-kernel.diagnostics.v1';
/** How long an edit pauses before the cell is sent for a check. */
export const TYPE_ERRORS_DELAY_MS = 400;
/**
 * When the kernel can't tell yet (its TypeScript is still loading, which
 * takes a second or more on a first request), the cell is asked again
 * after this, doubling each time up to 8 s, at most `TYPE_ERRORS_RETRIES`
 * times until it answers or the cell changes (#668).
 */
export const TYPE_ERRORS_RETRY_MS = 1000;
export const TYPE_ERRORS_RETRIES = 6;

const KEY = 'ganymede-ui:type-errors';
/** The switch for this page when local storage can't hold it. */
let fallback: boolean | undefined;
const changed = new Signal<object, boolean>({});
// Another window (each Mac window is its own web view) changed the switch.
if (typeof window !== 'undefined') {
  window.addEventListener('storage', e => {
    if (e.key === KEY || e.key === null) changed.emit(typeErrorsEnabled());
  });
}

/** Whether type errors show; on unless the person turned them off. */
export function typeErrorsEnabled(): boolean {
  try {
    return localStorage.getItem(KEY) !== 'off';
  } catch {
    return fallback ?? true;
  }
}

/** Turn type errors on or off, for every open notebook, and remember it. */
export function setTypeErrorsEnabled(on: boolean): void {
  try {
    if (on) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, 'off');
    fallback = undefined;
  } catch {
    // Private mode: for this page only.
    fallback = on;
  }
  changed.emit(on);
}

/** For tests: forget a switch kept only in this page. */
export function resetTypeErrorsForTests(): void {
  fallback = undefined;
  try {
    localStorage.removeItem(KEY);
  } catch {
    // Nothing kept.
  }
}

/**
 * The kernel's diagnostics as lint marks on `code`. Entries that aren't
 * well formed are left out. An empty range is widened to the character at
 * it (or before it, at the end), so it shows.
 */
export function toDiagnostics(code: string, raw: unknown): Diagnostic[] {
  if (!Array.isArray(raw)) return [];
  const out: Diagnostic[] = [];
  for (const entry of raw as unknown[]) {
    if (!entry || typeof entry !== 'object') continue;
    const d = entry as Record<string, unknown>;
    if (!Number.isInteger(d.start) || !Number.isInteger(d.end) || typeof d.message !== 'string') {
      continue;
    }
    let from = codePointToOffset(code, d.start as number);
    let to = Math.max(from, codePointToOffset(code, d.end as number));
    if (from === to) {
      if (to < code.length) {
        // The whole character: a surrogate pair is one.
        to += code.codePointAt(to)! > 0xffff ? 2 : 1;
      } else if (from > 0) {
        from -= code.codePointAt(from - 2)! > 0xffff ? 2 : 1;
      } else {
        continue;
      }
    }
    out.push({
      from,
      to,
      severity: d.severity === 'warning' ? 'warning' : d.severity === 'error' ? 'error' : 'info',
      message: d.message,
      ...(typeof d.code === 'number' ? { source: `TS${d.code}` } : {}),
    });
  }
  return out;
}

/** What the kernel answers: `diagnostics` is null when it can't tell. */
interface Answer {
  request?: unknown;
  diagnostics?: unknown;
}

/** How long the agent's `code_check` waits for an answer before giving up (#1151). */
export const TYPE_ERRORS_CHECK_TIMEOUT_MS = 10_000;

/**
 * The type-errors handle's agent side (#1151): type-check code the notebook
 * hasn't run, over the same comm, without touching the marks on its cells.
 */
export interface TypeErrorsHandle extends IDisposable {
  /**
   * Type errors in `code`, checked against the cells that ran (#1151).
   * `null` when the kernel can't tell yet or the check went over its
   * budget; `'unavailable'` when the comm isn't open, so this kernel
   * doesn't check.
   */
  check(code: string, signal?: AbortSignal): Promise<KernelDiagnostic[] | null | 'unavailable'>;
}

/**
 * The kernel's answer as `KernelDiagnostic[]`, keeping its code-point
 * offsets (#1151). Entries that aren't well formed are left out, as
 * `toDiagnostics` leaves them out of the marks.
 */
export function toKernelDiagnostics(raw: unknown): KernelDiagnostic[] {
  if (!Array.isArray(raw)) return [];
  const out: KernelDiagnostic[] = [];
  for (const entry of raw as unknown[]) {
    if (!entry || typeof entry !== 'object') continue;
    const d = entry as Record<string, unknown>;
    if (!Number.isInteger(d.start) || !Number.isInteger(d.end) || typeof d.message !== 'string') {
      continue;
    }
    out.push({
      start: d.start as number,
      end: d.end as number,
      severity: d.severity === 'warning' ? 'warning' : d.severity === 'error' ? 'error' : 'info',
      ...(typeof d.code === 'number' ? { code: d.code } : {}),
      message: d.message,
    });
  }
  return out;
}

/**
 * Check the code cells of `notebook` as they are edited, while its kernel
 * answers the diagnostics comm and the switch is on.
 */
export function attachTypeErrors(
  notebook: Notebook,
  session: ISessionContext,
  delay = TYPE_ERRORS_DELAY_MS,
): TypeErrorsHandle {
  /** Each cell's latest request and the text it checked, by the cell model's id. */
  const latest = new Map<string, { request: number; code: string }>();
  /** How many "can't tell" answers in a row each cell has had for its text. */
  const unknown = new Map<string, number>();
  /** The agent's checks waiting on an answer, by their request (#1151). */
  const checks = new Map<
    number,
    { resolve(answer: KernelDiagnostic[] | null | 'unavailable'): void; stop(): void }
  >();
  let nextRequest = 0;
  const timers = new Map<string, ReturnType<typeof setTimeout>>();
  /** Cells whose editor has marks of ours. */
  const marked = new Set<string>();
  const watched = new Map<string, () => void>();
  let disposed = false;

  /** Answer a waiting check, and forget it (#1151). */
  const settle = (request: number, answer: KernelDiagnostic[] | null | 'unavailable') => {
    const wait = checks.get(request);
    if (!wait) return;
    checks.delete(request);
    wait.stop();
    wait.resolve(answer);
  };

  /** Answer every waiting check: the comm is gone (#1151). */
  const settleAll = () => {
    for (const request of [...checks.keys()]) settle(request, 'unavailable');
  };

  const cellOf = (id: string): Cell | undefined =>
    notebook.isDisposed ? undefined : notebook.widgets.find(w => w.model.id === id);

  const mark = (id: string, diagnostics: Diagnostic[]) => {
    const cell = cellOf(id);
    const view = (cell?.editor as CodeMirrorEditor | null | undefined)?.editor;
    if (!cell || cell.isDisposed || !view) return;
    view.dispatch(setDiagnostics(view.state, diagnostics));
    if (diagnostics.length) marked.add(id);
    else marked.delete(id);
  };

  const clearMarks = () => {
    for (const id of [...marked]) mark(id, []);
    marked.clear();
  };

  const receive = (data: Answer) => {
    // The agent's check, if that is what answered (#1151).
    if (typeof data.request === 'number' && checks.has(data.request)) {
      settle(
        data.request,
        Array.isArray(data.diagnostics) ? toKernelDiagnostics(data.diagnostics) : null,
      );
      return;
    }
    for (const [id, entry] of latest) {
      if (entry.request !== data.request) continue;
      latest.delete(id);
      // The cell changed since the request: its next check follows.
      if (cellOf(id)?.model.sharedModel.getSource() !== entry.code) return;
      // The kernel can't tell: the marks stay as they are, and the cell is
      // asked again in a while, as the kernel may be loading TypeScript.
      if (data.diagnostics === null || !Array.isArray(data.diagnostics)) {
        const tries = (unknown.get(id) ?? 0) + 1;
        unknown.set(id, tries);
        if (tries <= TYPE_ERRORS_RETRIES) {
          schedule(id, Math.min(TYPE_ERRORS_RETRY_MS * 2 ** (tries - 1), 8000));
        }
        return;
      }
      unknown.delete(id);
      mark(id, toDiagnostics(entry.code, data.diagnostics));
      return;
    }
    // Not the latest request for any cell: stale.
  };

  const checkActive = () => {
    const cell = notebook.activeCell;
    if (cell?.model.type === 'code') schedule(cell.model.id);
  };

  const link = attachKernelComm(session, {
    target: TYPE_ERRORS_TARGET,
    enabled: typeErrorsEnabled,
    onMessage: data => receive(data as Answer),
    onOpened: checkActive,
    // The comm went: what waits on it, and the marks, go too.
    onClosed: () => {
      for (const timer of timers.values()) clearTimeout(timer);
      timers.clear();
      latest.clear();
      unknown.clear();
      settleAll();
      clearMarks();
    },
  });

  const check = (id: string) => {
    timers.delete(id);
    const cell = cellOf(id);
    if (!cell || cell.model.type !== 'code') return;
    const code = cell.model.sharedModel.getSource();
    const request = ++nextRequest;
    latest.set(id, { request, code });
    // A send that fails drops the comm, which clears what waited on it.
    link.send({ request, code });
  };

  function schedule(id: string, wait = delay) {
    if (!link.isOpen) return;
    clearTimeout(timers.get(id));
    timers.set(
      id,
      setTimeout(() => check(id), wait),
    );
  }

  const onSwitch = () => link.refresh();

  /**
   * Type-check `code` for the agent (#1151): the same comm, its own request,
   * and no marks on any cell. Gives up with `null` after
   * `TYPE_ERRORS_CHECK_TIMEOUT_MS` or on abort.
   */
  const checkCode = (code: string, signal?: AbortSignal) =>
    new Promise<KernelDiagnostic[] | null | 'unavailable'>(resolve => {
      if (disposed || !link.isOpen) {
        resolve('unavailable');
        return;
      }
      if (signal?.aborted) {
        resolve(null);
        return;
      }
      const request = ++nextRequest;
      const onAbort = () => settle(request, null);
      const timer = setTimeout(() => settle(request, null), TYPE_ERRORS_CHECK_TIMEOUT_MS);
      checks.set(request, {
        resolve,
        stop: () => {
          clearTimeout(timer);
          signal?.removeEventListener('abort', onAbort);
        },
      });
      signal?.addEventListener('abort', onAbort, { once: true });
      // A send that fails drops the comm, which answers what waited on it.
      link.send({ request, code });
    });

  // Edits: one watcher per code cell of the model.
  const syncCells = () => {
    const cells = notebook.model?.cells;
    if (!cells || disposed) return;
    const present = new Set<string>();
    for (const model of cells) {
      if (model.type !== 'code') continue;
      const id = model.id;
      present.add(id);
      if (watched.has(id)) continue;
      const onChange = (_: unknown, change: { sourceChange?: unknown }) => {
        if (!change.sourceChange) return;
        // New text: the retries start over.
        unknown.delete(id);
        schedule(id);
      };
      model.sharedModel.changed.connect(onChange);
      watched.set(id, () => model.sharedModel.changed.disconnect(onChange));
    }
    // A cell that went, or is no longer code: its marks go with it.
    for (const [id, unwatch] of watched) {
      if (present.has(id)) continue;
      unwatch();
      watched.delete(id);
      clearTimeout(timers.get(id));
      timers.delete(id);
      latest.delete(id);
      unknown.delete(id);
      if (marked.has(id)) mark(id, []);
    }
    for (const id of [...marked]) if (!present.has(id)) mark(id, []);
  };

  notebook.model?.cells.changed.connect(syncCells);
  changed.connect(onSwitch);
  syncCells();

  return {
    check: checkCode,
    get isDisposed() {
      return disposed;
    },
    dispose() {
      if (disposed) return;
      disposed = true;
      link.dispose();
      settleAll();
      for (const unwatch of watched.values()) unwatch();
      watched.clear();
      changed.disconnect(onSwitch);
      if (!notebook.isDisposed) notebook.model?.cells.changed.disconnect(syncCells);
    },
  };
}
