/**
 * The browser web app's side of the API Reference view (#1178): the URL of
 * its frame, and what it accepts from the reference page inside. The page
 * is `reference.html`, served beside the app (`src/lib/reference.ts` posts
 * the messages).
 */
import type { ReferenceIndex } from './reference-index';
import type { Scheme } from './app-theme';

export const REFERENCE_EXAMPLE_MESSAGE = 'ganymede-reference-example';
export const REFERENCE_PAGE_MESSAGE = 'ganymede-reference-page';

/** The most code an Insert takes, in UTF-8 bytes: as the apps' `APIReferenceExampleMessage` does. */
export const MAX_EXAMPLE_BYTES = 100 * 1024;

const encoder = new TextEncoder();

/** What the sidebar or palette asks the reference view to show. */
export type ReferenceTarget = {
  /** The page's id; none for the reference's first page. */
  page?: string;
  /** A heading's anchor on that page. */
  anchor?: string;
};

/**
 * The frame's address, relative to the app's own page: `reference.html`
 * beside it. The theme follows the app's current light or dark scheme.
 */
export function referenceUrl(target: ReferenceTarget, scheme: Scheme): string {
  const params = new URLSearchParams();
  if (target.page) params.set('page', target.page);
  params.set('theme', scheme);
  const hash = target.anchor ? `#${encodeURIComponent(target.anchor)}` : '';
  return `reference.html?${params.toString()}${hash}`;
}

export type FrameMessage =
  | { type: 'example'; action: 'copy' | 'insert'; code: string; language: string }
  | { type: 'page'; page: string };

/**
 * What a message from the frame says, or null when it isn't a well-formed
 * one: the wrong type, a field of the wrong kind, an action other than the
 * two, or code that is empty or past {@link MAX_EXAMPLE_BYTES}.
 */
export function parseFrameMessage(data: unknown): FrameMessage | null {
  if (!data || typeof data !== 'object') return null;
  const m = data as Record<string, unknown>;
  if (m.type === REFERENCE_PAGE_MESSAGE) {
    return typeof m.page === 'string' && m.page.length <= 200
      ? { type: 'page', page: m.page }
      : null;
  }
  if (m.type !== REFERENCE_EXAMPLE_MESSAGE) return null;
  if (m.action !== 'copy' && m.action !== 'insert') return null;
  if (typeof m.code !== 'string' || typeof m.language !== 'string') return null;
  if (!m.code || m.language.length > 40) return null;
  // A UTF-16 unit takes 1 to 3 bytes: count the bytes only where the length can't tell.
  if (m.code.length > MAX_EXAMPLE_BYTES) return null;
  if (m.code.length * 3 > MAX_EXAMPLE_BYTES && encoder.encode(m.code).length > MAX_EXAMPLE_BYTES) {
    return null;
  }
  return { type: 'example', action: m.action, code: m.code, language: m.language };
}

/**
 * Whether a language is TypeScript, as the apps accept it for Insert: the
 * language of the notebook's kernel (or the notebook's own), not of the example.
 */
export function isTypeScriptLanguage(language: string | null | undefined): boolean {
  const l = language?.trim().toLowerCase();
  return l === 'typescript' || l === 'ts';
}

/** The label of a page, from the index when it is loaded; the id otherwise. */
export function pageLabel(index: ReferenceIndex | undefined, id: string | undefined): string {
  const page = index?.pages.find(p => p.id === id) ?? (id ? undefined : index?.pages[0]);
  return page?.label ?? id ?? '';
}
