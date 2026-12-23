// Offline cell API reference pages (#423): bundled at build time from the
// installed packages' generated Markdown so reference.html matches the exact
// packages the app ships and works with no network.
//
// `virtual:reference-docs` exports the available ReferencePageData[] in
// display order. Pages a package doesn't ship yet (such as cdp-kernel before
// its docs are included in the npm package) are omitted gracefully. Images
// referenced by bundled pages (docs/images/widgets/) are served in dev and
// emitted under reference-images/ at build time when a target imports the
// virtual module (leaving Quick Look's and runner's builds untouched).

import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join, posix } from 'node:path';
import type { Plugin } from 'vite';
import { extractMarkdownHeadings } from '../src/lib/reference-headings.js';

const VIRTUAL = 'virtual:reference-docs';
const RESOLVED = '\0' + VIRTUAL;
export const IMAGES_DIR = 'reference-images';
export const INDEX_FILE = 'reference-index.json';

export interface ReferencePageData {
  readonly id: string;
  readonly label: string;
  readonly title: string;
  readonly packageName: string;
  readonly packageVersion: string;
  readonly markdown: string;
}

export interface ReferenceSource {
  readonly id: string;
  readonly label: string;
  readonly title: string;
  readonly packageName: string;
  /** Path to the Markdown file inside the package directory. */
  readonly file: string;
  /** GitHub repository (`owner/repo`) for fallback relative links. */
  readonly repo: string;
  /** Directory holding `file` inside `repo`, with trailing slash. */
  readonly docsDir: string;
  /** Published docs base URL (with trailing slash) for sibling `.md` guides. */
  readonly site?: string;
  /** Optional images directory inside the package to bundle with the page. */
  readonly images?: { readonly from: string; readonly to: string };
}

export const REFERENCE_SOURCES: readonly ReferenceSource[] = [
  {
    id: 'jupyter',
    label: 'jupyter',
    title: 'jupyter reference',
    packageName: '@tlockney/cdp-kernel',
    file: 'docs/jupyter-reference.md',
    repo: 'tlockney/cdp-kernel',
    docsDir: 'docs/',
    site: 'https://cdp-kernel.org/docs/',
  },
  {
    id: 'widgets',
    label: 'Widgets & comms',
    title: 'Widgets and comms reference',
    packageName: '@tlockney/cdp-kernel',
    file: 'docs/widgets-reference.md',
    repo: 'tlockney/cdp-kernel',
    docsDir: 'docs/',
    site: 'https://cdp-kernel.org/docs/',
    images: { from: 'docs/images/widgets', to: 'widgets' },
  },
  {
    id: 'device',
    label: 'device',
    title: 'device reference',
    packageName: '@tlockney/ganymede-device',
    file: 'docs/reference.md',
    repo: 'tlockney/ganymede',
    docsDir: 'apps/web/packages/device/docs/',
  },
];

