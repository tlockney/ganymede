// Read-only access to the bundled cell API reference for the built-in agent
// (#1158): the same `jupyter`, widgets/comms and `device` pages Help > API
// Reference shows, at the package versions this app ships, offline.
//
// The pages reach the agent as data (`NotebookExtensionOptions.reference`),
// so this package never imports `virtual:reference-docs`. Parsing is plain
// Markdown heading scanning: entries are the `##` and `###` headings outside
// fenced code, each section running to the next heading of its level or
// higher. Nothing here writes or runs anything, so it needs no approval,
// like `skill_read`.

import { defineTool } from '@earendil-works/pi-durable';
import { obj, opt, str } from '@earendil-works/pi-schema';
import { clip, fail, MAX_TEXT, text } from './output';
import type { ReferencePage } from './types';

/** One `##` or `###` section of a reference page. */
export interface ReferenceEntry {
  /** The heading text without backticks or a trailing `{#anchor}`. */
  name: string;
  level: 2 | 3;
  /** The heading line and its section, trimmed. */
  body: string;
}

/** A reference page split into its intro and entries. */
export interface ParsedReferencePage {
  intro: string;
  entries: ReferenceEntry[];
}

const NOT_BUNDLED = 'The API reference is not bundled in this build.';

const READ_ENTRY = 'Read an entry with reference_read(page, entry).';

const READ_SINGLE = 'Read single entries with reference_read(page, entry).';

/** A nested (`parent > child`) entry list is used only when it stays this short. */
const MAX_NESTED_NAMES = 240;

/**
 * How much of an entry list the index and a page answer keep. Longer than
 * other tools' 4,000-character clip: the device page alone lists over 200 entries, and a list cut
 * short hides the very names the agent needs to ask for.
 */
const MAX_LIST = 12_000;

/** How much of a page's intro a page answer keeps, ahead of its entry list. */
const MAX_INTRO = 2_000;

