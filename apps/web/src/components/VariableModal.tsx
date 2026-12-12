import { Fragment, useEffect, useId, useLayoutEffect, useRef, useState } from 'react';
import { useModalFocus } from '../lib/modal-focus';
import type { KernelSource } from '../lib/table-output';
import type { VariableNode, VariablePageInfo } from '../lib/useVariables';
import { type ModalLevelState, useVariableModal } from '../lib/useVariableModal';
import { VariableRawText } from './VariableRawText';
import {
  type CollectionSortBy,
  type DebugKernel,
  type InspectorCapabilities,
  MODAL_PAGE_SIZES,
  type SortDir,
  type Variable,
  type VariableModalView,
  compactValueText,
  isTabularVariable,
  pageRangeLabel,
  valueTone,
  variableBadge,
} from '../lib/variables';

type Props = {
  kernel: DebugKernel | undefined;
  /** Live kernel connection for `RenderedTable` paging when inspecting a DataResource table. */
  tableKernel?: KernelSource;
  capabilities: InspectorCapabilities;
  variable: Variable;
  rootPath: readonly string[];
  trusted: boolean;
  onClose(): void;
};

let sanitizerPromise: Promise<{ sanitizeAndHarden(dirty: string): string }> | null = null;
function loadSanitizer() {
  if (!sanitizerPromise) {
    sanitizerPromise = Promise.all([
      import('@jupyterlab/apputils'),
      import('@jupyterlab/rendermime'),
    ])
      .then(([{ Sanitizer }, { hardenAnchorLinks }]) => {
        const sanitizer = new Sanitizer();
        return {
          sanitizeAndHarden(dirty: string) {
            const clean = sanitizer.sanitize(dirty);
            const div = document.createElement('div');
            div.innerHTML = clean;
            hardenAnchorLinks(div);
            return div.innerHTML;
          },
        };
      })
      .catch(err => {
        sanitizerPromise = null;
        throw err;
      });
  }
  return sanitizerPromise;
}

/**
 * Writes text to the clipboard from a click (#1196, #1304). The write starts inside the click:
 * browsers (WebKit, Firefox) refuse one that waits on the kernel first. Text that is `ready`
 * is written at once; otherwise the write is handed a promise of the text (`ClipboardItem`),
 * which keeps the gesture, or waits for it where `ClipboardItem` is missing. Rejects when the
 * write is refused or the text went stale (`pending` resolved null).
 */
function writeClipboard(
  ready: string | null,
  pending: () => Promise<string | null>,
): Promise<void> {
  const clip = typeof navigator !== 'undefined' ? navigator.clipboard : undefined;
  const writeText = (text: string): Promise<void> =>
    clip?.writeText ? clip.writeText(text) : Promise.reject(new Error('no clipboard'));
  try {
    if (ready !== null) return writeText(ready);
    const promised = pending();
    if (clip?.write && typeof ClipboardItem !== 'undefined') {
      try {
        const blob = promised.then(text =>
          text === null
            ? Promise.reject(new Error('stale'))
            : new Blob([text], { type: 'text/plain' }),
        );
        return clip.write([new ClipboardItem({ 'text/plain': blob })]);
      } catch {
        // A browser whose ClipboardItem takes no promise: wait for the text instead.
      }
    }
    return promised.then(text =>
      text === null ? Promise.reject(new Error('stale')) : writeText(text),
    );
  } catch (e) {
    return Promise.reject(e);
  }
}

function keyColumnHeading(v: Variable): string {
  if (v.collectionKind === 'map') return 'Key';
  if (
    v.collectionKind === 'array' ||
    v.collectionKind === 'typedarray' ||
    v.collectionKind === 'set'
  ) {
    return 'Index';
  }
  return 'Name';
}

/** The 1-based range a breadcrumb returns to, when that level was past its first page (#1135). */
function crumbRangeLabel(state: ModalLevelState | undefined): string | null {
  if (!state || state.start <= 0 || state.end <= state.start) return null;
  return `${(state.start + 1).toLocaleString('en-US')}–${state.end.toLocaleString('en-US')}`;
}