const IMAGE_EXT_RE = /\.(?:png|jpe?g|gif|webp|svg)$/i;
const FRONTMATTER_RE = /^---\r?\n[\s\S]*?\r?\n---(?:\r?\n|$)/;
const NOTEBOOK_MARKER_RE = /^<!--\s*notebook:\s*\S+\.ipynb\s*-->[ \t]*\r?\n?/gm;
const FENCE_OPEN_RE = /^( *)(`{3,}|~{3,})(\S*)(.*)$/;

const IMAGE_MIME: Readonly<Record<string, string>> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  svg: 'image/svg+xml',
};

export interface RelinkOptions {
  readonly base?: string;
  /** Sibling Markdown filenames (relative to `source.docsDir`) bundled in this build -> page id. */
  readonly bundledPages?: ReadonlyMap<string, string>;
  /** Image paths relative to `docs/images/` (e.g. `widgets/counter.png`) bundled in this build. */
  readonly bundledImages?: ReadonlySet<string>;
}

/**
 * Normalizes a reference Markdown document and rewrites relative/guide links so
 * they resolve cleanly inside the offline `reference.html` page (modeled on
 * `ganymede/docs/scripts/fetch-cell-api.mjs`).
 *
 * - Strips leading YAML frontmatter and `<!-- notebook: … -->` markers.
 * - Strips the `cell` modifier from fenced code blocks (` ```ts cell ` -> ` ```ts `).
 * - Leaves fenced code blocks and inline code spans untouched by link rewriting.
 * - Rewrites links to other bundled reference pages to `?page=<id>#...`.
 * - Rewrites bundled `images/...` paths to `${base}reference-images/...`.
 * - Rewrites sibling guide `.md` links to the package's docs site, and root-relative
 *   `/docs/...` or other relative paths to absolute site / GitHub URLs so no broken
 *   relative paths remain offline.
 */
export function relinkReferenceMarkdown(
  markdown: string,
  source: Pick<ReferenceSource, 'repo' | 'docsDir' | 'site'>,
  options: RelinkOptions = {},
): string {
  const base = normalizeBase(options.base ?? '/');
  const bundledPages = options.bundledPages ?? new Map<string, string>();
  const bundledImages = options.bundledImages ?? new Set<string>();

  const stripped = markdown.replace(FRONTMATTER_RE, '');
  const lines = stripped.split('\n');
  const out: string[] = [];
  let proseBuf: string[] = [];

  const flushProse = () => {
    if (proseBuf.length === 0) return;
    const text = proseBuf.join('\n').replace(NOTEBOOK_MARKER_RE, '');
    out.push(relinkProse(text, source, base, bundledPages, bundledImages));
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

function normalizeBase(base: string): string {
  if (base === '') return '';
  return base.endsWith('/') ? base : `${base}/`;
}

function serverImagesPrefix(base: string): string {
  const norm = normalizeBase(base);
  if (norm === '' || norm === './') return `/${IMAGES_DIR}/`;
  if (norm.startsWith('/')) return `${norm}${IMAGES_DIR}/`;
  const cleaned = norm.replace(/^(?:\.\/)+/, '');
  return `/${cleaned}${IMAGES_DIR}/`;
}

function relinkProse(
  prose: string,
  source: Pick<ReferenceSource, 'repo' | 'docsDir' | 'site'>,
  base: string,
  bundledPages: ReadonlyMap<string, string>,
  bundledImages: ReadonlySet<string>,
): string {
  // Split around inline code spans so `[a](b.md)` inside backticks stays literal.
  const parts: string[] = [];
  const codeSpanRe = /(`+)(?:(?!\1)[\s\S])*?\1/g;
  let last = 0;
  for (const match of prose.matchAll(codeSpanRe)) {
    const idx = match.index!;
    if (idx > last) {
      parts.push(relinkSegment(prose.slice(last, idx), source, base, bundledPages, bundledImages));
    }
    parts.push(match[0]);
    last = idx + match[0].length;
  }
  if (last < prose.length) {
    parts.push(relinkSegment(prose.slice(last), source, base, bundledPages, bundledImages));
  }
  return parts.join('');
}

function relinkSegment(
  segment: string,
  source: Pick<ReferenceSource, 'repo' | 'docsDir' | 'site'>,
  base: string,
  bundledPages: ReadonlyMap<string, string>,
  bundledImages: ReadonlySet<string>,
): string {
  return segment.replace(
    /\]\(([^)\s]+)((?:\s+"[^"]*"|\s+'[^']*')?)\)/g,
    (link, href: string, title: string) => {
      // Explicit scheme (https:, http:, mailto:, etc.), in-page anchor, or protocol-relative URL.
      if (/^[a-z][a-z0-9+.-]*:|^#|^[/\\]{2}/i.test(href)) return link;

      // Root-relative links such as `/docs/...`: rewrite to an absolute URL so they never 404 offline.
      if (href.startsWith('/')) {
        if (href.startsWith('/docs/')) {
          const siteBase = source.site ?? 'https://ganymede-server.com/docs/';
          return `](${siteBase}${href.slice('/docs/'.length)}${title})`;
        }
        return `](https://github.com/${source.repo}/blob/main${href}${title})`;
      }

      const hashIdx = href.indexOf('#');
      const rawTarget = hashIdx >= 0 ? href.slice(0, hashIdx) : href;
      const hash = hashIdx >= 0 ? href.slice(hashIdx) : '';
      const target = rawTarget.replace(/^\.\//, '');

      if (target.startsWith('images/')) {
        const relImage = target.slice('images/'.length);
        if (bundledImages.has(relImage)) {
          return `](${base}${IMAGES_DIR}/${relImage}${hash}${title})`;
        }
        return `](https://github.com/${source.repo}/blob/main/${source.docsDir}${target}${hash}${title})`;
      }

      const targetPage = bundledPages.get(target);
      if (targetPage) {
        return `](?page=${encodeURIComponent(targetPage)}${hash}${title})`;
      }

      if (source.site && /^[\w-]+\.md$/.test(target)) {
        return `](${source.site}${target.replace(/\.md$/, '')}${hash}${title})`;
      }

      return `](https://github.com/${source.repo}/blob/main/${source.docsDir}${target}${hash}${title})`;
    },
  );
}

function readPackageVersion(pkgDir: string): string {
  const pkgJson = join(pkgDir, 'package.json');
  if (!existsSync(pkgJson)) return '';
  try {
    const parsed = JSON.parse(readFileSync(pkgJson, 'utf8')) as { version?: unknown };
    return typeof parsed.version === 'string' ? parsed.version : '';
  } catch {
    return '';
  }
}

function collectImages(dir: string, prefix: string, out: Map<string, string>): void {
  if (!existsSync(dir)) return;
  let stat;
  try {
    stat = statSync(dir);
  } catch {
    return;
  }
  if (!stat.isDirectory()) return;

  for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) =>
    a.name.localeCompare(b.name),
  )) {
    if (entry.name.startsWith('.')) continue;
    const fullPath = join(dir, entry.name);
    const relPath = prefix ? posix.join(prefix, entry.name) : entry.name;
    if (entry.isDirectory()) {
      collectImages(fullPath, relPath, out);
    } else if (entry.isFile() && IMAGE_EXT_RE.test(entry.name)) {
      out.set(relPath, fullPath);
    }
  }
}

