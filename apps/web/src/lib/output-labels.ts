/**
 * Output hierarchy (#813): what an output is, before its text.
 *
 * - An error output gets an "Execution failed" label and its exception
 *   summary (`ename: evalue`) above the traceback, which is long and ends
 *   with that line. An interrupt says "Execution stopped": Jupyter's
 *   `KeyboardInterrupt`, or cdp-kernel's `Interrupted`.
 * - A `stderr` stream gets a "Warning" label.
 * - A long stream (a loop's prints, a training log) shows its last lines,
 *   with a "Log, N lines" label and a "View full log" button that opens
 *   all of it and "Show last lines" to go back.
 * - Under each cell's outputs, below a hairline, a meta line says what they
 *   are and how long the run took ("SVG · 38 ms"), or "saved output" for
 *   outputs that came from the file and that this page hasn't run (#852).
 * - A chart or table wider than the prose column goes wide: the class
 *   `gn-mod-wide` has jupyter.css span the pane with it, past the column
 *   on both sides, capped inside the pane. A stream never does (its text
 *   has no image or table to measure; it scrolls in its own box, #133).
 *
 * JupyterLab renders each output into a widget it replaces when a stream
 * grows, so the labels are plain DOM added to the rendered output and put
 * back whenever the cell's DOM changes: only the cell whose subtree changed
 * is looked at again. Each pass changes nothing when the labels are already
 * right, so it ends.
 */
import { type Cell, CodeCell } from '@jupyterlab/cells';
import type * as nbformat from '@jupyterlab/nbformat';
import type { Notebook } from '@jupyterlab/notebook';
import type { PartialJSONValue } from '@lumino/coreutils';
import type { IDisposable } from '@lumino/disposable';
import { guardCellControl } from './cell-control-guard';
import { drawnChartMime } from './expanded-view';
import type { RunStatus } from './run-status';
import { type RenderedTable, TABLE_MIME, type TableResource, tableWidgetFor } from './table-output';

/** A stream longer than this many lines shows only its tail until opened. */
export const LOG_LINES = 20;

/** A table with more than this many rows offers an "Expand table" button (#822). */
export const TABLE_EXPAND_ROWS = 15;

/** The class of an output wider than the prose column: jupyter.css spans
 * the pane with it, past the column on both sides (#814). */
export const WIDE = 'gn-mod-wide';

/** The gutter a wide output leaves around the pane it spans: the column's
 * own side padding (jupyter.css). `--gn-pane`, set on the notebook's scroll
 * area, is the pane's client width less this on each side. */
export const PANE_GUTTER = 32;

/** Slack (px) around the prose column, so a window resized onto the line
 * doesn't flip an output's class back and forth. */
export const WIDE_SLACK = 8;

const BAR = 'gn-output-bar';
const META = 'gn-output-meta';

/** What a click on an output bar's expand button asks to open (#822, #1399). */
export type ExpandOutputRequest = {
  kind: 'table' | 'chart';
  cell: CodeCell;
  outputIndex: number;
  output: nbformat.IOutput;
  widget?: RenderedTable;
  opener: HTMLElement;
};

type Options = {
  /**
   * The run queue: the time a run took is counted from it, and whether the
   * cell has run here says if its outputs are only what the file held.
   */
  runs: RunStatus;
  /**
   * Opens a full-window view of a table or chart output when "Expand table"
   * or "Expand chart" is clicked (#822, #1399).
   */
  onExpandOutput?: (request: ExpandOutputRequest) => void;
};

export type OutputLabels = IDisposable & {
  /** Look again, for a change the notebook's DOM doesn't show (a kernel came or went). */
  refresh(): void;
};

/**
 * An error output from an interrupt: Jupyter's `KeyboardInterrupt`, or
 * cdp-kernel's `Interrupted` (`Execution interrupted`), as this app's own
 * kernels say it. Shared by the output label and the cell's run state.
 * The name's type is loose: an unrecognized output's fields are JSON.
 */
export function isInterrupt(ename: string | PartialJSONValue | undefined): boolean {
  return (
    ename === 'KeyboardInterrupt' ||
    ename === "<class 'KeyboardInterrupt'>" ||
    ename === 'Interrupted'
  );
}

/**
 * A stream's text, however it was saved: a string or a list of lines. The
 * output's type is loose: an unrecognized output's fields are JSON.
 */