function encodeSort(by: CollectionSortBy, dir: SortDir): string {
  return by === 'natural' ? 'natural' : `${by}:${dir}`;
}

function decodeSort(value: string): [CollectionSortBy, SortDir] {
  if (value === 'key:asc') return ['key', 'asc'];
  if (value === 'key:desc') return ['key', 'desc'];
  if (value === 'value:asc') return ['value', 'asc'];
  if (value === 'value:desc') return ['value', 'desc'];
  return ['natural', 'asc'];
}

function TreeInlinePager({
  node,
  page,
  onPage,
}: {
  node: VariableNode;
  page: VariablePageInfo;
  onPage(node: VariableNode, start: number): void;
}) {
  const depth = node.path.length;
  const pageNum = Math.floor(page.start / page.pageSize) + 1;
  const hasMore = page.start + page.count < page.total || Boolean(page.truncated);
  const totalPages = page.truncated ? null : Math.max(1, Math.ceil(page.total / page.pageSize));
  return (
    <div
      className="variable-pager"
      role="row"
      aria-level={depth + 1}
      style={{ paddingLeft: `${8 + depth * 14}px` }}
    >
      <div className="variable-pager-inner" role="gridcell">
        <span className="variable-pager-range">{pageRangeLabel(page)}</span>
        <span className="variable-pager-nav">
          <button
            type="button"
            className="variable-pager-btn"
            disabled={page.start <= 0 || node.loading}
            aria-label={`Previous page of ${node.name}`}
            onClick={() => onPage(node, Math.max(0, page.start - page.pageSize))}
          >
            ‹
          </button>
          <span className="variable-pager-index">
            {totalPages !== null ? `${pageNum}/${totalPages}` : `${pageNum}`}
          </span>
          <button
            type="button"
            className="variable-pager-btn"
            disabled={!hasMore || node.loading}
            aria-label={`Next page of ${node.name}`}
            onClick={() => onPage(node, page.start + page.pageSize)}
          >
            ›
          </button>
        </span>
      </div>
    </div>
  );
}

function ModalTreeBranch({
  nodes,
  expanded,
  onToggle,
  onPage,
  onDrillIn,
  onCopy,
  copiedKey,
}: {
  nodes: VariableNode[];
  expanded(node: VariableNode): boolean;
  onToggle(node: VariableNode): void;
  onPage(node: VariableNode, start: number): void;
  onDrillIn(node: Variable): void;
  onCopy(node: VariableNode): void;
  copiedKey: string | null;
}) {
  return (
    <>
      {nodes.map(node => {
        const isOpen = expanded(node);
        const expandable = node.variablesReference > 0;
        const depth = Math.max(0, node.path.length - 1);
        const badge = variableBadge(node);
        const displayVal = compactValueText(node);
        const tone = valueTone(node);
        const showPager =
          isOpen &&
          node.page &&
          (node.page.start + node.page.count < node.page.total ||
            node.page.start > 0 ||
            Boolean(node.page.truncated));
        return (
          <Fragment key={node.path.join('\u0000')}>
            <div
              className="variable-row"
              role="row"
              data-path={node.path.join('\u0000')}
              aria-level={depth + 1}
              aria-expanded={expandable ? isOpen : undefined}
              style={{ paddingLeft: `${8 + depth * 14}px` }}
              onDoubleClick={() => {
                if (expandable) onDrillIn(node);
              }}
            >
              <span className="variable-cell" role="gridcell">
                {expandable ? (
                  <button
                    type="button"
                    className="variable-toggle"
                    aria-label={isOpen ? `Collapse ${node.name}` : `Expand ${node.name}`}
                    onClick={e => {
                      e.stopPropagation();
                      onToggle(node);
                    }}
                    onDoubleClick={e => e.stopPropagation()}
                  >
                    {node.loading ? '…' : isOpen ? '▾' : '▸'}
                  </button>
                ) : (
                  <span className="variable-toggle-spacer" aria-hidden="true" />
                )}
                <span
                  className={`variable-name${node.entryKind === 'index' ? ' is-index' : ''}`}
                  title={node.name}
                >
                  {node.name}
                </span>
                {node.entryKind === 'map-entry' && (
                  <span className="variable-arrow" aria-hidden="true">
                    →
                  </span>
                )}
                {displayVal && (
                  <span className={`variable-value variable-tone-${tone}`} title={node.value}>
                    {displayVal}
                  </span>
                )}
                {badge && (
                  <span className="variable-badge" title={node.type || undefined}>
                    {badge}
                  </span>
                )}
                <span className="variable-actions" onDoubleClick={e => e.stopPropagation()}>
                  <button
                    type="button"
                    className="variable-action"
                    aria-label={`Copy value of ${node.name}`}
                    title="Copy value"
                    onClick={e => {
                      e.stopPropagation();
                      onCopy(node);
                    }}
                  >
                    {copiedKey === node.path.join('\u0000') ? 'Copied' : 'Copy'}
                  </button>
                  {expandable && (
                    <button
                      type="button"
                      className="variable-action"
                      aria-label={`Drill into ${node.name}`}
                      title={`Drill into ${node.name}`}
                      onClick={e => {
                        e.stopPropagation();
                        onDrillIn(node);
                      }}
                    >
                      Drill in
                    </button>
                  )}
                </span>
              </span>
            </div>
            {isOpen && node.children && node.children.length > 0 && (
              <ModalTreeBranch
                nodes={node.children}
                expanded={expanded}
                onToggle={onToggle}
                onPage={onPage}
                onDrillIn={onDrillIn}
                onCopy={onCopy}
                copiedKey={copiedKey}
              />
            )}
            {showPager && node.page && (
              <TreeInlinePager node={node} page={node.page} onPage={onPage} />
            )}
          </Fragment>
        );
      })}
    </>
  );
}