export interface LoadedReferenceDocs {
  readonly pages: ReferencePageData[];
  /** Relative path under `reference-images/` -> absolute file path on disk. */
  readonly images: Map<string, string>;
  readonly watchFiles: string[];
}

export interface LoadReferenceDocsOptions {
  readonly rootDir?: string;
  readonly base?: string;
  readonly sources?: readonly ReferenceSource[];
}

/**
 * Discovers and loads all available reference Markdown pages from `node_modules`
 * under `rootDir`. Pages whose package or file is not installed are omitted.
 */
export function loadReferenceDocs(options: LoadReferenceDocsOptions = {}): LoadedReferenceDocs {
  const rootDir = options.rootDir ?? process.cwd();
  const base = normalizeBase(options.base ?? '/');
  const sources = options.sources ?? REFERENCE_SOURCES;
  const nodeModules = join(rootDir, 'node_modules');

  const present: Array<{ source: ReferenceSource; pkgDir: string; filePath: string }> = [];
  const images = new Map<string, string>();
  const bundledPagesByPkg = new Map<string, Map<string, string>>();

  for (const source of sources) {
    const pkgDir = join(nodeModules, ...source.packageName.split('/'));
    const filePath = join(pkgDir, source.file);
    if (!existsSync(filePath)) continue;

    present.push({ source, pkgDir, filePath });

    // Record filename relative to the package's docs directory for cross-page linking.
    const relFromDocs = source.file.startsWith(source.docsDir)
      ? source.file.slice(source.docsDir.length)
      : source.file.split('/').at(-1)!;
    let pkgPages = bundledPagesByPkg.get(source.packageName);
    if (!pkgPages) {
      pkgPages = new Map();
      bundledPagesByPkg.set(source.packageName, pkgPages);
    }
    pkgPages.set(relFromDocs, source.id);

    if (source.images) {
      collectImages(join(pkgDir, source.images.from), source.images.to, images);
    }
  }

  const bundledImageKeys = new Set(images.keys());
  const pages: ReferencePageData[] = [];
  const watchFiles: string[] = [];

  for (const { source, pkgDir, filePath } of present) {
    watchFiles.push(filePath);
    const raw = readFileSync(filePath, 'utf8');
    const markdown = relinkReferenceMarkdown(raw, source, {
      base,
      bundledPages: bundledPagesByPkg.get(source.packageName),
      bundledImages: bundledImageKeys,
    });
    pages.push({
      id: source.id,
      label: source.label,
      title: source.title,
      packageName: source.packageName,
      packageVersion: readPackageVersion(pkgDir),
      markdown,
    });
  }

  return { pages, images, watchFiles };
}

