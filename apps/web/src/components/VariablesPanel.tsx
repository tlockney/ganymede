import { useEffect, useRef, useState } from 'react';
import {
  DEFAULT_PAGE_SIZE,
  PAGE_SIZES,
  compactValueText,
  pageRangeLabel,
  valueTone,
  variableBadge,
  type DebugKernel,
} from '../lib/variables';
import {
  nodeAt,
  type VariableNode,
  type VariablePageInfo,
  useVariables,
} from '../lib/useVariables';

type Props = {
  /** The notebook's running kernel; none before the first run. */
  kernel?: DebugKernel;
  /** The kernel's state: the list is read again when it goes idle. */
  status?: string;
  onClose(): void;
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

/**
 * The Variables view (#242, #1085): compact single-line data rows for each
 * variable the cells defined, read again after each run. Containers expand
 * one level at a time with 50-item paging and Focus drill-in breadcrumbs.
 */
export function VariablesPanel({ kernel, status, onClose }: Props) {
  const { state, expanded, toggle, setPage, focus } = useVariables(kernel, status, true);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const copyTimerRef = useRef<number | undefined>(undefined);

  useEffect(
    () => () => {
      if (copyTimerRef.current !== undefined) window.clearTimeout(copyTimerRef.current);
    },
    [],
  );

  const copyText = (text: string, key: string) => {
    const clipboard = navigator.clipboard;
    if (!clipboard?.writeText) return;
    void clipboard
      .writeText(text)
      .then(() => {
        setCopiedKey(key);
        if (copyTimerRef.current !== undefined) window.clearTimeout(copyTimerRef.current);
        copyTimerRef.current = window.setTimeout(() => {
          setCopiedKey(cur => (cur === key ? null : cur));
        }, 1400);
      })
      .catch(() => {});
  };

  const renderRows = (nodes: VariableNode[], depth: number): React.ReactElement[] =>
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
            if (node.variablesReference) void focus(node.path, node);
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
                  copyText(node.value, valCopyKey);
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
              {node.variablesReference > 0 && (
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
            </span>
          </span>
        </div>
      );

      if (!open || !node.children) return [row];
      const out: React.ReactElement[] = [row, ...renderRows(node.children, depth + 1)];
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

  const showFocusPager =
    !!focused?.page &&
    (focused.page.total > PAGE_SIZES[0] || focused.page.pageSize !== DEFAULT_PAGE_SIZE);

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
      const list = focused ? (focused.children ?? []) : state.variables;
      if (focused?.loading && !list.length) {
        body = <p className="inspector-empty">Reading {focused.name}…</p>;
      } else if (list.length) {
        body = (
          <div className="variables-tree" role="treegrid" aria-label="Variables">
            {renderRows(list, 0)}
          </div>
        );
      } else {
        body = (
          <p className="inspector-empty">
            {focused ? `No entries in ${focused.name}.` : 'No variables yet.'}
          </p>
        );
      }
      break;
    }
  }

  return (
    <aside className="inspector" aria-label="Variables">
      <header className="inspector-header">
        <h2>Variables</h2>
        <button className="icon-button" title="Close Variables" onClick={onClose}>
          ×
        </button>
      </header>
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
        </nav>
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
    </aside>
  );
}
