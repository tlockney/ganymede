import { Fragment, useEffect, useRef, useState } from 'react';
import {
  type CollectionSortBy,
  DEFAULT_PAGE_SIZE,
  type InspectorCapabilities,
  PAGE_SIZES,
  type RootSort,
  type SortDir,
  compactValueText,
  isSyntheticVariablePath,
  pageRangeLabel,
  valueTone,
  variableBadge,
  type DebugKernel,
} from '../lib/variables';
import {
  defaultVariablesQuery,
  expandControls,
  nodeAt,
  shownVariableNodes,
  type VariableNode,
  type VariablePageInfo,
  useVariables,
} from '../lib/useVariables';
import { fetchVariableCopyText, writeClipboard } from '../lib/variable-copy';

type Props = {
  /** The notebook's running kernel; none before the first run. */
  kernel?: DebugKernel;
  /** The kernel's state: the list is read again when it goes idle. */
  status?: string;
  onClose(): void;
  /** Opens a variable, nested container, pinned watch, or expression result in the full-window modal (#1105). */
  onExpandVariable?(node: VariableNode, capabilities: InspectorCapabilities): void;
  /** When true, renders only the panel body inside a shared inspector header. */
  embedded?: boolean;
};

function PagerControls({
  label,
  page,
  disabled,
  showPageSize,
  onPage,
}: {
  label: string;
  page: VariablePageInfo;
  disabled?: boolean;
  showPageSize?: boolean;
  onPage(start: number, pageSize?: number): void;
}) {
  const totalPages = Math.max(1, Math.ceil(page.total / page.pageSize));
  const currentPage = Math.min(totalPages - 1, Math.floor(page.start / page.pageSize));
  const hasPrev = currentPage > 0;
  const hasNext = currentPage + 1 < totalPages;
  return (
    <div className="variable-pager-inner">
      <span className="variable-pager-range">{pageRangeLabel(page)}</span>
      <div className="variable-pager-nav">
        {showPageSize && (
          <select
            className="variable-pager-size"
            aria-label={`Items per page for ${label}`}
            value={page.pageSize}
            disabled={disabled}
            onChange={e => onPage(0, Number(e.target.value))}
          >
            {PAGE_SIZES.map(size => (
              <option key={size} value={size}>
                {size}/pg
              </option>
            ))}
          </select>
        )}
        <button
          type="button"
          className="variable-pager-btn"
          aria-label={`Previous page of ${label}`}
          disabled={disabled || !hasPrev}
          onClick={() => onPage((currentPage - 1) * page.pageSize, page.pageSize)}
        >
          ‹
        </button>
        <span className="variable-pager-index">
          {currentPage + 1}/{totalPages}
        </span>
        <button
          type="button"
          className="variable-pager-btn"
          aria-label={`Next page of ${label}`}
          disabled={disabled || !hasNext}
          onClick={() => onPage((currentPage + 1) * page.pageSize, page.pageSize)}
        >
          ›
        </button>
      </div>
    </div>
  );
}

function encodeCollectionSort(sortBy: CollectionSortBy, sortDir: SortDir): string {
  return sortBy === 'natural' ? 'natural' : `${sortBy}:${sortDir}`;
}

function decodeCollectionSort(raw: string): [CollectionSortBy, SortDir] {
  if (raw === 'key:asc') return ['key', 'asc'];
  if (raw === 'key:desc') return ['key', 'desc'];
  if (raw === 'value:asc') return ['value', 'asc'];
  if (raw === 'value:desc') return ['value', 'desc'];
  return ['natural', 'asc'];
}

/**
 * The Variables view (#242, #1085, #1087): compact single-line data rows for
 * each variable the cells defined, read again after each run. Supports inline
 * 50-item paging, Focus drill-in breadcrumbs, root and collection filtering &
 * sorting, sticky function hiding, and a capability-gated read-only expression
 * bar with pinned watch expressions.
 */