export function imageContentType(filePath: string): string {
  const ext = filePath.split('.').at(-1)?.toLowerCase() ?? '';
  return IMAGE_MIME[ext] ?? 'application/octet-stream';
}

export interface ReferenceIndexEntry {
  /** Heading text as the page renders it, without Markdown markup. */
  readonly title: string;
  /** The `id` `reference.html` gives the heading, and the `#fragment` that reaches it. */
  readonly anchor: string;
  /** 2 for a page's sections, 3 for their subsections. */
  readonly level: 2 | 3;
}

export interface ReferenceIndexPage {
  readonly id: string;
  /** The name the reference's own page switcher shows. */
  readonly label: string;
  readonly title: string;
  readonly packageName: string;
  readonly packageVersion: string;
  readonly entries: ReferenceIndexEntry[];
}

export interface ReferenceIndex {
  readonly pages: ReferenceIndexPage[];
}

/**
 * Builds `reference-index.json` for the apps' in-app reference index (#1160).
 * Lists level 2 and 3 headings only, with the same slug rules (and de-dup) as
 * the rendered page, so every entry's `#anchor` scrolls to its heading.
 */
export function buildReferenceIndex(pages: readonly ReferencePageData[]): ReferenceIndex {
  return {
    pages: pages.map(page => ({
      id: page.id,
      label: page.label,
      title: page.title,
      packageName: page.packageName,
      packageVersion: page.packageVersion,
      entries: extractMarkdownHeadings(page.markdown).flatMap(heading =>
        heading.level === 2 || heading.level === 3
          ? [{ title: heading.text, anchor: heading.id, level: heading.level as 2 | 3 }]
          : [],
      ),
    })),
  };
}

export function referenceDocs(options: { rootDir?: string } = {}): Plugin {
  let base = '/';
  let used = false;
  let loaded: LoadedReferenceDocs | undefined;
  const loadAll = () => {
    loaded = loadReferenceDocs({ rootDir: options.rootDir, base });
    return loaded;
  };

  return {
    name: 'ganymede-reference-docs',
    configResolved(config) {
      base = config.base;
    },
    resolveId(id) {
      return id === VIRTUAL ? RESOLVED : undefined;
    },
    load(id) {
      if (id !== RESOLVED) return undefined;
      used = true;
      const docs = loadAll();
      if (typeof this?.addWatchFile === 'function') {
        for (const file of docs.watchFiles) this.addWatchFile(file);
      }
      return `export default ${JSON.stringify(docs.pages)};`;
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        let path: string;
        try {
          path = decodeURIComponent((req.url ?? '').split('?')[0]!);
        } catch {
          return next();
        }
        const prefix = serverImagesPrefix(base);
        if (!path.startsWith(prefix)) return next();
        const key = path.slice(prefix.length);
        const docs = loaded ?? loadAll();
        const disk = docs.images.get(key);
        if (!disk || !existsSync(disk)) return next();
        res.setHeader('Content-Type', imageContentType(disk));
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.end(readFileSync(disk));
      });
    },
    generateBundle() {
      // Only builds whose pages import `virtual:reference-docs` (not Quick Look or runner).
      if (!used) return;
      const docs = loaded ?? loadAll();
      this.emitFile({
        type: 'asset',
        fileName: INDEX_FILE,
        source: JSON.stringify(buildReferenceIndex(docs.pages), null, 2) + '\n',
      });
      for (const [name, disk] of docs.images) {
        this.emitFile({
          type: 'asset',
          fileName: `${IMAGES_DIR}/${name}`,
          source: readFileSync(disk),
        });
      }
    },
  };
}
