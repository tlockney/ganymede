/**
 * The API Reference's contents in the browser web app's sidebar (#1178): the
 * pages of `reference-index.json` with their headings and a filter, as the
 * Mac and iPad apps' sidebar lists them. Picking one opens the reference in
 * the main view (`ReferencePane`).
 */
import { useMemo, useState } from 'react';
import { filterReferenceIndex, useReferenceIndex } from '../lib/reference-index';
import type { ReferenceTarget } from '../lib/reference-frame';

export function ReferenceIndexList({
  active,
  onPick,
}: {
  /** Whether the list shows: the index is fetched the first time it does. */
  active: boolean;
  onPick(target: ReferenceTarget): void;
}) {
  const state = useReferenceIndex(active);
  const [query, setQuery] = useState('');
  const index = state.status === 'ready' ? state.index : undefined;
  const pages = useMemo(
    () => (index ? filterReferenceIndex(index.pages, query) : []),
    [index, query],
  );

  if (state.status === 'missing') {
    return <div className="source-empty">API reference isn’t bundled in this build.</div>;
  }
  if (state.status === 'error') {
    return (
      <div className="source-empty" role="status">
        Couldn’t load the API reference index. Check your connection.
      </div>
    );
  }
  if (!index) return <div className="source-empty">Loading API reference…</div>;
  return (
    <div className="reference-index">
      <div className="sidebar-search">
        <input
          type="search"
          className="sidebar-search-field"
          placeholder="Filter"
          aria-label="Filter API reference index"
          value={query}
          spellCheck={false}
          autoCapitalize="off"
          autoCorrect="off"
          enterKeyHint="search"
          onChange={e => setQuery(e.currentTarget.value)}
          onKeyDown={e => {
            if (e.key !== 'Escape' || !query) return;
            // Clears the field; doesn't also close a floating sidebar.
            e.preventDefault();
            e.stopPropagation();
            setQuery('');
          }}
        />
      </div>
      {pages.length === 0 ? (
        <div className="source-empty" role="status">
          No matches
        </div>
      ) : (
        <ul className="source-list reference-pages" aria-label="API reference pages">
          {pages.map(page => {
            const version =
              page.packageName && page.packageVersion && page.packageVersion !== '0.0.0'
                ? `${page.packageName}@${page.packageVersion}`
                : page.packageName;
            return (
              <li key={page.id}>
                <button
                  type="button"
                  className="source-item reference-page"
                  title={page.title}
                  onClick={() => onPick({ page: page.id })}
                >
                  <span className="item-name">{page.label}</span>
                  {version && <span className="item-meta">{version}</span>}
                </button>
                {page.entries.length > 0 && (
                  <ul
                    className="source-list reference-entries"
                    aria-label={`${page.label} sections`}
                  >
                    {page.entries.map(entry => (
                      <li key={entry.anchor}>
                        <button
                          type="button"
                          className={`source-item reference-entry ${entry.level === 3 ? 'sub' : ''}`}
                          title={entry.title}
                          onClick={() => onPick({ page: page.id, anchor: entry.anchor })}
                        >
                          <span className="item-name">{entry.title}</span>
                        </button>
                      </li>
                    ))}
                  </ul>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}
