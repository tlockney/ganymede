/**
 * `reference-index.json`, built beside `reference.html` (#1160): every page of
 * the offline API reference and the headings a sidebar can list. The Mac and
 * iPad apps read it natively (`ReferenceIndex.swift`); the browser web app's
 * sidebar reads it here (#1178), with the same filter.
 */
import { useEffect, useState } from 'react';

export type ReferenceEntry = {
  /** The heading as the page renders it, without Markdown markup. */
  title: string;
  /** The heading's `id`, and the `#fragment` that reaches it. */
  anchor: string;
  /** 2 for a page's own sections, 3 for what sits under them. */
  level: number;
};

export type ReferenceIndexPage = {
  id: string;
  /** The name the reference's own page switcher shows. */
  label: string;
  title: string;
  packageName: string;
  packageVersion: string;
  entries: ReferenceEntry[];
};

export type ReferenceIndex = { pages: ReferenceIndexPage[] };

export const REFERENCE_INDEX_FILE = 'reference-index.json';

const str = (v: unknown): v is string => typeof v === 'string';

/** The index in `value`, or null when it isn't one (a build without it, an HTML fallback). */
export function parseReferenceIndex(value: unknown): ReferenceIndex | null {
  if (!value || typeof value !== 'object') return null;
  const pages = (value as { pages?: unknown }).pages;
  if (!Array.isArray(pages)) return null;
  const out: ReferenceIndexPage[] = [];
  for (const p of pages as Record<string, unknown>[]) {
    if (!p || typeof p !== 'object' || !str(p.id) || !str(p.label) || !Array.isArray(p.entries)) {
      return null;
    }
    const entries: ReferenceEntry[] = [];
    for (const e of p.entries as Record<string, unknown>[]) {
      if (!e || !str(e.title) || !str(e.anchor)) return null;
      entries.push({ title: e.title, anchor: e.anchor, level: e.level === 3 ? 3 : 2 });
    }
    out.push({
      id: p.id,
      label: p.label,
      title: str(p.title) ? p.title : p.label,
      packageName: str(p.packageName) ? p.packageName : '',
      packageVersion: str(p.packageVersion) ? p.packageVersion : '',
      entries,
    });
  }
  return { pages: out };
}

/**
 * Folds case and accents, then drops whitespace and dots, so a query typed
 * the way a name is spoken matches the way it is spelled
 * (`ReferenceIndex.normalized`).
 */
export function normalizeReferenceText(text: string): string {
  return text.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/[\s.]/g, '');
}

/**
 * The pages that hold `query`, each with only its matching entries; a page
 * whose label matches keeps all of them. An empty query keeps every page
 * (`ReferenceIndex.filtered`): `host notebooks` finds `host.notebooks.run`.
 */
export function filterReferenceIndex(
  pages: readonly ReferenceIndexPage[],
  query: string,
): ReferenceIndexPage[] {
  const needle = normalizeReferenceText(query);
  if (!needle) return [...pages];
  const out: ReferenceIndexPage[] = [];
  for (const page of pages) {
    if (normalizeReferenceText(page.label).includes(needle)) {
      out.push(page);
      continue;
    }
    const entries = page.entries.filter(e => normalizeReferenceText(e.title).includes(needle));
    if (entries.length) out.push({ ...page, entries });
  }
  return out;
}

let cached: Promise<ReferenceIndex | null> | undefined;

/** The index couldn't be reached: offline, or the server failed. Worth trying again. */
export class ReferenceIndexUnreachable extends Error {}

/**
 * Fetches the index beside the page, once. Null when this build has none
 * (a 404, or something that isn't an index); rejects with
 * `ReferenceIndexUnreachable` when it couldn't be reached. Neither is
 * remembered, so a later show tries again.
 */
export function loadReferenceIndex(): Promise<ReferenceIndex | null> {
  if (cached) return cached;
  const attempt = (async () => {
    let res: Response;
    try {
      res = await fetch(new URL(REFERENCE_INDEX_FILE, document.baseURI), {
        headers: { Accept: 'application/json' },
      });
    } catch {
      throw new ReferenceIndexUnreachable('network');
    }
    if (res.status >= 500) throw new ReferenceIndexUnreachable(String(res.status));
    if (!res.ok) return null;
    try {
      return parseReferenceIndex(await res.json());
    } catch {
      return null;
    }
  })();
  cached = attempt;
  attempt.then(
    index => {
      if (!index && cached === attempt) cached = undefined;
    },
    () => {
      if (cached === attempt) cached = undefined;
    },
  );
  return attempt;
}

/** Forgets the fetched index (tests). */
export function resetReferenceIndexForTests(): void {
  cached = undefined;
}

export type ReferenceIndexState =
  | { status: 'idle' | 'loading' }
  | { status: 'ready'; index: ReferenceIndex }
  /** This build has no index. */
  | { status: 'missing' }
  /** The index couldn't be reached; it is tried again when the browser comes back online. */
  | { status: 'error' };

/**
 * The index, fetched when `enabled` first becomes true, and again each time
 * it becomes true after a miss or a failure, or the browser comes back online
 * after one.
 */
export function useReferenceIndex(enabled: boolean): ReferenceIndexState {
  const [state, setState] = useState<ReferenceIndexState>({ status: 'idle' });
  const [attempt, setAttempt] = useState(0);
  const ready = state.status === 'ready';
  const failed = state.status === 'error';
  useEffect(() => {
    if (!enabled || ready) return;
    let live = true;
    setState({ status: 'loading' });
    loadReferenceIndex().then(
      index => {
        if (live) setState(index ? { status: 'ready', index } : { status: 'missing' });
      },
      () => {
        if (live) setState({ status: 'error' });
      },
    );
    return () => {
      live = false;
    };
  }, [enabled, ready, attempt]);
  useEffect(() => {
    if (!enabled || !failed) return;
    const retry = () => setAttempt(n => n + 1);
    window.addEventListener('online', retry);
    return () => window.removeEventListener('online', retry);
  }, [enabled, failed]);
  return state;
}
