// Guards where the bundled cell API reference lands in a production build
// (#1158). The built-in agent reads the same pages Help > API Reference
// renders, and agent-runtime is only reached through a dynamic
// `import('./lib/agent-runtime')`, so the Markdown must stay out of the
// start-up graph of dist/index.html: the page would otherwise download the
// whole reference before a person touches the agent.
//
// The check follows dist/index.html's <script src> and modulepreload links,
// then their static imports (not `import(...)`), and fails when the graph
// carries a marker from the jupyter reference. It also fails when no
// dist/assets/*.js file has the marker at all, which would mean the bundle
// dropped the pages the agent was supposed to read.
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { staticImports } from './static-imports.mjs';

const root = dirname(fileURLToPath(new URL('../package.json', import.meta.url)));
const distDir = join(root, 'dist');
const assetsDir = join(distDir, 'assets');

/** A heading from the package's jupyter reference that no other page carries. */
const MARKER_HEADING = 'jupyter.broadcast(';

const packageDoc = join(
  root,
  'node_modules',
  '@tlockney',
  'cdp-kernel',
  'docs',
  'jupyter-reference.md',
);

function fail(message) {
  console.error(`check-agent-reference: ${message}`);
  process.exitCode = 1;
}

function markerFrom(markdown) {
  for (const line of markdown.split('\n')) {
    const match = /^#{2,3}[ \t]+(.+?)[ \t]*$/.exec(line);
    if (!match) continue;
    const text = match[1]
      .replace(/[ \t]+#+[ \t]*$/, '')
      .replace(/[ \t]*\{#[^}]*\}[ \t]*$/, '')
      .replace(/`/g, '')
      .trim();
    if (text.startsWith(MARKER_HEADING)) return text;
  }
  return undefined;
}

function attribute(tag, name) {
  const match = new RegExp(`\\b${name}\\s*=\\s*("([^"]*)"|'([^']*)')`, 'i').exec(tag);
  return match ? (match[2] ?? match[3]) : undefined;
}

/** The dist file a page's URL names, or undefined for another origin or a non-JS file. */
function distFile(url) {
  if (!url) return undefined;
  const path = url.split(/[?#]/)[0];
  if (!path.endsWith('.js') || /^[a-z]+:/i.test(path) || path.startsWith('//')) return undefined;
  const file = resolve(distDir, path.replace(/^\/+/, ''));
  return file.startsWith(distDir + sep) ? file : undefined;
}

/** The files dist/index.html loads at start-up. */
function startUpFiles(html) {
  const files = new Set();
  for (const tag of html.match(/<script\b[^>]*>|<link\b[^>]*>/gi) ?? []) {
    if (/^<script/i.test(tag)) {
      const file = distFile(attribute(tag, 'src'));
      if (file) files.add(file);
      continue;
    }
    const rel = attribute(tag, 'rel');
    if (!rel || !rel.split(/\s+/).includes('modulepreload')) continue;
    const file = distFile(attribute(tag, 'href'));
    if (file) files.add(file);
  }
  return files;
}

function reachableModules(entries) {
  const seen = new Set();
  const queue = [...entries];
  while (queue.length > 0) {
    const file = queue.pop();
    if (seen.has(file) || !existsSync(file)) continue;
    seen.add(file);
    for (const specifier of staticImports(readFileSync(file, 'utf8'))) {
      queue.push(resolve(dirname(file), specifier));
    }
  }
  return seen;
}

function relativeToRoot(file) {
  return relative(root, file).split(sep).join('/');
}

function main() {
  if (!existsSync(join(distDir, 'index.html'))) {
    fail('dist/index.html is missing; run `npm run build` first.');
  } else if (!existsSync(packageDoc)) {
    fail(`the bundled jupyter reference is missing: ${relativeToRoot(packageDoc)}`);
  } else {
    const marker = markerFrom(readFileSync(packageDoc, 'utf8'));
    if (!marker) {
      fail(
        `${relativeToRoot(packageDoc)} has no "${MARKER_HEADING}" heading to use as its marker.`,
      );
    } else {
      const entries = startUpFiles(readFileSync(join(distDir, 'index.html'), 'utf8'));
      const reachable = [...reachableModules(entries)].sort();
      const bundles = readdirSync(assetsDir)
        .filter(name => name.endsWith('.js'))
        .map(name => join(assetsDir, name));
      const withMarker = bundles.filter(file => readFileSync(file, 'utf8').includes(marker));
      const leaked = reachable.filter(file => readFileSync(file, 'utf8').includes(marker));

      console.log(`check-agent-reference: marker "${marker}"`);
      console.log(
        `  dist/index.html loads ${entries.size} start-up scripts; ` +
          `${reachable.length} modules in their static import graph:`,
      );
      for (const file of reachable) console.log(`    ${relativeToRoot(file)}`);
      console.log(
        `  the marker is in ${withMarker.length} of ${bundles.length} dist/assets/*.js files`,
      );

      if (leaked.length > 0) {
        fail(
          'the jupyter reference is in a module dist/index.html loads at start-up:\n' +
            leaked.map(file => `    ${relativeToRoot(file)}`).join('\n'),
        );
      } else if (withMarker.length === 0) {
        fail(`no dist/assets/*.js contains "${marker}", so reference_read has no pages to read.`);
      } else {
        console.log('  the reference is bundled, and not in any start-up module.');
      }
    }
  }
}

main();