/**
 * Full-window modal viewer (#1105) for inspecting any variable, nested container,
 * pinned watch, or expression result with adaptive Table, Tree, and Raw views,
 * wider paging (100 default; 50/100/250), filtering, sorting, and drill-in breadcrumbs.
 */
export function VariableModal({
  kernel,
  tableKernel,
  capabilities,
  variable,
  rootPath,
  trusted,
  onClose,
}: Props) {
  const titleId = useId();
  const rootRef = useRef<HTMLDivElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);
  const richTableHostRef = useRef<HTMLDivElement>(null);
  const richHtmlHostRef = useRef<HTMLDivElement>(null);
  // The Table or Tree list that scrolls; its offset is saved on drill-in (#1135).
  const scrollRef = useRef<HTMLDivElement>(null);

  const [wrapRaw, setWrapRaw] = useState(true);
  const [rawMode, setRawMode] = useState<'rendered' | 'text'>('rendered');
  const [copied, setCopied] = useState(false);
  const copiedTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const rowCopiedTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const aliveRef = useRef(true);

  const modal = useVariableModal({
    kernel,
    capabilities,
    initialVariable: variable,
    rootPath,
  });

  const {
    trail,
    active,
    view,
    setView,
    availability,
    filter,
    setFilter,
    sortBy,
    sortDir,
    setSort,
    cycleColumnSort,
    pageSize,
    items,
    page,
    loading,
    refreshing,
    error,
    notice,
    clientFallbackMode,
    richStatus,
    richContent,
    readyCopyText,
    copyTextForActive,
    copyTextForNode,
    expanded,
    drillInto: drillIntoAt,
    jumpToBreadcrumb,
    levelStates,
    pendingScroll,
    consumePendingScroll,
    goToPage,
    toggleTreeNode,
    setTreeNodePage,
    refresh,
  } = modal;

  const drillInto = (child: Variable) => drillIntoAt(child, scrollRef.current?.scrollTop ?? 0);

  // Back at a level via its breadcrumb: put the list where it was once the page renders.
  useLayoutEffect(() => {
    if (pendingScroll === null || loading) return;
    const list = scrollRef.current;
    if (list && items.length > 0) {
      if (pendingScroll.anchor !== null) {
        const row = Array.from(list.querySelectorAll<HTMLElement>('[data-path]')).find(
          el => el.dataset.path === pendingScroll.anchor,
        );
        row?.scrollIntoView?.({ block: 'center' });
      } else {
        list.scrollTop = pendingScroll.top;
      }
    }
    consumePendingScroll();
  }, [pendingScroll, loading, items, consumePendingScroll]);

  useEffect(() => {
    aliveRef.current = true;
    return () => {
      aliveRef.current = false;
      if (copiedTimerRef.current !== null) clearTimeout(copiedTimerRef.current);
      if (rowCopiedTimerRef.current !== null) clearTimeout(rowCopiedTimerRef.current);
    };
  }, []);

  // Reset raw mode to rendered whenever switching active target.
  useEffect(() => {
    setRawMode('rendered');
  }, [active]);

  useModalFocus(rootRef, () => closeRef.current);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || e.isComposing || e.keyCode === 229) return;
      if (document.querySelector('.sheet-backdrop, .popup-menu-backdrop')) return;
      e.preventDefault();
      e.stopPropagation();
      onClose();
    };
    window.addEventListener('keydown', onKeyDown, true);
    return () => window.removeEventListener('keydown', onKeyDown, true);
  }, [onClose]);

  const showingRichTable = view === 'table' && Boolean(richContent.tableResource);
  const hasRenderedRich = Boolean(richContent.html || richContent.imageSrc);
  const tableKernelRef = useRef(tableKernel);
  tableKernelRef.current = tableKernel;

  // Mount `RenderedTable` lazily in layout phase so Lumino detaches synchronously before React removes `host`.
  useLayoutEffect(() => {
    if (!showingRichTable || !richContent.tableResource) return;
    const host = richTableHostRef.current;
    if (!host) return;
    const resource = richContent.tableResource;
    let cancelled = false;
    let mountedWidget: { isAttached: boolean; dispose(): void } | null = null;
    host.textContent = '';

    void Promise.all([
      import('../lib/table-output'),
      import('@lumino/widgets'),
      import('@jupyterlab/rendermime'),
    ])
      .then(([{ RenderedTable, TABLE_MIME }, { Widget }, { MimeModel }]) => {
        if (cancelled || !host.isConnected) return;
        const widget = new RenderedTable(TABLE_MIME, () => tableKernelRef.current?.());
        mountedWidget = widget;
        void widget.renderModel(
          new MimeModel({
            trusted,
            data: { [TABLE_MIME]: resource as never },
            metadata: {},
          }),
        );
        Widget.attach(widget, host);
      })
      .catch(() => {});

    return () => {
      cancelled = true;
      if (mountedWidget) {
        if (mountedWidget.isAttached && host.isConnected) {
          mountedWidget.dispose();
        }
        mountedWidget = null;
      }
      host.textContent = '';
    };
  }, [showingRichTable, richContent.tableResource, trusted]);

  // Sanitize untrusted HTML lazily through JupyterLab's `Sanitizer` and harden external links.
  const [sanitizedHtml, setSanitizedHtml] = useState('');
  useEffect(() => {
    if (trusted || !richContent.html) {
      setSanitizedHtml('');
      return;
    }
    const rawHtml = richContent.html;
    let cancelled = false;
    setSanitizedHtml('');
    void loadSanitizer()
      .then(sanitizer => {
        if (!cancelled) setSanitizedHtml(sanitizer.sanitizeAndHarden(rawHtml));
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [trusted, richContent.html]);

  useLayoutEffect(() => {
    if (
      richStatus === 'loading' ||
      view !== 'raw' ||
      rawMode !== 'rendered' ||
      !richContent.html ||
      !trusted
    ) {
      return;
    }
    const host = richHtmlHostRef.current;
    if (!host) return;
    const html = richContent.html;
    let cancelled = false;
    let cleanupFrame: (() => void) | null = null;
    host.textContent = '';

    void import('../lib/output-frames')
      .then(({ forgetFrame, renderFrame }) => {
        if (cancelled || !host.isConnected) return;
        const frame = renderFrame(host, html, { overflowX: 'auto' });
        cleanupFrame = () => forgetFrame(frame);
      })
      .catch(() => {});

    return () => {
      cancelled = true;
      cleanupFrame?.();
      cleanupFrame = null;
      host.textContent = '';
    };
  }, [richStatus, view, rawMode, richContent.html, trusted]);

  // Copy puts the whole value on the clipboard as plain text in every view (#1196), and a
  // row's Copy its whole value too (#1304); `writeClipboard` keeps the write inside the click.
  // "Copied" shows once the write has resolved, never when it was refused or the text went
  // stale (a drill-in or close while the kernel answered).
  const handleCopy = () => {
    void writeClipboard(readyCopyText(), copyTextForActive).then(
      () => {
        if (!aliveRef.current) return;
        setCopied(true);
        if (copiedTimerRef.current !== null) clearTimeout(copiedTimerRef.current);
        copiedTimerRef.current = setTimeout(() => {
          copiedTimerRef.current = null;
          setCopied(false);
        }, 1500);
      },
      () => {},
    );
  };

  // A Tree or Table row's Copy; only the row that was copied shows "Copied".
  const copyRow = (node: VariableNode) => {
    const rowKey = node.path.join('\u0000');
    void writeClipboard(null, () => copyTextForNode(node)).then(
      () => {
        if (!aliveRef.current) return;
        setCopiedKey(rowKey);
        if (rowCopiedTimerRef.current !== null) clearTimeout(rowCopiedTimerRef.current);
        rowCopiedTimerRef.current = setTimeout(() => {
          rowCopiedTimerRef.current = null;
          setCopiedKey(null);
        }, 1500);
      },
      () => {},
    );
  };

  const badge = variableBadge(active);
  const showControls = active.variablesReference > 0 && view !== 'raw' && !showingRichTable;
  const showFooter = Boolean(page) && view !== 'raw' && !showingRichTable;
  const pageNum = page ? Math.floor(page.start / page.pageSize) + 1 : 1;
  const totalPages =
    page && page.totalKnown && !page.truncated
      ? Math.max(1, Math.ceil(page.total / page.pageSize))
      : null;

  const viewTabs: { id: VariableModalView; label: string; enabled: boolean }[] = [
    { id: 'table', label: 'Table', enabled: availability.table },
    { id: 'tree', label: 'Tree', enabled: availability.tree },
    { id: 'raw', label: 'Raw', enabled: availability.raw },
  ];

  const rangeLabels = levelStates.map(crumbRangeLabel);
  const keyColLabel = keyColumnHeading(active);
  const keySortAttr = sortBy === 'key' ? (sortDir === 'asc' ? 'ascending' : 'descending') : 'none';
  const valSortAttr =
    sortBy === 'value' ? (sortDir === 'asc' ? 'ascending' : 'descending') : 'none';

  return (
    <>
      {/* Dims the notebook around the dialog; a click on it closes (#1134). The dialog is
          a sibling, not a child, so a text selection dragged out of it never lands here. */}
      <div
        className="variable-modal-backdrop"
        data-testid="variable-modal-backdrop"
        aria-hidden="true"
        onClick={onClose}
      />
      <div
        ref={rootRef}
        className="expanded-view variable-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        data-kind="variable"
      >
        <header className="expanded-header">
          <div className="variable-modal-heading">
            <h2 id={titleId} className="expanded-title">
              {active.name}
            </h2>
            {badge && <span className="variable-badge">{badge}</span>}
            {active.type && <span className="variable-modal-type">{active.type}</span>}
          </div>
          <div className="expanded-actions">
            <div className="variable-modal-views" role="group" aria-label="View mode">
              {viewTabs.map(tab => (
                <button
                  key={tab.id}
                  type="button"
                  className={`variable-modal-view-btn${view === tab.id ? ' is-active' : ''}`}
                  aria-pressed={view === tab.id}
                  disabled={!tab.enabled}
                  onClick={() => setView(tab.id)}
                >
                  {tab.label}
                </button>
              ))}
            </div>
            <button
              type="button"
              className="push-button"
              onClick={handleCopy}
              aria-label={view === 'raw' ? 'Copy raw text' : `Copy value of ${active.name}`}
            >
              {copied ? 'Copied' : 'Copy'}
            </button>
            <button
              type="button"
              className="push-button"
              disabled={refreshing || !kernel}
              onClick={() => void refresh()}
            >
              {refreshing ? 'Refreshing…' : 'Refresh'}
            </button>
            <button
              ref={closeRef}
              type="button"
              className="push-button primary expanded-close"
              onClick={onClose}
            >
              Close
            </button>
          </div>
        </header>

        {trail.length > 1 && (
          <nav
            className="inspector-breadcrumbs variable-modal-breadcrumbs"
            aria-label="Variable path"
          >
            {trail.map((crumb, index) => {
              const isLast = index === trail.length - 1;
              return (
                <span key={`${index}:${crumb.name}`} className="inspector-crumb-item">
                  {index > 0 && (
                    <span className="inspector-crumb-sep" aria-hidden="true">
                      ›
                    </span>
                  )}
                  {isLast ? (
                    <span className="inspector-crumb-current" aria-current="location">
                      {crumb.name}
                    </span>
                  ) : (
                    <button
                      type="button"
                      className="inspector-crumb"
                      onClick={() => jumpToBreadcrumb(index)}
                    >
                      {crumb.name}
                      {rangeLabels[index] && (
                        <span className="variable-modal-crumb-range">
                          {' · '}
                          {rangeLabels[index]}
                        </span>
                      )}
                    </button>
                  )}
                </span>
              );
            })}
          </nav>
        )}

        {showControls && (
          <div className="variable-modal-controls">
            <input
              type="search"
              className="inspector-filter-input"
              placeholder={`Filter ${active.name}…`}
              aria-label={`Filter ${active.name}`}
              value={filter}
              onChange={e => setFilter(e.target.value)}
            />
            <select
              className="inspector-sort-select"
              aria-label={`Sort ${active.name}`}
              value={encodeSort(sortBy, sortDir)}
              onChange={e => {
                const [by, dir] = decodeSort(e.target.value);
                setSort(by, dir);
              }}
            >
              <option value="natural">Natural</option>
              <option value="key:asc">Key A–Z</option>
              <option value="key:desc">Key Z–A</option>
              <option value="value:asc">Value ↑</option>
              <option value="value:desc">Value ↓</option>
            </select>
          </div>
        )}

        {showControls && clientFallbackMode && (
          <div className="inspector-fallback-note" role="status">
            {clientFallbackMode === 'both'
              ? 'Filtering and sorting'
              : clientFallbackMode === 'filter'
                ? 'Filtering'
                : 'Sorting'}{' '}
            current page only (kernel does not support full-collection{' '}
            {clientFallbackMode === 'both' ? 'filter/sort' : clientFallbackMode}).
          </div>
        )}

        {notice && (
          <div className="variable-modal-notice" role="status">
            {notice}
          </div>
        )}

        {error && (
          <div className="variable-modal-error" role="alert">
            <span>Couldn’t read entries: {error}</span>
            <button type="button" className="inspector-link-btn" onClick={() => void refresh()}>
              Retry
            </button>
          </div>
        )}

        <div className="expanded-body variable-modal-body">
          {view === 'table' && showingRichTable && (
            <div ref={richTableHostRef} className="expanded-table-host" />
          )}

          {view === 'table' && !showingRichTable && (
            <div ref={scrollRef} className="variable-modal-table-wrap">
              {(loading ||
                ((isTabularVariable(active) || active.variablesReference <= 0) &&
                  richStatus !== 'ready')) &&
              items.length === 0 ? (
                <p className="variable-modal-empty">Reading {active.name}…</p>
              ) : items.length === 0 ? (
                <p className="variable-modal-empty">
                  {filter.trim()
                    ? `No matches for “${filter.trim()}” in ${active.name}.`
                    : `No entries in ${active.name}.`}
                </p>
              ) : (
                <table className="variable-modal-table">
                  <thead>
                    <tr>
                      <th scope="col" aria-sort={keySortAttr} className="variable-modal-col-key">
                        <button
                          type="button"
                          className="variable-modal-sort-btn"
                          onClick={() => cycleColumnSort('key')}
                        >
                          <span>{keyColLabel}</span>
                          {sortBy === 'key' && (
                            <span aria-hidden="true">{sortDir === 'asc' ? ' ↑' : ' ↓'}</span>
                          )}
                        </button>
                      </th>
                      <th scope="col" className="variable-modal-col-type">
                        Type
                      </th>
                      <th scope="col" aria-sort={valSortAttr} className="variable-modal-col-value">
                        <button
                          type="button"
                          className="variable-modal-sort-btn"
                          onClick={() => cycleColumnSort('value')}
                        >
                          <span>Value</span>
                          {sortBy === 'value' && (
                            <span aria-hidden="true">{sortDir === 'asc' ? ' ↑' : ' ↓'}</span>
                          )}
                        </button>
                      </th>
                      <th scope="col" className="variable-modal-col-actions">
                        <span className="variable-modal-sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    {items.map(row => {
                      const rowExpandable = row.variablesReference > 0;
                      const rowTone = valueTone(row);
                      const rowBadge = variableBadge(row);
                      const displayVal = compactValueText(row);
                      return (
                        <tr
                          key={row.path.join('\u0000')}
                          className={rowExpandable ? 'is-expandable' : undefined}
                          onDoubleClick={() => {
                            if (rowExpandable) drillInto(row);
                          }}
                        >
                          <td
                            className={`variable-modal-cell-key${row.entryKind === 'index' ? ' is-index' : ''}`}
                          >
                            {row.name}
                          </td>
                          <td className="variable-modal-cell-type">
                            {row.type || (rowBadge ?? '—')}
                          </td>
                          <td className="variable-modal-cell-value">
                            <span className={`variable-tone-${rowTone}`}>
                              {displayVal || row.value}
                            </span>
                            {rowBadge && (
                              <span className="variable-badge variable-modal-cell-badge">
                                {rowBadge}
                              </span>
                            )}
                          </td>
                          <td
                            className="variable-modal-cell-actions"
                            onDoubleClick={e => e.stopPropagation()}
                          >
                            <button
                              type="button"
                              className="variable-modal-row-btn"
                              aria-label={`Copy value of ${row.name}`}
                              onClick={e => {
                                e.stopPropagation();
                                copyRow(row);
                              }}
                            >
                              {copiedKey === row.path.join('\u0000') ? 'Copied' : 'Copy'}
                            </button>
                            {rowExpandable && (
                              <button
                                type="button"
                                className="variable-modal-row-btn"
                                aria-label={`Drill into ${row.name}`}
                                onClick={e => {
                                  e.stopPropagation();
                                  drillInto(row);
                                }}
                              >
                                Drill in
                              </button>
                            )}
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              )}
            </div>
          )}

          {view === 'tree' && (
            <div ref={scrollRef} className="variable-modal-tree-wrap">
              {loading && items.length === 0 ? (
                <p className="variable-modal-empty">Reading {active.name}…</p>
              ) : items.length === 0 ? (
                <p className="variable-modal-empty">
                  {filter.trim()
                    ? `No matches for “${filter.trim()}” in ${active.name}.`
                    : `No entries in ${active.name}.`}
                </p>
              ) : (
                <div
                  className="variables-tree variable-modal-tree"
                  role="treegrid"
                  aria-label={`${active.name} tree`}
                >
                  <ModalTreeBranch
                    nodes={items}
                    expanded={expanded}
                    onToggle={n => void toggleTreeNode(n)}
                    onPage={(n, start) => void setTreeNodePage(n, start)}
                    onDrillIn={drillInto}
                    onCopy={copyRow}
                    copiedKey={copiedKey}
                  />
                </div>
              )}
            </div>
          )}

          {view === 'raw' && (
            <div className="variable-modal-raw-wrap">
              <div className="variable-modal-raw-bar">
                <span className="variable-modal-raw-kind">
                  {richContent.html && rawMode === 'rendered'
                    ? 'HTML'
                    : richContent.imageSrc && rawMode === 'rendered'
                      ? 'Image'
                      : richContent.textKind === 'json'
                        ? 'JSON'
                        : 'Text'}
                </span>
                <div className="variable-modal-raw-actions">
                  {hasRenderedRich && (
                    <button
                      type="button"
                      className="inspector-eval-btn"
                      onClick={() => setRawMode(m => (m === 'rendered' ? 'text' : 'rendered'))}
                    >
                      {rawMode === 'rendered' ? 'Plain text' : 'Rendered'}
                    </button>
                  )}
                  {(!hasRenderedRich || rawMode === 'text') && (
                    <button
                      type="button"
                      className="inspector-eval-btn"
                      aria-pressed={wrapRaw}
                      onClick={() => setWrapRaw(w => !w)}
                    >
                      Wrap
                    </button>
                  )}
                </div>
              </div>
              {richStatus === 'loading' ? (
                <p className="variable-modal-empty">Loading full representation…</p>
              ) : rawMode === 'rendered' && richContent.html ? (
                trusted ? (
                  <div ref={richHtmlHostRef} className="expanded-html-host" />
                ) : (
                  <div
                    className="variable-modal-html-sanitized"
                    dangerouslySetInnerHTML={{ __html: sanitizedHtml }}
                  />
                )
              ) : rawMode === 'rendered' && richContent.imageSrc ? (
                <div className="variable-modal-image-wrap">
                  <img
                    src={richContent.imageSrc}
                    alt={active.name}
                    className="variable-modal-image"
                  />
                </div>
              ) : (
                <pre className={`variable-modal-raw-pre${wrapRaw ? ' is-wrapped' : ''}`}>
                  <VariableRawText text={richContent.text} kind={richContent.textKind} />
                </pre>
              )}
            </div>
          )}
        </div>

        {showFooter && page && (
          <footer className="inspector-footer-pager variable-modal-footer">
            <div className="variable-pager-inner">
              <span className="variable-pager-range">{pageRangeLabel(page)}</span>
              <div className="variable-pager-nav">
                <select
                  className="variable-pager-size"
                  aria-label="Modal page size"
                  value={pageSize}
                  disabled={loading}
                  onChange={e => goToPage(0, Number(e.target.value))}
                >
                  {MODAL_PAGE_SIZES.map(size => (
                    <option key={size} value={size}>
                      {size}/page
                    </option>
                  ))}
                </select>
                <button
                  type="button"
                  className="variable-pager-btn"
                  disabled={page.start <= 0 || loading}
                  aria-label={`First page of ${active.name}`}
                  onClick={() => goToPage(0)}
                >
                  «
                </button>
                <button
                  type="button"
                  className="variable-pager-btn"
                  disabled={page.start <= 0 || loading}
                  aria-label={`Previous page of ${active.name}`}
                  onClick={() => goToPage(Math.max(0, page.start - page.pageSize))}
                >
                  ‹
                </button>
                <span className="variable-pager-index">
                  {totalPages !== null ? `${pageNum}/${totalPages}` : `${pageNum}`}
                </span>
                <button
                  type="button"
                  className="variable-pager-btn"
                  disabled={!page.hasMore || loading}
                  aria-label={`Next page of ${active.name}`}
                  onClick={() => goToPage(page.start + page.pageSize)}
                >
                  ›
                </button>
                {totalPages !== null && (
                  <button
                    type="button"
                    className="variable-pager-btn"
                    disabled={pageNum >= totalPages || loading}
                    aria-label={`Last page of ${active.name}`}
                    onClick={() => goToPage((totalPages - 1) * page.pageSize)}
                  >
                    »
                  </button>
                )}
              </div>
            </div>
          </footer>
        )}
      </div>
    </>
  );
}
