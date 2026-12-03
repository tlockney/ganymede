/**
 * Markdown heading extraction for the offline cell API reference (#1160).
 *
 * Shared by the page renderer (`reference.ts`) and the build-time index
 * (`scripts/reference-docs.ts`) so `reference-index.json` lists exactly the
 * anchors the rendered pages carry. Kept free of JupyterLab, CodeMirror and
 * DOM imports so a Node build script can load it.
 *
 * Anchors match VitePress's heading slugger and the generators in
 * `packages/device/scripts/reference.ts` and `cdp-kernel/scripts/reference.ts`,
 * so every `#device-info-options` and `#jupyter-display-obj-options` link in
 * the generated docs resolves.
 */

export interface ReferenceHeading {
  readonly id: string;
  readonly level: number;
  readonly text: string;
}

export const FRONTMATTER_RE = /^---\r?\n[\s\S]*?\r?\n---(?:\r?\n|$)/;
export const NOTEBOOK_MARKER_RE = /^<!--\s*notebook:\s*\S+\.ipynb\s*-->[ \t]*\r?\n?/gm;
export const FENCE_OPEN_RE = /^( *)(`{3,}|~{3,})(\S*)(.*)$/;

/** VitePress's heading slugger. */
export function slugify(heading: string): string {
  return (
    heading
      .replace(/`/g, '')
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      .normalize('NFKD')
      .replace(/[\u0300-\u036f]/g, '')
      // eslint-disable-next-line no-control-regex -- matches VitePress heading slugger
      .replace(/[\u0000-\u001f]/g, '')
      .replace(/[\s~`!@#$%^&*()\-_+=[\]{}|\\;:"'“”‘’<>,.?/]+/g, '-')
      .replace(/-{2,}/g, '-')
      .replace(/^-+|-+$/g, '')
      .replace(/^(\d)/, '_$1')
      .toLowerCase()
  );
}

/** Suffixes repeated headings with `-1`, `-2`, … like VitePress. */
export function uniqueSlug(text: string, seen: Map<string, number>): string {
  const base = slugify(text) || 'section';
  const count = seen.get(base) ?? 0;
  seen.set(base, count + 1);
  return count === 0 ? base : `${base}-${count}`;
}

/**
 * Strips frontmatter, notebook markers and `cell` fence modifiers so raw
 * reference Markdown renders cleanly even when called outside the Vite plugin.
 */
export function preprocessReferenceMarkdown(markdown: string): string {
  const stripped = markdown.replace(FRONTMATTER_RE, '');
  const lines = stripped.split('\n');
  const out: string[] = [];
  let proseBuf: string[] = [];

  const flushProse = () => {
    if (proseBuf.length === 0) return;
    out.push(proseBuf.join('\n').replace(NOTEBOOK_MARKER_RE, ''));
    proseBuf = [];
  };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!;
    const open = FENCE_OPEN_RE.exec(line);
    if (!open) {
      proseBuf.push(line);
      continue;
    }
    flushProse();
    const [, indent, fence, lang, rest] = open;
    const closeRe = new RegExp(
      `^ *${fence![0] === '`' ? '`' : '~'}{${fence!.length},}[ \\t]*\\r?$`,
    );
    let j = i + 1;
    while (j < lines.length && !closeRe.test(lines[j]!)) j++;
    const normalizedOpen =
      !indent && lang && /^\s+cell(?:\s|$)/.test(rest!)
        ? `${indent}${fence}${lang}${rest!.replace(/^\s+cell\b/, '')}`
        : line;
    out.push(normalizedOpen, ...lines.slice(i + 1, j + 1));
    i = j;
  }
  flushProse();

  return out.join('\n');
}

export function headingPlainText(raw: string): string {
  return (
    raw
      .replace(/\s+#+\s*$/, '')
      .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      // Unwrap inline code spans (handling double-backtick spans like `` jupyter.md`…` ``).
      .replace(/(`+)([\s\S]*?)\1/g, (_m, _ticks: string, inner: string) => inner.trim())
      .replace(/\\([\\`*_{}[\]()#+\-.!])/g, '$1')
      .trim()
  );
}

/**
 * Fast heading scan over Markdown source (skipping fenced code blocks and
 * frontmatter), producing the same VitePress anchors as `renderReferenceMarkdown`.
 */
export function extractMarkdownHeadings(markdown: string): ReferenceHeading[] {
  const lines = preprocessReferenceMarkdown(markdown).split('\n');
  const headings: ReferenceHeading[] = [];
  const seen = new Map<string, number>();

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!;
    const open = FENCE_OPEN_RE.exec(line);
    if (open) {
      const fence = open[2]!;
      const closeRe = new RegExp(
        `^ *${fence[0] === '`' ? '`' : '~'}{${fence.length},}[ \\t]*\\r?$`,
      );
      i++;
      while (i < lines.length && !closeRe.test(lines[i]!)) i++;
      continue;
    }
    const match = /^(#{1,6})[ \t]+(.+?)\r?$/.exec(line);
    if (!match) continue;
    const level = match[1]!.length;
    const text = headingPlainText(match[2]!);
    if (!text) continue;
    headings.push({ id: uniqueSlug(text, seen), level, text });
  }
  return headings;
}
