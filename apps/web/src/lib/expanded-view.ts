/**
 * Shared target descriptors and builders (#822) for opening a cell's source
 * or a table output inside `ExpandedView`.
 */
import type * as nbformat from '@jupyterlab/nbformat';
import type { CodeEditor } from '@jupyterlab/codeeditor';
import type { IRenderMimeRegistry } from '@jupyterlab/rendermime';
import {
  type KernelSource,
  type RenderedTable,
  TABLE_MIME,
  type TableResource,
  type TableViewState,
} from './table-output';
import { parseSpec, VEGA_LITE_MIMES, VEGA_MIMES } from './vega-output';

export type ExpandedSourceTarget = {
  kind: 'source';
  /** Leading label shown in the dialog header (e.g. `In [3]` or `Source`). */
  title: string;
  mimeType?: string;
  readOnly?: boolean;
  source: string;
  /** Shared Yjs text model backing a notebook cell so edits stay in sync. */
  sharedModel?: CodeEditor.Model.IOptions['sharedModel'];
};

export type ExpandedTableTarget =
  | {
      kind: 'table';
      title: string;
      format: 'dataresource';
      resource: TableResource;
      trusted: boolean;
      kernel?: KernelSource;
      initialViewState?: TableViewState;
      onViewStateChange?: (state: TableViewState) => void;
    }
  | {
      kind: 'table';
      title: string;
      format: 'html';
      html: string;
      trusted: boolean;
      rendermime: IRenderMimeRegistry;
    };

export type ExpandedChartTarget = {
  kind: 'chart';
  /** `Chart`, or `Chart · <the spec's title>`. */
  title: string;
  /** The Vega or Vega-Lite MIME type the chart is drawn from. */
  mimeType: string;
  /** The output's whole bundle, so the kernel's `image/svg+xml` fallback stays. */
  data: nbformat.IMimeBundle;
  trusted: boolean;
  rendermime: IRenderMimeRegistry;
};

export type ExpandedTarget = ExpandedSourceTarget | ExpandedTableTarget | ExpandedChartTarget;

/** The Vega and Vega-Lite MIME types, in the order the renderer ranks them. */
const CHART_MIMES = [...VEGA_LITE_MIMES, ...VEGA_MIMES];

/** The first Vega or Vega-Lite MIME type a bundle has, or undefined. */
export function chartMimeOf(data: nbformat.IMimeBundle | undefined): string | undefined {
  return data ? CHART_MIMES.find(mime => data[mime] !== undefined) : undefined;
}

/**
 * The Vega or Vega-Lite MIME type the renderer draws a bundle from, or
 * undefined when it draws something else. The table and Vega renderers share
 * a rank and the table is registered first, so a bundle with both a
 * dataresource table and a spec draws the table: no chart to expand.
 */
export function drawnChartMime(
  data: nbformat.IMimeBundle | undefined,
  rendermime: IRenderMimeRegistry,
  trusted: boolean,
): string | undefined {
  if (!data || chartMimeOf(data) === undefined) return undefined;
  const preferred = rendermime.preferredMimeType(data as never, trusted ? 'any' : 'ensure');
  return preferred && CHART_MIMES.includes(preferred) ? preferred : undefined;
}

/**
 * A spec's title: `title` as a string, a list of lines (joined with a space),
 * or `title.text` as either; trimmed, empty ignored.
 */
function specTitle(value: unknown): string | undefined {
  let spec: Record<string, unknown>;
  try {
    spec = parseSpec(value);
  } catch {
    return undefined; // the renderer says why the spec can't be drawn
  }
  const title = spec.title;
  const text =
    title && typeof title === 'object' && !Array.isArray(title)
      ? (title as { text?: unknown }).text
      : title;
  const joined = Array.isArray(text)
    ? text.every(line => typeof line === 'string')
      ? text
          .map(line => line.trim())
          .filter(Boolean)
          .join(' ')
      : undefined
    : text;
  return typeof joined === 'string' && joined.trim() ? joined.trim() : undefined;
}

/** Builds an `ExpandedChartTarget` from a notebook output with a Vega or Vega-Lite spec. */
export function chartTargetFromOutput({
  output,
  trusted,
  rendermime,
}: {
  output: nbformat.IOutput;
  trusted: boolean;
  rendermime: IRenderMimeRegistry;
}): ExpandedChartTarget | undefined {
  const data = (output as nbformat.IDisplayData | undefined)?.data;
  const mimeType = drawnChartMime(data, rendermime, trusted);
  if (!data || !mimeType) return undefined;
  const heading = specTitle(data[mimeType]);
  return {
    kind: 'chart',
    title: heading ? `Chart · ${heading}` : 'Chart',
    mimeType,
    data,
    trusted,
    rendermime,
  };
}

/** Builds an `ExpandedTableTarget` from a `TableResource` and optional live `RenderedTable` widget. */
export function dataTableTarget({
  resource,
  widget,
  trusted,
  kernel,
  onViewStateChange,
}: {
  resource: TableResource;
  widget?: RenderedTable;
  trusted?: boolean;
  kernel?: KernelSource;
  onViewStateChange?: (state: TableViewState) => void;
}): ExpandedTableTarget {
  const shown = Array.isArray(resource.data) ? resource.data.length : 0;
  const rows = resource.ganymede?.rows;
  const total = widget?.total ?? (typeof rows === 'number' && rows > shown ? rows : shown);
  const heading =
    widget?.tableTitle ??
    (typeof resource.ganymede?.title === 'string' && resource.ganymede.title.trim()
      ? resource.ganymede.title.trim()
      : undefined);
  const rowText = `${total.toLocaleString('en-US')} ${total === 1 ? 'row' : 'rows'}`;
  const title = heading
    ? total > 0
      ? `${heading} · ${rowText}`
      : heading
    : total > 0
      ? `Table, ${rowText}`
      : 'Table';
  return {
    kind: 'table',
    title,
    format: 'dataresource',
    resource: widget?.resource ?? resource,
    trusted: widget?.trusted ?? Boolean(trusted),
    kernel: widget?.kernel ?? kernel,
    initialViewState: widget?.viewState,
    onViewStateChange:
      onViewStateChange ??
      (widget
        ? state => {
            if (!widget.isDisposed) widget.restoreViewState(state);
          }
        : undefined),
  };
}

/** Builds an `ExpandedTableTarget` from a notebook output (`DataResource` or HTML `<table>`). */
export function tableTargetFromOutput({
  output,
  widget,
  trusted,
  rendermime,
  kernel,
}: {
  output: nbformat.IOutput;
  widget?: RenderedTable;
  trusted: boolean;
  rendermime: IRenderMimeRegistry;
  kernel?: KernelSource;
}): ExpandedTableTarget | undefined {
  const data = (output as nbformat.IDisplayData | undefined)?.data;
  if (widget || data?.[TABLE_MIME] !== undefined) {
    const resource = widget?.resource ?? ((data?.[TABLE_MIME] ?? {}) as TableResource);
    return dataTableTarget({ resource, widget, trusted, kernel });
  }
  const rawHtml = data?.['text/html'];
  const html = Array.isArray(rawHtml) ? rawHtml.join('') : rawHtml;
  if (typeof html === 'string') {
    return {
      kind: 'table',
      title: 'Table',
      format: 'html',
      html,
      trusted,
      rendermime,
    };
  }
  return undefined;
}
