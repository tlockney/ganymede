// Keeps docs/device.md's method table in step with the device package's
// SUPPORT matrix (packages/device/src/support.ts) and API reference
// (packages/device/docs/reference.md): the table and its notes between the
// device-table markers are what `supportTable()` renders with each method
// linked to its entry on the site's `device` reference, formatted with
// Prettier. `npm run check` fails when they differ; after changing
// packages/device/src/support.ts, rebuild the workspace first
// (`npm --workspace @tlockney/ganymede-device run build`) before running
// `node scripts/device-table.mjs --write`.
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SUPPORT, supportTable } from '@tlockney/ganymede-device';
import prettier from 'prettier';

export const REFERENCE_URL = 'https://ganymede-server.com/docs/cell-api/device';
export const START_MARKER =
  '<!-- device-table:start (generated: node scripts/device-table.mjs --write) -->';
export const END_MARKER = '<!-- device-table:end -->';

const file = new URL('../docs/device.md', import.meta.url);
const referenceFile = new URL('../packages/device/docs/reference.md', import.meta.url);

/**
 * VitePress's heading slug (vitepress/dist/node: slugify), matching
 * `packages/device/scripts/reference.ts`.
 */
export function slugify(heading) {
  return heading
    .replace(/`/g, '')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .split('')
    .filter(c => c.charCodeAt(0) >= 0x20)
    .join('')
    .replace(/[\s~`!@#$%^&*()\-_+=[\]{}|\\;:"'“”‘’<>,.?/]+/g, '-')
    .replace(/-{2,}/g, '-')
    .replace(/^-+|-+$/g, '')
    .replace(/^(\d)/, '_$1')
    .toLowerCase();
}

/**
 * Maps each `device.<method>` heading in `packages/device/docs/reference.md`
 * to its VitePress anchor slug, ignoring fenced code blocks.
 */
export function referenceAnchors(markdown) {
  const anchors = new Map();
  const slugs = new Set();
  let fence = null;
  for (const line of markdown.split(/\r?\n/)) {
    if (fence) {
      const close = /^ {0,3}(`{3,}|~{3,})[ \t]*$/.exec(line);
      if (close && close[1][0] === fence[0] && close[1].length >= fence.length) {
        fence = null;
      }
      continue;
    }
    const open = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line);
    if (open && !(open[1][0] === '`' && open[2].includes('`'))) {
      fence = open[1];
      continue;
    }
    const heading = /^### (`device\.([\w.]+)\([^)]*\)`)\s*$/.exec(line);
    if (!heading) continue;
    const [, title, method] = heading;
    const slug = slugify(title);
    if (anchors.has(method)) {
      throw new Error(`reference.md: duplicate heading for device.${method}`);
    }
    if (slugs.has(slug)) {
      throw new Error(`reference.md: duplicate heading slug #${slug}`);
    }
    anchors.set(method, slug);
    slugs.add(slug);
  }
  return anchors;
}

/**
 * Returns a `link` callback for `supportTable()` using `anchors`. Fails if any
 * `SUPPORT` method has no matching heading in `packages/device/docs/reference.md`.
 */
export function methodLinker(anchors, support = SUPPORT, baseUrl = REFERENCE_URL) {
  const missing = Object.keys(support).filter(method => !anchors.has(method));
  if (missing.length > 0) {
    throw new Error(
      `docs/device.md: no reference heading in packages/device/docs/reference.md for ${missing.join(', ')}; run node packages/device/scripts/reference.ts --write`,
    );
  }
  return method => {
    const slug = anchors.get(method);
    return slug ? `${baseUrl}#${slug}` : undefined;
  };
}

export function renderTable(referenceMarkdown, support = SUPPORT, baseUrl = REFERENCE_URL) {
  const anchors = referenceAnchors(referenceMarkdown);
  return supportTable(support, { link: methodLinker(anchors, support, baseUrl) });
}

async function main() {
  const text = readFileSync(file, 'utf8');
  const from = text.indexOf(START_MARKER);
  const to = text.indexOf(END_MARKER);
  if (from < 0 || to < from) {
    console.error(`docs/device.md: missing the ${START_MARKER} ... ${END_MARKER} markers`);
    process.exit(1);
  }
  const reference = readFileSync(referenceFile, 'utf8');
  const options = (await prettier.resolveConfig(fileURLToPath(file))) ?? {};
  const table = (
    await prettier.format(renderTable(reference), { ...options, parser: 'markdown' })
  ).trimEnd();
  const next = `${text.slice(0, from)}${START_MARKER}\n\n${table}\n\n${text.slice(to)}`;

  if (next === text) process.exit(0);
  if (process.argv.includes('--write')) {
    writeFileSync(file, next);
    console.log('docs/device.md: method table updated');
  } else {
    console.error(
      "docs/device.md: the method table differs from ganymede-device's SUPPORT or reference.md; run npm --workspace @tlockney/ganymede-device run build (if packages/device changed) and node scripts/device-table.mjs --write",
    );
    process.exit(1);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(err => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