export function streamText(output: nbformat.IStream | nbformat.IUnrecognizedOutput): string {
  return Array.isArray(output.text) ? output.text.join('') : String(output.text ?? '');
}

/**
 * The width of the column a cell's outputs sit in, past the prompt: the
 * output row's width, less a prompt beside it. Measured on the row rather
 * than the output, so it is the same however `gn-mod-wide` has the output
 * laid out. A prompt stacked above the output (JupyterLab's own narrow
 * layout) or hidden (the compact one) gives the output the row's whole
 * width: its width is the row's, or nothing.
 */
function columnOf(out: HTMLElement): number {
  const child = out.closest<HTMLElement>('.jp-OutputArea-child');
  const row = child?.clientWidth ?? out.clientWidth;
  const prompt = child?.querySelector<HTMLElement>('.jp-OutputPrompt');
  const side =
    prompt && prompt.clientWidth > 0 && prompt.clientWidth < row ? prompt.clientWidth : 0;
  return row - side;
}

/**
 * Whether an image or table `measure` px wide is past the `column` px prose
 * column (#814): past it with `WIDE_SLACK` it goes wide, back under it with
 * slack it stops, and in between it keeps the class it has, so a resize
 * that lands it on the line doesn't flip it back and forth. Nothing
 * measured — an image that hasn't loaded, or no image or table at all,
 * a stream — is never wide.
 */
export function pastColumn(measure: number, column: number, wide: boolean): boolean {
  if (measure <= 0) return false;
  return measure > column + WIDE_SLACK ? true : measure < column - WIDE_SLACK ? false : wide;
}

/**
 * What the label above one output says, or undefined for an output with none.
 * `counted` is the stream's line count when it was already taken, so a long
 * log isn't counted again on every pass.
 */
export function labelFor(
  output: nbformat.IOutput,
  counted?: number,
): { label: string; kind: string; summary?: string; lines?: number } | undefined {
  if (output.output_type === 'error') {
    const summary = `${output.ename}: ${output.evalue}`.replace(/\s+/g, ' ').trim();
    return isInterrupt(output.ename)
      ? { label: 'Execution stopped', kind: 'stopped', summary }
      : { label: 'Execution failed', kind: 'error', summary };
  }
  if (output.output_type === 'stream') {
    const lines = counted ?? streamText(output).replace(/\n$/, '').split('\n').length;
    return output.name === 'stderr'
      ? { label: 'Warning', kind: 'warning', lines }
      : // The bar of a collapsed log says what it holds, not just "…".
        { label: lines > LOG_LINES ? `Log, ${lines} lines` : '', kind: 'stream', lines };
  }
  return undefined;
}

/** One output's kind, as the meta line names it. */
function kindOf(output: nbformat.IOutput): string | undefined {
  if (output.output_type === 'stream') return output.name === 'stderr' ? 'Warning' : 'Text';
  if (output.output_type === 'error') return 'Error';
  const data = (output as nbformat.IDisplayData).data;
  if (!data) return undefined;
  if (data['image/svg+xml'] !== undefined) return 'SVG';
  if (data['image/png'] !== undefined || data['image/jpeg'] !== undefined) return 'Image';
  if (data[TABLE_MIME] !== undefined) return 'Table';
  const html = data['text/html'];
  const htmlText = Array.isArray(html) ? html.join('') : html;
  if (typeof htmlText === 'string' && /<table[\s>]/i.test(htmlText)) return 'Table';
  for (const [mime, kind] of [
    ['text/html', 'HTML'],
    ['text/markdown', 'Markdown'],
    ['application/json', 'JSON'],
    ['text/plain', 'Text'],
  ] as const)
    if (data[mime] !== undefined) return kind;
  return undefined;
}

/**
 * What a cell's outputs are made of, in the order they first appear:
 * "Text", "Image", "Text and table".
 */
export function outputKinds(outputs: readonly nbformat.IOutput[]): string[] {
  const kinds: string[] = [];
  for (const output of outputs) {
    const kind = kindOf(output);
    if (kind && !kinds.includes(kind)) kinds.push(kind);
  }
  return kinds;
}

/** How a run's time is written: "38 ms", "1.2 s", "18 s". */
export function formatOutputTime(ms: number): string {
  if (!Number.isFinite(ms) || ms < 0) return '';
  const rounded = Math.round(ms);
  if (rounded < 1000) return `${rounded} ms`;
  const seconds = rounded / 1000;
  return seconds < 10 ? `${Math.round(seconds * 10) / 10} s` : `${Math.round(seconds)} s`;
}