const HEADING_RE = /^(#{1,6})[ \t]+(.+?)\s*$/;

/** A fenced code block's opening line: up to three spaces, then ``` or ~~~. */
const FENCE_RE = /^ {0,3}(`{3,}|~{3,})/;

/** A section break: a heading of any level up to `###`. */
interface Heading {
  line: number;
  level: number;
  name: string;
}

/** A heading's name: no backticks, no trailing `{#anchor}` or closing `#`s. */
export function headingName(raw: string): string {
  return raw
    .replace(/[ \t]+#+[ \t]*$/, '')
    .replace(/[ \t]*\{#[^}]*\}[ \t]*$/, '')
    .replace(/`/g, '')
    .trim();
}

function fenceClose(fence: string): RegExp {
  return new RegExp(`^ {0,3}${fence[0] === '`' ? '`' : '~'}{${fence.length},}[ \\t]*$`);
}

/**
 * Splits a reference page into its intro and its `##` / `###` entries, as the
 * app bundles it. Headings inside fenced code blocks are left as code.
 */
export function parseReferencePage(markdown: string): ParsedReferencePage {
  const lines = markdown.split(/\r?\n/);
  const headings: Heading[] = [];
  let fence: string | undefined;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!;
    if (fence) {
      if (fenceClose(fence).test(line)) fence = undefined;
      continue;
    }
    const open = FENCE_RE.exec(line);
    if (open) {
      fence = open[1]!;
      continue;
    }
    const match = HEADING_RE.exec(line);
    if (!match) continue;
    const level = match[1]!.length;
    if (level > 3) continue;
    headings.push({ line: i, level, name: headingName(match[2]!) });
  }

  const entryHeadings = headings.filter(heading => heading.level >= 2);
  const firstEntry = entryHeadings[0]?.line ?? lines.length;

  const entries = entryHeadings.map(heading => {
    const at = headings.indexOf(heading);
    // The next heading of this level or higher; a `##` entry holds its `###` entries.
    const next = headings.slice(at + 1).find(later => later.level <= heading.level);
    const end = next ? next.line : lines.length;
    return {
      name: heading.name,
      level: heading.level as 2 | 3,
      body: lines.slice(heading.line, end).join('\n').trimEnd(),
    };
  });

  return { intro: introText(lines.slice(0, firstEntry)), entries };
}

/** The intro: before the first entry, without leading comments or a `#` title. */
function introText(lines: string[]): string {
  let start = 0;
  while (
    start < lines.length &&
    (lines[start]!.trim() === '' || /^<!--[\s\S]*-->$/.test(lines[start]!.trim()))
  ) {
    start++;
  }
  if (start < lines.length && /^#[ \t]+/.test(lines[start]!)) start++;
  return lines.slice(start).join('\n').trim();
}

/** An entry name without its arguments, e.g. `jupyter.table` for a call signature. */
function calleeName(name: string): string {
  const at = name.indexOf('(');
  return (at < 0 ? name : name.slice(0, at)).trim();
}

/** An entry name without a leading `jupyter.` or `device.` namespace. */
function bareName(name: string): string {
  return name.replace(/^(?:jupyter|device)\./, '');
}

function unique(values: readonly string[]): string[] {
  return [...new Set(values)];
}

/** The forms an entry name matches as: with and without its arguments and namespace. */
function nameForms(name: string): string[] {
  return unique([name, calleeName(name), bareName(name), bareName(calleeName(name))]);
}

/** The forms a query matches as: as written, and without an argument list. */
function queryForms(query: string): string[] {
  return unique([query, calleeName(query)]);
}

/**
 * How well `query` matches `name`, lower is better: exact (0),
 * case-insensitive (1), then a case-insensitive prefix (2). A query without
 * the namespace matches an entry that has one, so `table` finds
 * `jupyter.table(value, options?)`.
 */
function matchTier(query: string, name: string): 0 | 1 | 2 | undefined {
  const queries = queryForms(query);
  const names = nameForms(name);
  if (queries.some(q => names.some(n => q === n))) return 0;
  const loweredQueries = queries.map(q => q.toLowerCase());
  const loweredNames = names.map(n => n.toLowerCase());
  if (loweredQueries.some(q => loweredNames.some(n => q === n))) return 1;
  if (loweredQueries.some(q => loweredNames.some(n => n.startsWith(q)))) return 2;
  return undefined;
}

/** Each entry's `##` parent: the nearest `##` entry before a `###` one. */
function parentsOf(entries: readonly ReferenceEntry[]): Map<ReferenceEntry, string> {
  const parents = new Map<ReferenceEntry, string>();
  let parent: string | undefined;
  for (const entry of entries) {
    if (entry.level === 2) parent = entry.name;
    else if (parent !== undefined) parents.set(entry, parent);
  }
  return parents;
}

/** The entries that match best on a page, and the tier they matched at. */
interface BestMatch {
  tier: 0 | 1 | 2;
  matches: ReferenceEntry[];
}

/**
 * The entries that match best on their page, at the winning tier. A query
 * written `Parent > Child`, as the index and an ambiguous answer print it,
 * matches the child under that parent only, so entries that share a name
 * (the device page's several `Properties`) can each be read.
 */
function bestMatch(entries: readonly ReferenceEntry[], query: string): BestMatch | undefined {
  const parents = parentsOf(entries);
  const split = query.split(' > ');
  const parentQuery = split.length === 2 ? split[0]!.trim() : undefined;
  const childQuery = split.length === 2 ? split[1]!.trim() : query;
  let best: 0 | 1 | 2 | undefined;
  let matches: ReferenceEntry[] = [];
  for (const entry of entries) {
    if (parentQuery !== undefined) {
      // The parent is named in full (any case), as the index prints it.
      const parent = parents.get(entry);
      const tier = parent === undefined ? undefined : matchTier(parentQuery, parent);
      if (tier === undefined || tier > 1) continue;
    }
    const tier = matchTier(childQuery, entry.name);
    if (tier === undefined) continue;
    if (best === undefined || tier < best) {
      best = tier;
      matches = [entry];
    } else if (tier === best) {
      matches.push(entry);
    }
  }
  return best === undefined ? undefined : { tier: best, matches };
}

function names(entries: readonly ReferenceEntry[]): string {
  return entries.map(entry => entry.name).join(', ');
}

/** `parent > child` for a `###` entry under its `##`, else the name. */
function nestedNames(entries: readonly ReferenceEntry[]): string[] {
  const out: string[] = [];
  let parent: string | undefined;
  for (const entry of entries) {
    if (entry.level === 2) {
      parent = entry.name;
      out.push(entry.name);
    } else {
      out.push(parent ? `${parent} > ${entry.name}` : entry.name);
    }
  }
  return out;
}

/** The names for the no-argument index: nested when short, else flat. */
export function entryNamesLine(entries: readonly ReferenceEntry[]): string {
  const nested = nestedNames(entries).join(', ');
  return nested.length <= MAX_NESTED_NAMES ? nested : names(entries);
}

interface ParsedPage {
  page: ReferencePage;
  intro: string;
  entries: ReferenceEntry[];
}

function parsedPages(pages: readonly ReferencePage[]): ParsedPage[] {
  return pages.map(page => ({ page, ...parseReferencePage(page.markdown) }));
}

/** The no-argument answer: every page with its entries, then how to read one. */
export function referenceIndex(pages: readonly ParsedPage[]): string {
  const body = pages
    .map(({ page, entries }) =>
      [
        `${page.id}: ${page.title} (${page.packageName} ${page.packageVersion})`,
        entryNamesLine(entries),
      ].join('\n'),
    )
    .join('\n\n');
  return `${clip(body, MAX_LIST)}\n\n${READ_ENTRY}`;
}

/**
 * A page's intro and its entry names, `###` entries indented. The intro is
 * cut first, so a long intro (the device page's is 20 KB) never pushes the
 * entry list out of the answer.
 */
function pageAnswer({ intro, entries }: ParsedPage): string {
  const list = clip(
    entries.map(entry => (entry.level === 3 ? `  ${entry.name}` : entry.name)).join('\n'),
    MAX_LIST,
  );
  const cut = intro.length > MAX_INTRO;
  const head = clip(intro, MAX_INTRO);
  const body = head ? `${head}\n\nEntries:\n${list}` : `Entries:\n${list}`;
  return cut ? `${body}\n\n${READ_SINGLE}` : body;
}

/**
 * An entry's section, clipped. A clipped `##` entry that holds `###` entries
 * says they can be read one at a time.
 */
function entryAnswer(entries: readonly ReferenceEntry[], entry: ReferenceEntry): string {
  const clipped = clip(entry.body);
  if (entry.body.length <= MAX_TEXT || entry.level !== 2) return clipped;
  const next = entries[entries.indexOf(entry) + 1];
  return next?.level === 3 ? `${clipped}\n\n${READ_SINGLE}` : clipped;
}

/** The close matches for a failed lookup: names containing `query`, or the first ten. */
function noEntry(where: string, query: string, all: readonly ReferenceEntry[]): string {
  const lowered = query.toLowerCase();
  const close = all
    .filter(entry => entry.name.toLowerCase().includes(lowered))
    .slice(0, 5)
    .map(entry => entry.name);
  if (close.length > 0) {
    return `No entry "${query}" on ${where}. Close matches: ${close.join(', ')}`;
  }
  return `No entry "${query}" on ${where}. Entries: ${all
    .slice(0, 10)
    .map(entry => entry.name)
    .join(', ')}`;
}

/** Matches as the agent can pass them back: `Parent > Child` where names repeat. */
function matchNames(all: readonly ReferenceEntry[], matches: readonly ReferenceEntry[]): string {
  const parents = parentsOf(all);
  const repeated = new Set(
    matches.map(entry => entry.name).filter((name, i, list) => list.indexOf(name) !== i),
  );
  return matches
    .map(entry => {
      const parent = parents.get(entry);
      return repeated.has(entry.name) && parent ? `${parent} > ${entry.name}` : entry.name;
    })
    .join(', ');
}

function ambiguous(
  query: string,
  all: readonly ReferenceEntry[],
  matches: readonly ReferenceEntry[],
): string {
  return `"${query}" matches several entries: ${matchNames(all, matches)}. Pass one of them.`;
}

/** The preamble line announcing the reference, when this build bundles it. */
export function referencePreamble(pages: readonly ReferencePage[]): string | undefined {
  if (pages.length === 0) return undefined;
  const ids = pages.map(page => page.id);
  const listed = ids.length === 1 ? ids[0]! : `${ids.slice(0, -1).join(', ')} and ${ids.at(-1)}`;
  return `API reference: reference_read has the full ${listed} APIs (pages: ${ids.join(', ')}).`;
}

/** The read-only `reference_read` tool (#1158). */
export function createReferenceTool(pages: readonly ReferencePage[] = []) {
  const parsed = parsedPages(pages);

  return defineTool({
    name: 'reference_read',
    description:
      'Read the bundled API reference for what notebook cells can call: the `jupyter` helpers ' +
      '(display, table, sql, chart, widget, params, result, host, prompt, ...), widgets and comms, ' +
      'and `device`, matching the versions this app ships. No arguments lists the pages and their ' +
      "entries; `page` gives a page's intro and entry list; `page` and `entry` give one entry in " +
      "full. Look an entry up before using a helper you aren't sure of.",
    parameters: obj({ page: opt(str()), entry: opt(str()) }),
    replay: 'safe',
    execute: async args => {
      if (parsed.length === 0) return fail(NOT_BUNDLED);
      const ids = parsed.map(candidate => candidate.page.id);

      if (args.page === undefined && args.entry === undefined) {
        return text(referenceIndex(parsed));
      }

      if (args.page === undefined) {
        const entry = args.entry!;
        const hits = parsed.flatMap(candidate => {
          const best = bestMatch(candidate.entries, entry);
          return best ? [{ candidate, ...best }] : [];
        });
        if (hits.length === 0) {
          return fail(`No entry "${entry}" in the API reference. Pages: ${ids.join(', ')}.`);
        }
        // A page that matches only as a prefix gives way to one that matches better.
        const lowest = Math.min(...hits.map(hit => hit.tier));
        const top = hits.filter(hit => hit.tier === lowest);
        if (top.length > 1) {
          const pairs = top.map(
            hit => `${hit.candidate.page.id}: ${matchNames(hit.candidate.entries, hit.matches)}`,
          );
          return fail(
            `"${entry}" matches entries on several pages. Pass page and entry: ${pairs.join('; ')}.`,
          );
        }
        const hit = top[0]!;
        if (hit.matches.length > 1) {
          return fail(ambiguous(entry, hit.candidate.entries, hit.matches));
        }
        return text(entryAnswer(hit.candidate.entries, hit.matches[0]!));
      }

      const found = parsed.find(candidate => candidate.page.id === args.page);
      if (!found) return fail(`No reference page "${args.page}". Pages: ${ids.join(', ')}.`);

      if (args.entry === undefined) return text(pageAnswer(found));

      const matches = bestMatch(found.entries, args.entry)?.matches ?? [];
      if (matches.length > 1) return fail(ambiguous(args.entry, found.entries, matches));
      if (matches.length === 0) return fail(noEntry(found.page.id, args.entry, found.entries));
      return text(entryAnswer(found.entries, matches[0]!));
    },
  });
}

export { NOT_BUNDLED };