export function VariablesPanel({
  kernel,
  status,
  onClose,
  onExpandVariable,
  embedded = false,
}: Props) {
  const {
    state,
    expanded,
    history,
    toggle,
    expandAll,
    collapseAll,
    expandingAll,
    setPage,
    focus,
    setRootFilter,
    setRootSort,
    setHideFunctions,
    setCollectionFilter,
    setCollectionSort,
    evaluate,
    dismissEval,
    pinExpression,
    unpinExpression,
    snapshot,
  } = useVariables(kernel, status, true);

  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const copyTimerRef = useRef<number | undefined>(undefined);
  const [exprInput, setExprInput] = useState('');
  const [historyCursor, setHistoryCursor] = useState<number | null>(null);
  const draftBeforeHistoryRef = useRef('');

  const aliveRef = useRef(true);

  useEffect(() => {
    aliveRef.current = true;
    return () => {
      aliveRef.current = false;
      if (copyTimerRef.current !== undefined) window.clearTimeout(copyTimerRef.current);
    };
  }, []);

  const showCopied = (key: string) => {
    if (!aliveRef.current) return;
    setCopiedKey(key);
    if (copyTimerRef.current !== undefined) window.clearTimeout(copyTimerRef.current);
    copyTimerRef.current = window.setTimeout(() => {
      setCopiedKey(cur => (cur === key ? null : cur));
    }, 1400);
  };

  const copyText = (text: string, key: string) => {
    const clipboard = navigator.clipboard;
    if (!clipboard?.writeText) return;
    void clipboard
      .writeText(text)
      .then(() => showCopied(key))
      .catch(() => {});
  };

  // The whole text of a row, by its evaluateName: one request per row per refresh (#1336). The
  // cache is dropped when the rows are replaced (a refresh) or the kernel changes. The kernel is
  // kept in the key although a kernel change also bumps `snapshot`: that bump runs in an effect
  // after the render, so the key must not rely on it alone;
  // a fetch that finds no bundle copies the summary and is forgotten, so the next click asks again.
  const nodeCopyRef = useRef<{
    kernel: DebugKernel | undefined;
    snapshot: number;
    byName: Map<string, Promise<string | null>>;
  }>({ kernel: undefined, snapshot: -1, byName: new Map() });

  const copyTextForNode = (node: VariableNode): Promise<string | null> => {
    const inspectName = node.evaluateName?.trim() ?? '';
    if (!kernel || !inspectName) return Promise.resolve(node.value);
    const cache = nodeCopyRef.current;
    if (cache.kernel !== kernel || cache.snapshot !== snapshot.current) {
      nodeCopyRef.current = { kernel, snapshot: snapshot.current, byName: new Map() };
    }
    const { byName } = nodeCopyRef.current;
    const cached = byName.get(inspectName);
    if (cached) return cached;
    const promise: Promise<string | null> = fetchVariableCopyText(
      kernel,
      inspectName,
      node.value,
    ).then(({ text, found }) => {
      // As in the dialog: no bundle (a kernel without rich inspection, or a failed request)
      // copies the summary, and is forgotten so the next click asks again.
      if (!found && byName.get(inspectName) === promise) byName.delete(inspectName);
      return text;
    });
    byName.set(inspectName, promise);
    return promise;
  };

  // A row's Copy puts the kernel's full text form on the clipboard, as the dialog's Copy does
  // (#1336, #1304). For a string that is cdp-kernel's text/plain (Node util.inspect: single-quoted,
  // joined with `+` when multi-line, itself cut past 10,000 characters). Two kinds of row show
  // only part of it: one with children (`Array(4)`) and a string the kernel cut at 200 characters,
  // which ends in `…` (cdp-kernel's formatString emits `"text…"`, JSON-quoted). Both fetch their
  // text by `evaluateName`; any other leaf copies `node.value` at once, with no request. A short
  // string that happens to end in `…` (e.g. "Loading…") also asks the kernel, which is harmless:
  // the text it gets back is that string. `writeClipboard`
  // keeps the write inside the click, and "Copied" shows once the write has resolved. The text is
  // dropped (nothing is written, no "Copied") when the panel unmounted, the kernel changed or
  // the rows were replaced while the fetch was out: it then belongs to a value no longer shown.
  const kernelRef = useRef(kernel);
  kernelRef.current = kernel;
  const copyRowValue = (node: VariableNode, key: string) => {
    const cut = /…["']?$/.test(node.value);
    if (!(node.variablesReference || cut) || !node.evaluateName?.trim() || !kernel) {
      copyText(node.value, key);
      return;
    }
    const clickKernel = kernel;
    const clickSnapshot = snapshot.current;
    void writeClipboard(null, () =>
      copyTextForNode(node).then(text =>
        !aliveRef.current || kernelRef.current !== clickKernel || snapshot.current !== clickSnapshot
          ? null
          : text,
      ),
    ).then(
      () => showCopied(key),
      () => {},
    );
  };

  const renderRows = (
    nodes: VariableNode[],
    depth: number,
    options: { allowFocus?: boolean; rootExtraAction?: React.ReactNode } = {},
  ): React.ReactElement[] =>
    nodes.flatMap((node): React.ReactElement[] => {
      const pathKey = node.path.join('\u0000');
      const valCopyKey = `val\u0000${pathKey}`;
      const exprCopyKey = `expr\u0000${pathKey}`;
      const open = !!node.variablesReference && expanded(node);
      const badge = variableBadge(node);
      const displayValue = compactValueText(node);
      const tone = valueTone(node);
      const isIndex = node.entryKind === 'index';
      const isMapEntry = node.entryKind === 'map-entry';
      const canFocus =
        options.allowFocus !== false &&
        node.variablesReference > 0 &&
        !isSyntheticVariablePath(node.path);
      const tooltip = node.type
        ? `${node.name}: ${node.type} = ${node.value}`
        : `${node.name} = ${node.value}`;

      const row = (
        <div
          key={pathKey}
          role="row"
          aria-level={depth + 1}
          aria-expanded={node.variablesReference ? open : undefined}
          className="variable-row"
          style={{ paddingLeft: `${6 + depth * 14}px` }}
          title={tooltip}
          onDoubleClick={() => {
            if (canFocus) void focus(node.path, node);
          }}
        >
          <span role="gridcell" className="variable-cell">
            {node.variablesReference ? (
              <button
                type="button"
                className="variable-toggle"
                aria-expanded={open}
                aria-label={`${open ? 'Collapse' : 'Expand'} ${node.name}`}
                onClick={() => void toggle(node)}
              >
                {node.loading ? '…' : open ? '▾' : '▸'}
              </button>
            ) : (
              <span className="variable-toggle" aria-hidden="true" />
            )}
            <span className={`variable-name${isIndex ? ' variable-index' : ''}`} title={node.name}>
              {node.name}
            </span>
            {isMapEntry && (
              <span className="variable-arrow" aria-hidden="true">
                →
              </span>
            )}
            <span className={`variable-value variable-tone-${tone}`} title={node.value}>
              {displayValue}
            </span>
            {badge && (
              <span className="variable-badge" title={node.type || badge}>
                {badge}
              </span>
            )}
            <span className="variable-actions">
              <button
                type="button"
                className="variable-action"
                title={copiedKey === valCopyKey ? 'Copied' : 'Copy value'}
                aria-label={`Copy value of ${node.name}`}
                onClick={e => {
                  e.stopPropagation();
                  copyRowValue(node, valCopyKey);
                }}
              >
                {copiedKey === valCopyKey ? '✓' : '⧉'}
              </button>
              {node.evaluateName && (
                <button
                  type="button"
                  className="variable-action"
                  title={
                    copiedKey === exprCopyKey
                      ? 'Copied expression'
                      : `Copy expression: ${node.evaluateName}`
                  }
                  aria-label={`Copy expression for ${node.name}`}
                  onClick={e => {
                    e.stopPropagation();
                    copyText(node.evaluateName!, exprCopyKey);
                  }}
                >
                  {copiedKey === exprCopyKey ? '✓' : '</>'}
                </button>
              )}
              {canFocus && (
                <button
                  type="button"
                  className="variable-action"
                  title={`Focus ${node.name}`}
                  aria-label={`Focus ${node.name}`}
                  onClick={e => {
                    e.stopPropagation();
                    void focus(node.path, node);
                  }}
                >
                  ⌖
                </button>
              )}
              {onExpandVariable && state.kind === 'ready' && (
                <button
                  type="button"
                  className="variable-action"
                  title={`Open ${node.name} in modal`}
                  aria-label={`Open ${node.name} in modal`}
                  onClick={e => {
                    e.stopPropagation();
                    onExpandVariable(node, state.capabilities);
                  }}
                >
                  ⤢
                </button>
              )}
              {depth === 0 ? options.rootExtraAction : null}
            </span>
          </span>
        </div>
      );

      if (!open || !node.children) return [row];
      const out: React.ReactElement[] = [
        row,
        ...renderRows(node.children, depth + 1, { allowFocus: options.allowFocus }),
      ];
      if (node.page && node.page.total > node.page.pageSize) {
        out.push(
          <div
            key={`pager\u0000${pathKey}`}
            className="variable-pager"
            style={{ paddingLeft: `${20 + (depth + 1) * 14}px` }}
          >
            <PagerControls
              label={node.name}
              page={node.page}
              disabled={node.loading}
              onPage={(start, size) => void setPage(node, start, size)}
            />
          </div>,
        );
      }
      return out;
    });

  const focused =
    state.kind === 'ready' && state.focusPath.length > 0
      ? nodeAt(state.variables, state.focusPath)
      : undefined;

  const query =
    state.kind === 'ready' ? (state.query ?? defaultVariablesQuery()) : defaultVariablesQuery();
  const pinned = state.kind === 'ready' ? (state.pinned ?? []) : [];
  const evalState = state.kind === 'ready' ? (state.evalState ?? null) : null;

  let hiddenFunctionCount = 0;
  let visibleList: VariableNode[] = [];
  let fallbackMode: 'filter' | 'sort' | 'both' | null = null;
  let canExpandAll = false;
  let canCollapseAll = false;

  if (state.kind === 'ready') {
    // The same rows `pageVariables` posts to the apps (#1195).
    const shown = shownVariableNodes({ ...state, query });
    visibleList = shown.nodes;
    hiddenFunctionCount = shown.hiddenFunctionCount ?? 0;
    if (shown.collectionClientFallback) {
      const clientFilter = !state.capabilities.filter && query.collectionFilter.trim().length > 0;
      const clientSort = !state.capabilities.sort && query.collectionSortBy !== 'natural';
      fallbackMode = clientFilter && clientSort ? 'both' : clientFilter ? 'filter' : 'sort';
    }
    ({ canExpandAll, canCollapseAll } = expandControls(state, expanded, expandingAll, visibleList));
  }

  const showFocusPager =
    !!focused?.page &&
    (focused.page.total > PAGE_SIZES[0] ||
      focused.page.pageSize !== DEFAULT_PAGE_SIZE ||
      (focused.page.unfilteredTotal !== undefined && focused.page.unfilteredTotal > PAGE_SIZES[0]));

  const onEvalSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    const trimmed = exprInput.trim();
    if (!trimmed) return;
    setHistoryCursor(null);
    draftBeforeHistoryRef.current = '';
    void evaluate(trimmed);
  };

  const onEvalKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      if (evalState) dismissEval();
      else setExprInput('');
      setHistoryCursor(null);
      return;
    }
    if (e.key === 'ArrowUp' && history.length > 0) {
      e.preventDefault();
      if (historyCursor === null) {
        draftBeforeHistoryRef.current = exprInput;
        const idx = history.length - 1;
        setHistoryCursor(idx);
        setExprInput(history[idx]!);
      } else if (historyCursor > 0) {
        const idx = historyCursor - 1;
        setHistoryCursor(idx);
        setExprInput(history[idx]!);
      }
      return;
    }
    if (e.key === 'ArrowDown' && historyCursor !== null) {
      e.preventDefault();
      if (historyCursor < history.length - 1) {
        const idx = historyCursor + 1;
        setHistoryCursor(idx);
        setExprInput(history[idx]!);
      } else {
        setHistoryCursor(null);
        setExprInput(draftBeforeHistoryRef.current);
      }
    }
  };

  let body: React.ReactNode;
  switch (state.kind) {
    case 'no-kernel':
      body = <p className="inspector-empty">Run a cell to see its variables.</p>;
      break;
    case 'unsupported':
      body = <p className="inspector-empty">This kernel can’t list variables.</p>;
      break;
    case 'loading':
      body = <p className="inspector-empty">Reading variables…</p>;
      break;
    case 'error':
      body = (
        <p className="inspector-empty" role="alert">
          Couldn’t read the variables: {state.message}
        </p>
      );
      break;
    case 'ready': {
      let mainTree: React.ReactNode;
      if (focused?.loading && !visibleList.length) {
        mainTree = <p className="inspector-empty">Reading {focused.name}…</p>;
      } else if (visibleList.length) {
        mainTree = (
          <div className="variables-tree" role="treegrid" aria-label="Variables">
            {renderRows(visibleList, 0)}
          </div>
        );
      } else if (focused && query.collectionFilter.trim()) {
        mainTree = (
          <p className="inspector-empty">
            No matches for “{query.collectionFilter.trim()}” in {focused.name}.
          </p>
        );
      } else if (!focused && query.rootFilter.trim()) {
        mainTree = (
          <p className="inspector-empty">No variables matching “{query.rootFilter.trim()}”.</p>
        );
      } else if (!focused && state.variables.length > 0 && hiddenFunctionCount > 0) {
        mainTree = (
          <div className="inspector-empty">
            <p>
              {hiddenFunctionCount === 1
                ? '1 function hidden.'
                : `${hiddenFunctionCount} functions hidden.`}
            </p>
            <button
              type="button"
              className="inspector-link-btn"
              onClick={() => setHideFunctions(false)}
            >
              Show functions
            </button>
          </div>
        );
      } else {
        mainTree = (
          <p className="inspector-empty">
            {focused ? `No entries in ${focused.name}.` : 'No variables yet.'}
          </p>
        );
      }

      body = (
        <>
          {pinned.length > 0 && (
            <section className="inspector-pinned" aria-label="Pinned expressions">
              <div className="inspector-section-label">
                <span>Pinned</span>
                <span className="inspector-section-count">{pinned.length}</span>
              </div>
              <div className="variables-tree" role="treegrid" aria-label="Pinned variables">
                {pinned.map(entry => {
                  const unpinBtn = (
                    <button
                      type="button"
                      className="variable-action"
                      title={`Unpin ${entry.expression}`}
                      aria-label={`Unpin ${entry.expression}`}
                      onClick={e => {
                        e.stopPropagation();
                        unpinExpression(entry.id);
                      }}
                    >
                      ×
                    </button>
                  );
                  if (entry.node) {
                    return (
                      <Fragment key={entry.id}>
                        {renderRows([entry.node], 0, {
                          allowFocus: false,
                          rootExtraAction: unpinBtn,
                        })}
                      </Fragment>
                    );
                  }
                  if (entry.error) {
                    return (
                      <div key={entry.id} className="inspector-pinned-error" role="alert">
                        <div className="inspector-pinned-error-head">
                          <span className="inspector-pinned-expr">{entry.expression}</span>
                          {unpinBtn}
                        </div>
                        <div className="inspector-eval-error-msg">{entry.error}</div>
                        {entry.hint && <div className="inspector-eval-hint">{entry.hint}</div>}
                      </div>
                    );
                  }
                  return (
                    <div key={entry.id} className="variable-row" role="row" aria-level={1}>
                      <span role="gridcell" className="variable-cell">
                        <span className="variable-toggle" aria-hidden="true">
                          …
                        </span>
                        <span className="variable-name">{entry.expression}</span>
                        <span className="variable-value variable-tone-null">Evaluating…</span>
                        <span className="variable-actions">{unpinBtn}</span>
                      </span>
                    </div>
                  );
                })}
              </div>
            </section>
          )}
          {mainTree}
        </>
      );
      break;
    }
  }

  const showFunctions = !query.hideFunctions;
  const fnToggleHelp = query.hideFunctions
    ? hiddenFunctionCount > 0
      ? `Show functions (${hiddenFunctionCount} hidden)`
      : 'Show functions'
    : 'Hide functions';
  const fnToggleAriaLabel =
    query.hideFunctions && hiddenFunctionCount > 0
      ? `Show functions (${hiddenFunctionCount} hidden)`
      : 'Show functions';

  const alreadyPinned =
    !!evalState && pinned.some(p => p.expression === evalState.expression.trim());

  const content = (
    <>
      {focused && (
        <nav className="inspector-breadcrumbs" aria-label="Focused variable path">
          <button type="button" className="inspector-crumb" onClick={() => void focus([])}>
            Globals
          </button>
          {focused.path.map((segment, index) => {
            const subPath = focused.path.slice(0, index + 1);
            const isLast = index === focused.path.length - 1;
            const ancestor =
              state.kind === 'ready' && !isLast ? nodeAt(state.variables, subPath) : undefined;
            return (
              <span key={subPath.join('\u0000')} className="inspector-crumb-item">
                <span className="inspector-crumb-sep" aria-hidden="true">
                  ›
                </span>
                {isLast ? (
                  <span className="inspector-crumb-current" aria-current="location">
                    {segment}
                  </span>
                ) : (
                  <button
                    type="button"
                    className="inspector-crumb"
                    onClick={() => void focus(subPath, ancestor)}
                  >
                    {segment}
                  </button>
                )}
              </span>
            );
          })}
          {onExpandVariable && state.kind === 'ready' && (
            <button
              type="button"
              className="inspector-crumb-expand"
              title={`Open ${focused.name} in modal`}
              aria-label={`Open ${focused.name} in modal`}
              onClick={() => onExpandVariable(focused, state.capabilities)}
            >
              ⤢
            </button>
          )}
        </nav>
      )}
      {state.kind === 'ready' && (
        <div className="inspector-controls">
          <input
            type="search"
            className="inspector-filter-input"
            placeholder={focused ? `Filter ${focused.name}…` : 'Filter variables…'}
            aria-label={focused ? `Filter ${focused.name}` : 'Filter variables'}
            value={focused ? query.collectionFilter : query.rootFilter}
            onChange={e =>
              focused ? setCollectionFilter(e.target.value) : setRootFilter(e.target.value)
            }
          />
          {focused ? (
            <select
              className="inspector-sort-select"
              aria-label={`Sort ${focused.name}`}
              value={encodeCollectionSort(query.collectionSortBy, query.collectionSortDir)}
              onChange={e => {
                const [by, dir] = decodeCollectionSort(e.target.value);
                setCollectionSort(by, dir);
              }}
            >
              <option value="natural">Natural</option>
              <option value="key:asc">Key A–Z</option>
              <option value="key:desc">Key Z–A</option>
              <option value="value:asc">Value ↑</option>
              <option value="value:desc">Value ↓</option>
            </select>
          ) : (
            <>
              <select
                className="inspector-sort-select"
                aria-label="Sort variables"
                value={query.rootSort}
                onChange={e => setRootSort(e.target.value as RootSort)}
              >
                <option value="name-asc">Name A–Z</option>
                <option value="name-desc">Name Z–A</option>
                <option value="type">Type</option>
                <option value="size">Size</option>
              </select>
              <button
                type="button"
                className={`inspector-fn-toggle${showFunctions ? ' is-active' : ''}`}
                aria-pressed={showFunctions}
                aria-label={fnToggleAriaLabel}
                title={fnToggleHelp}
                onClick={() => setHideFunctions(!query.hideFunctions)}
              >
                ƒ
              </button>
            </>
          )}
          <button
            type="button"
            className="inspector-tree-toggle"
            aria-label="Expand all variables"
            title="Expand all (3 levels, up to 100 containers per press)"
            disabled={!canExpandAll}
            onClick={() => void expandAll()}
          >
            ⊞
          </button>
          <button
            type="button"
            className="inspector-tree-toggle"
            aria-label="Collapse all variables"
            title="Collapse all"
            disabled={!canCollapseAll}
            onClick={() => collapseAll()}
          >
            ⊟
          </button>
        </div>
      )}
      {fallbackMode && focused?.page && (
        <div className="inspector-fallback-note" role="status">
          {fallbackMode === 'both'
            ? 'Filtering and sorting'
            : fallbackMode === 'filter'
              ? 'Filtering'
              : 'Sorting'}{' '}
          current page only ({focused.page.count} of {focused.page.total.toLocaleString('en-US')})
        </div>
      )}
      <div className="inspector-body">{body}</div>
      {showFocusPager && focused?.page && (
        <footer className="inspector-footer-pager">
          <PagerControls
            label={focused.name}
            page={focused.page}
            disabled={focused.loading}
            showPageSize
            onPage={(start, size) => void setPage(focused, start, size)}
          />
        </footer>
      )}
      {state.kind === 'ready' &&
        (state.capabilities.pureEvaluate ? (
          <section className="inspector-eval" aria-label="Read-only expression inspector">
            {evalState && (
              <div className="inspector-eval-drawer">
                <div className="inspector-eval-drawer-head">
                  <span className="inspector-eval-drawer-title">
                    {evalState.kind === 'loading'
                      ? 'Evaluating…'
                      : evalState.kind === 'error'
                        ? evalState.sideEffect
                          ? 'Read-only blocked'
                          : 'Error'
                        : 'Result'}
                  </span>
                  <div className="inspector-eval-drawer-actions">
                    {evalState.kind === 'result' && onExpandVariable && (
                      <button
                        type="button"
                        className="inspector-eval-btn"
                        aria-label={`Open ${evalState.expression} in modal`}
                        title="Open in modal"
                        onClick={() => onExpandVariable(evalState.node, state.capabilities)}
                      >
                        ⤢
                      </button>
                    )}
                    {evalState.kind === 'result' && (
                      <button
                        type="button"
                        className="inspector-eval-btn"
                        disabled={alreadyPinned}
                        aria-label={`Pin ${evalState.expression}`}
                        onClick={() => void pinExpression(evalState.expression)}
                      >
                        {alreadyPinned ? 'Pinned' : 'Pin'}
                      </button>
                    )}
                    <button
                      type="button"
                      className="inspector-eval-btn"
                      aria-label="Dismiss result"
                      title="Dismiss (Esc)"
                      onClick={dismissEval}
                    >
                      ×
                    </button>
                  </div>
                </div>
                {evalState.kind === 'loading' && (
                  <p className="inspector-eval-status">Evaluating {evalState.expression}…</p>
                )}
                {evalState.kind === 'result' && (
                  <div className="variables-tree" role="treegrid" aria-label="Expression result">
                    {renderRows([evalState.node], 0, { allowFocus: false })}
                  </div>
                )}
                {evalState.kind === 'error' && (
                  <div className="inspector-eval-error" role="alert">
                    <div className="inspector-eval-error-msg">{evalState.message}</div>
                    {evalState.hint && <div className="inspector-eval-hint">{evalState.hint}</div>}
                  </div>
                )}
              </div>
            )}
            <form className="inspector-eval-form" onSubmit={onEvalSubmit}>
              <span className="inspector-eval-prompt" aria-hidden="true">
                ❯
              </span>
              <input
                type="text"
                className="inspector-eval-input"
                placeholder="Inspect expression (read-only)…"
                aria-label="Read-only expression"
                value={exprInput}
                onChange={e => {
                  setExprInput(e.target.value);
                  setHistoryCursor(null);
                }}
                onKeyDown={onEvalKeyDown}
              />
              <button
                type="submit"
                className="inspector-eval-run"
                disabled={!exprInput.trim() || evalState?.kind === 'loading'}
              >
                Run
              </button>
            </form>
          </section>
        ) : (
          <div className="inspector-eval-unsupported">
            Read-only expression bar is unavailable for this kernel.
          </div>
        ))}
    </>
  );

  if (embedded) return content;

  return (
    <aside className="inspector" aria-label="Variables">
      <header className="inspector-header">
        <h2>Variables</h2>
        <button className="icon-button" title="Close Variables" onClick={onClose}>
          ×
        </button>
      </header>
      {content}
    </aside>
  );
}
