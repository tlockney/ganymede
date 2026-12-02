/**
 * Syntax highlighting for agent Markdown code fences (#1139).
 *
 * The notebook already has one language stack — JupyterLab's
 * `EditorLanguageRegistry` plus CodeMirror's `jupyterHighlightStyle`. Agent
 * code blocks use the same registry and style so a fence, a cell and the
 * reference pages color the same tokens the same way. Grammars load on
 * demand: they arrive as the same lazy chunks the editor already requests.
 */
import {
  EditorLanguageRegistry,
  jupyterHighlightStyle,
  type IEditorLanguage,
} from '@jupyterlab/codemirror';
import { highlightTree } from '@lezer/highlight';

export interface HighlightRun {
  readonly text: string;
  readonly className: string;
}

/** Longer fences stay plain text, like long streaming replies (#1139). */
export const MAX_HIGHLIGHTED_CODE_LENGTH = 20_000;

let cachedLanguages: EditorLanguageRegistry | undefined;

/** The notebook's language registry, shared by cells, reference pages and agent code. */
export function notebookLanguageRegistry(): EditorLanguageRegistry {
  if (!cachedLanguages) {
    const languages = new EditorLanguageRegistry();
    for (const lang of EditorLanguageRegistry.getDefaultLanguages()) {
      languages.addLanguage(lang);
    }
    cachedLanguages = languages;
  }
  return cachedLanguages;
}

/** Mounts CodeMirror's `jupyterHighlightStyle` CSS rules for highlighted code blocks. */
export function mountSyntaxHighlightStyles(doc: Document = document): () => void {
  const existing = doc.head.querySelector('style[data-reference-highlight]');
  if (existing) return () => {};
  const rules = jupyterHighlightStyle.module?.getRules();
  if (!rules) return () => {};
  const style = doc.createElement('style');
  style.dataset.referenceHighlight = '';
  style.textContent = rules;
  doc.head.append(style);
  return () => style.remove();
}

/**
 * Fence labels that mean "no highlighting". JupyterLab also renders these
 * plain, and they must not fall through to the registry's fuzzy match.
 */
const PLAIN_FENCES = new Set([
  'plain',
  'plaintext',
  'text',
  'txt',
  'none',
  'console',
  'output',
  'log',
  'stdout',
  'stderr',
]);

/** Fence spellings the registry does not know by name or extension. */
const FENCE_ALIASES: Record<string, string> = {
  cts: 'typescript',
  jsonc: 'json',
  mts: 'typescript',
  python3: 'python',
};

/**
 * The bare language name from a fence info string: `ts`, `.ts`, `{.ts}` and
 * `ts title="x"` all give `ts`. Returns null for plain-text fences.
 */
export function fenceLanguageName(info: string): string | null {
  let word = info.trim().split(/\s+/, 1)[0] ?? '';
  word = word.replace(/^\{?\.?/, '').replace(/\}+$/, '');
  if (!word) return null;
  const lower = word.toLowerCase();
  if (PLAIN_FENCES.has(lower)) return null;
  return FENCE_ALIASES[lower] ?? word;
}

function findLanguage(word: string): IEditorLanguage | null {
  const languages = notebookLanguageRegistry();
  const direct = languages.findBest(word, false);
  if (direct) return direct;
  // `findBest` only matches extensions for spec objects, so try the fence
  // name as a file extension too (`rs`, `cpp`, `md`, ...).
  const asExtension = {
    name: word,
    displayName: word,
    mime: '',
    extensions: [word],
    load: async () => Promise.reject(new Error(`unused language spec for ${word}`)),
  } as unknown as IEditorLanguage;
  return languages.findBest(asExtension, false);
}

/**
 * Resolves a fence info string to a notebook language. Unknown names and
 * plain-text labels return null; a language whose grammar produces no
 * styled runs still renders as plain text after `highlightCodeRuns`.
 */
export function resolveCodeLanguage(info: string): IEditorLanguage | null {
  const name = fenceLanguageName(info);
  if (!name) return null;
  return findLanguage(name);
}

async function loadLanguage(spec: IEditorLanguage): Promise<IEditorLanguage | null> {
  const loaded = await notebookLanguageRegistry().getLanguage(spec);
  return loaded?.support?.language.parser ? loaded : null;
}

const runCache = new Map<string, HighlightRun[]>();
const RUN_CACHE_LIMIT = 64;

function cacheKey(spec: IEditorLanguage, code: string): string {
  return `${spec.name}\u0000${code}`;
}

/**
 * Highlights `code` into runs of text and `jupyterHighlightStyle` class
 * names. Resolves to null when the fence should stay plain text: no
 * grammar, a grammar that produces no highlighted spans, or code above
 * `MAX_HIGHLIGHTED_CODE_LENGTH`.
 */
export async function highlightCodeRuns(
  code: string,
  spec: IEditorLanguage,
  options: { maxLength?: number } = {},
): Promise<HighlightRun[] | null> {
  const limit = options.maxLength ?? MAX_HIGHLIGHTED_CODE_LENGTH;
  if (!code || code.length > limit) return null;
  // Only fences' shorter code is cached; reference pages may pass long blocks.
  const cacheable = code.length <= MAX_HIGHLIGHTED_CODE_LENGTH;
  const key = cacheKey(spec, code);
  if (cacheable) {
    const cached = runCache.get(key);
    if (cached) return cached;
  }
  try {
    const loaded = await loadLanguage(spec);
    const parser = loaded?.support?.language.parser;
    if (!parser) return null;
    const tree = parser.parse(code);
    const runs: HighlightRun[] = [];
    let pos = 0;
    highlightTree(tree, jupyterHighlightStyle, (from, to, classes) => {
      if (from > pos) runs.push({ text: code.slice(pos, from), className: '' });
      if (to > from) runs.push({ text: code.slice(from, to), className: classes });
      pos = Math.max(pos, to);
    });
    if (pos < code.length) runs.push({ text: code.slice(pos), className: '' });
    if (!runs.some(run => run.className)) return null;
    if (cacheable) {
      runCache.set(key, runs);
      if (runCache.size > RUN_CACHE_LIMIT) {
        const oldest = runCache.keys().next().value;
        if (oldest !== undefined) runCache.delete(oldest);
      }
    }
    return runs;
  } catch {
    return null;
  }
}