/**
 * What a cell's meta line says, or undefined for no line: "saved output" for
 * outputs that came from the file, else what they are and how long the run
 * took ("SVG · 38 ms"). The journal's cards list the kinds only, with no time.
 */
export function outputMetaText(
  outputs: readonly nbformat.IOutput[],
  { saved = false, ms }: { saved?: boolean; ms?: number } = {},
): string | undefined {
  if (outputs.length === 0) return undefined;
  const parts = saved
    ? ['saved output']
    : [...outputKinds(outputs), ...(ms === undefined ? [] : [formatOutputTime(ms)])];
  return parts.length > 0 ? parts.join(' · ') : undefined;
}

/** Whether a `TableResource` payload should show an inline "Expand table" button (#822). */
export function dataTableExpandInfo(
  resource: TableResource | undefined,
  scroller?: HTMLElement | null,
  wide = false,
): { show: boolean; label: string } {
  const shown = Array.isArray(resource?.data) ? resource.data.length : 0;
  const rows = resource?.ganymede?.rows;
  const total = typeof rows === 'number' && rows > shown ? rows : shown;
  const overflows =
    !!scroller &&
    ((scroller.clientHeight > 0 && scroller.scrollHeight > scroller.clientHeight + 1) ||
      (scroller.clientWidth > 0 && scroller.scrollWidth > scroller.clientWidth + 1));
  const show = total > shown || shown > TABLE_EXPAND_ROWS || overflows || wide;
  const label =
    total > 0 ? `Table, ${total.toLocaleString('en-US')} ${total === 1 ? 'row' : 'rows'}` : 'Table';
  return { show, label };
}

/** Whether a notebook output is a table that benefits from the full-window table view (#822). */
export function outputTableExpandInfo(
  output: nbformat.IOutput,
  out?: HTMLElement | null,
): { show: boolean; label: string } {
  const data = (output as nbformat.IDisplayData | undefined)?.data;
  if (!data) return { show: false, label: 'Table' };
  const wide = !!out?.classList.contains(WIDE);
  if (data[TABLE_MIME] !== undefined) {
    const scroller = out?.querySelector<HTMLElement>('.gm-table-scroll');
    return dataTableExpandInfo(data[TABLE_MIME] as TableResource, scroller, wide);
  }
  const rawHtml = data['text/html'];
  const html = Array.isArray(rawHtml) ? rawHtml.join('') : rawHtml;
  if (typeof html === 'string' && /<table[\s>]/i.test(html)) {
    const rowCount = html.match(/<tr[\s>]/gi)?.length ?? 0;
    const firstRow = html.match(/<tr[\s>][\s\S]*?<\/tr>/i)?.[0] ?? '';
    const colCount = firstRow.match(/<t[hd][\s>]/gi)?.length ?? 0;
    const tableEl = out?.querySelector<HTMLElement>('table');
    const overflows =
      !!out &&
      out.clientWidth > 0 &&
      (out.scrollWidth > out.clientWidth + 1 ||
        (!!tableEl && tableEl.scrollWidth > out.clientWidth + 1));
    const show = rowCount > TABLE_EXPAND_ROWS || colCount > 5 || overflows || wide;
    return { show, label: 'Table' };
  }
  return { show: false, label: 'Table' };
}

export function attachOutputLabels(
  notebook: Notebook,
  { runs, onExpandOutput }: Options,
): OutputLabels {
  let disposed = false;
  let scheduled = false;
  /** Output indexes a person opened to the full log, by cell model. */
  const opened = new WeakMap<object, Set<number>>();
  /** Stream line counts, by output model until its text's length changes. */
  const lineCounts = new WeakMap<object, { len: number; lines: number }>();
  /** Outputs lists already wired to forget `opened` when they are cleared. */
  const wired = new WeakSet<object>();
  /**
   * What each cell's meta line depends on (`phase|ran|time`), so a queue tick
   * looks at only the cells whose line would change (#852): a run starting,
   * a run finished, the first run of a cell whose outputs the file held.
   */
  const metaKeys = new Map<object, string>();
  /** Images already given a load listener, so it is given only once. */
  const loads = new WeakSet<HTMLImageElement>();
  /** Cells whose DOM changed, for the next pass to look at; `all` is all of them. */
  const dirty = new Set<CodeCell>();
  let all = false;

  /** A stream's line count, counted only when its text's length changed. */
  const countedLines = (item: object, output: nbformat.IStream | nbformat.IUnrecognizedOutput) => {
    const len = streamText(output).length;
    const hit = lineCounts.get(item);
    if (hit && hit.len === len) return hit.lines;
    const lines = streamText(output).replace(/\n$/, '').split('\n').length;
    lineCounts.set(item, { len, lines });
    return lines;
  };

  const decorateCell = (cell: CodeCell) => {
    const area = cell.outputArea;
    const model = cell.model.outputs;
    // A cleared output area is a re-run: what a person opened to the full
    // log belonged to the outputs that are gone, so a re-run opens at the
    // tail again. The signal, not the DOM, says it: the DOM may not change
    // between the clear and the first new output.
    if (!wired.has(model)) {
      wired.add(model);
      model.changed.connect(sender => {
        if (sender.length === 0) opened.delete(cell.model);
      });
    }
    // The run's time comes from the run queue (below), so it covers every
    // output the run made, and stops when the cell is idle again.
    // A cell's meta line: below its outputs, under a hairline, what they are
    // and how long the run took (#852). The time comes from the run queue,
    // so it covers every output the run made, not just one; a cell whose
    // outputs came from the file, and that this page hasn't run, says
    // "saved output" instead, with or without a kernel attached.
    const outputs = model.toJSON() as nbformat.IOutput[];
    let meta = area.node.querySelector<HTMLElement>(`:scope > .${META}`);
    const state = runs.stateOf(cell.model);
    const text = outputMetaText(outputs, {
      saved: !runs.hasRun(cell.model),
      // While the cell runs, the gutter counts the seconds; the meta line
      // has them once the run is done.
      ms: state ? undefined : runs.lastRun(cell.model),
    });
    if (text === undefined) meta?.remove();
    else {
      if (!meta) {
        meta = document.createElement('div');
        meta.className = META;
        area.node.append(meta);
      }
      if (meta.textContent !== text) meta.textContent = text;
      // Set or removed on every pass: the line says the same thing whatever
      // ran before (#852).
      const title = runs.hasRun(cell.model)
        ? ''
        : 'Saved with the notebook. Run the cell to replace it.';
      if (title) meta.title = title;
      else meta.removeAttribute('title');
    }

    for (let i = 0; i < model.length; i++) {
      const out = area.widgets[i]?.node.querySelector<HTMLElement>('.jp-OutputArea-output');
      if (!out) continue;
      const item = model.get(i);
      const json = item.toJSON();
      // Wide charts and tables (#814): an image's own width, or a table's
      // content, past the column the cell's outputs sit in, has jupyter.css
      // span the pane with the output, past the column on both sides, capped
      // inside the pane. An image that hasn't loaded yet is listened for
      // once, and decides then; a stream has no image or table to measure,
      // so it never goes wide. The class is kept within WIDE_SLACK of the
      // column, so a resize onto the line doesn't flip it back and forth.
      const images = [...out.querySelectorAll<HTMLImageElement>('img')];
      for (const image of images) {
        if (image.naturalWidth > 0 || loads.has(image)) continue;
        loads.add(image);
        image.addEventListener('load', rescan, { once: true });
      }
      out.classList.toggle(
        WIDE,
        pastColumn(
          Math.max(
            -1,
            ...images.map(image => image.naturalWidth),
            ...[...out.querySelectorAll<HTMLElement>('.gm-table-scroll table')].map(
              table => table.scrollWidth,
            ),
          ),
          columnOf(out),
          out.classList.contains(WIDE),
        ),
      );
      if (out.classList.contains(WIDE)) {
        // Where the span starts (#852): the card's left padding holds the run
        // gutter, so its row starts right of the pane's gutter, and a span
        // centred on the pane has to start left of the row. Measured, not
        // assumed: the pane's gutter (jupyter.css's 32px) is at the column's
        // left edge, wherever the card's padding has put the row.
        const row = out.parentElement?.getBoundingClientRect().left;
        if (row !== undefined && paneEl) {
          const left = `${Math.round(paneEl.getBoundingClientRect().left + PANE_GUTTER - row)}px`;
          if (out.style.getPropertyValue('--gn-wide-left') !== left) {
            out.style.setProperty('--gn-wide-left', left);
          }
        }
      }
      const info = labelFor(
        json,
        json.output_type === 'stream' ? countedLines(item, json) : undefined,
      );
      const tableInfo = !info && onExpandOutput ? outputTableExpandInfo(json, out) : undefined;
      const open = opened.get(cell.model)?.has(i) ?? false;
      const long = (info?.lines ?? 0) > LOG_LINES;
      const expandTable = Boolean(tableInfo?.show);
      // A chart gets its bar only when nothing else gives the output one.
      const expandChart =
        !info &&
        !expandTable &&
        Boolean(onExpandOutput) &&
        drawnChartMime(
          (json as nbformat.IDisplayData).data,
          notebook.rendermime,
          Boolean(cell.model.trusted),
        ) !== undefined;
      const showBar = Boolean((info && (info.label || long)) || expandTable || expandChart);
      const barKind = info ? info.kind : expandChart ? 'chart' : 'table';
      const barLabel = info?.label ?? (expandTable ? tableInfo!.label : expandChart ? 'Chart' : '');
      const key = showBar
        ? [barKind, barLabel, info?.summary ?? '', long, open, expandTable, expandChart].join('|')
        : '';
      let bar = out.querySelector<HTMLElement>(`:scope > .${BAR}`);
      if (!showBar) {
        bar?.remove();
        out.classList.remove('gn-log-tail', 'gn-log-full');
        continue;
      }
      out.classList.toggle('gn-log-tail', long && !open);
      out.classList.toggle('gn-log-full', long && open);
      if (bar?.dataset.key !== key) {
        bar?.remove();
        bar = document.createElement('div');
        bar.className = BAR;
        bar.dataset.key = key;
        bar.dataset.kind = barKind;
        bar.dataset.index = String(i);
        if (barLabel) {
          const label = document.createElement('span');
          label.className = 'gn-output-label';
          label.textContent = barLabel;
          bar.append(label);
        }
        if (info?.summary) {
          const summary = document.createElement('span');
          summary.className = 'gn-output-summary';
          summary.textContent = info.summary;
          bar.append(summary);
        }
        if (long) {
          const toggle = document.createElement('button');
          toggle.type = 'button';
          toggle.className = 'gn-output-toggle';
          toggle.dataset.gnOutput = 'log';
          toggle.textContent = open ? 'Show last lines' : 'View full log';
          toggle.setAttribute('aria-expanded', String(open));
          bar.append(toggle);
        } else if (expandTable) {
          const toggle = document.createElement('button');
          toggle.type = 'button';
          toggle.className = 'gn-output-toggle';
          toggle.dataset.gnOutput = 'table';
          toggle.textContent = 'Expand table';
          bar.append(toggle);
        } else if (expandChart) {
          const toggle = document.createElement('button');
          toggle.type = 'button';
          toggle.className = 'gn-output-toggle';
          toggle.dataset.gnOutput = 'chart';
          toggle.textContent = 'Expand chart';
          bar.append(toggle);
        }
        out.prepend(bar);
      }
      // The full log forgets where the tail was, so going back to the tail
      // (Show last lines) scrolls to its end again (#1268).
      if (long && open) {
        const pre = out.querySelector<HTMLElement>('pre');
        if (pre) delete pre.dataset.gnTail;
      }
      // The tail: a long log opens at its end, and follows it as it grows.
      if (long && !open) {
        const pre = out.querySelector<HTMLElement>('pre');
        const text = model.get(i).toJSON().text;
        const len = String(Array.isArray(text) ? text.join('').length : String(text ?? '').length);
        if (pre && pre.dataset.gnTail !== len) {
          pre.dataset.gnTail = len;
          pre.scrollTop = pre.scrollHeight;
        }
      }
    }
  };

  /** Look again at `everything`, at the cells whose DOM changed, or at all of them. */
  const scan = (everything = false) => {
    scheduled = false;
    const every = everything || all;
    all = false;
    if (disposed || notebook.isDisposed) {
      dirty.clear();
      return;
    }
    setPane();
    if (every) {
      dirty.clear();
      notebook.widgets.forEach((cell: Cell) => {
        if (cell instanceof CodeCell && !cell.isDisposed) decorateCell(cell);
      });
    } else {
      dirty.forEach(cell => {
        if (!cell.isDisposed) decorateCell(cell);
      });
      dirty.clear();
    }
  };
  const schedule = () => {
    if (scheduled || disposed) return;
    scheduled = true;
    queueMicrotask(() => scan());
  };
  /** Look at every output again: an image loaded, or the window was resized
   *  and the column with it. */
  const rescan = () => {
    all = true;
    schedule();
  };

  // A change inside one cell puts only that cell back on the list; a change
  // at the notebook's own level (a cell added, removed or moved) puts them
  // all on it.
  const observer = new MutationObserver(records => {
    for (const record of records) {
      const node = (
        record.target instanceof Element ? record.target : record.target.parentElement
      )?.closest('.jp-Cell');
      const cell = notebook.widgets.find(w => w.node === node);
      if (cell instanceof CodeCell && !cell.isDisposed) dirty.add(cell);
      else all = true;
    }
    schedule();
  });
  observer.observe(notebook.node, { childList: true, subtree: true });

  /**
   * A run starting or ending changes what a cell's meta line says, and a
   * cell's first run here takes "saved output" away: look again at those
   * cells, and only them (#852).
   */
  const onRuns = () => {
    for (const cell of notebook.widgets) {
      if (!(cell instanceof CodeCell) || cell.isDisposed) continue;
      const state = runs.stateOf(cell.model);
      const ran = runs.hasRun(cell.model);
      const key = `${state?.phase ?? ''}|${ran}|${ran && !state ? (runs.lastRun(cell.model) ?? '') : ''}`;
      if (metaKeys.get(cell.model) === key) continue;
      metaKeys.set(cell.model, key);
      dirty.add(cell);
      schedule();
    }
  };
  runs.changed.connect(onRuns);

  const onClick = (e: MouseEvent) => {
    const target = (e.target as Element | null)?.closest<HTMLElement>('[data-gn-output]');
    if (!target) return;
    const cellNode = target.closest('.jp-Cell');
    const cell = notebook.widgets.find(w => w.node === cellNode);
    const index = Number(target.closest<HTMLElement>(`.${BAR}`)?.dataset.index);
    if (!cell || Number.isNaN(index)) return;
    e.preventDefault();
    e.stopPropagation();
    if (target.dataset.gnOutput === 'table') {
      if (!(cell instanceof CodeCell)) return;
      const item = cell.model.outputs.get(index);
      if (!item) return;
      const out = target.closest<HTMLElement>('.jp-OutputArea-output');
      const tableNode = out?.matches('.gm-table') ? out : out?.querySelector('.gm-table');
      const widget = tableWidgetFor(tableNode);
      onExpandOutput?.({
        kind: 'table',
        cell,
        outputIndex: index,
        output: item.toJSON(),
        widget,
        opener: target,
      });
      return;
    }
    if (target.dataset.gnOutput === 'chart') {
      if (!(cell instanceof CodeCell)) return;
      const item = cell.model.outputs.get(index);
      if (!item) return;
      onExpandOutput?.({
        kind: 'chart',
        cell,
        outputIndex: index,
        output: item.toJSON(),
        opener: target,
      });
      return;
    }
    const set = opened.get(cell.model) ?? new Set<number>();
    if (!set.delete(index)) set.add(index);
    opened.set(cell.model, set);
    scan(true);
  };
  notebook.node.addEventListener('click', onClick);
  const guard = guardCellControl(notebook.node, '[data-gn-output]');
  // The pane a wide output spans (#814): the notebook's scroll area, whose
  // client width less `PANE_GUTTER` on each side is the span jupyter.css
  // gives it, as `--gn-pane`, kept by every scan. The window resizes it,
  // and so does the sidebar opening and closing over the notebook —
  // neither of which the notebook's own DOM shows — so the scroll area is
  // watched, not only the window's resize.
  const paneEl = notebook.node.querySelector<HTMLElement>('.jp-WindowedPanel-outer');
  const setPane = () => {
    if (!paneEl) return;
    paneEl.style.setProperty('--gn-pane', `${Math.max(paneEl.clientWidth - 2 * PANE_GUTTER, 0)}px`);
  };
  const paneMoved = new ResizeObserver(rescan);
  if (paneEl) paneMoved.observe(paneEl);

  // The column an output is measured against moves with the window.
  window.addEventListener('resize', rescan);
  scan(true);

  return {
    get isDisposed() {
      return disposed;
    },
    refresh: () => scan(true),
    dispose() {
      if (disposed) return;
      disposed = true;
      observer.disconnect();
      paneMoved.disconnect();
      runs.changed.disconnect(onRuns);
      window.removeEventListener('resize', rescan);
      notebook.node.removeEventListener('click', onClick);
      guard.dispose();
    },
  };
}
