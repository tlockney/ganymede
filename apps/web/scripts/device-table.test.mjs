// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { SUPPORT } from '@tlockney/ganymede-device';
import { slugify as referenceSlugify } from '../packages/device/scripts/reference.ts';
import {
  END_MARKER,
  REFERENCE_URL,
  START_MARKER,
  methodLinker,
  referenceAnchors,
  renderTable,
  slugify,
} from './device-table.mjs';

const deviceDoc = readFileSync(new URL('../docs/device.md', import.meta.url), 'utf8');
const referenceDoc = readFileSync(
  new URL('../packages/device/docs/reference.md', import.meta.url),
  'utf8',
);

describe('referenceAnchors', () => {
  it('extracts VitePress slugs from device method headings and ignores code blocks and non-device headings', () => {
    const md = [
      '## `device`',
      '### `device.info(options?)`',
      '```md',
      '### `device.fake(x)`',
      '```',
      '~~~ts',
      '### `device.alsoFake(y)`',
      '~~~',
      '### `device.ui.actionSheet(title, options, sheetOptions?)`',
      '### `player.play(options?)`',
      '### `CallOptions`',
    ].join('\n');

    const anchors = referenceAnchors(md);
    expect([...anchors.entries()]).toEqual([
      ['info', 'device-info-options'],
      ['ui.actionSheet', 'device-ui-actionsheet-title-options-sheetoptions'],
    ]);
  });

  it('ignores headings inside CRLF fenced code blocks and does not close fences on tab-indented delimiters', () => {
    const crlf = [
      '### `device.info(options?)`',
      '```md',
      '### `device.inCrlfFence(x)`',
      '```',
      '### `device.openURL(url, options?)`',
    ].join('\r\n');
    expect([...referenceAnchors(crlf).entries()]).toEqual([
      ['info', 'device-info-options'],
      ['openURL', 'device-openurl-url-options'],
    ]);

    const tabClose = [
      '### `device.info(options?)`',
      '```md',
      '\t```',
      '### `device.stillInFence(x)`',
      '```',
      '### `device.openURL(url, options?)`',
    ].join('\n');
    expect([...referenceAnchors(tabClose).entries()]).toEqual([
      ['info', 'device-info-options'],
      ['openURL', 'device-openurl-url-options'],
    ]);
  });

  it('rejects duplicate method headings', () => {
    const md = ['### `device.info(options?)`', '### `device.info(other?)`'].join('\n');
    expect(() => referenceAnchors(md)).toThrow(/duplicate heading for device\.info/);
  });

  it('matches packages/device/scripts/reference.ts slugify and its generated index links', () => {
    const anchors = referenceAnchors(referenceDoc);
    const indexLinks = new Map(
      [...referenceDoc.matchAll(/^\| \[`device\.([\w.]+)\([^)]*\)`\]\(#([^)]+)\) \|/gm)].map(
        ([, method, slug]) => [method, slug],
      ),
    );
    expect(anchors.size).toBeGreaterThan(0);
    expect(anchors).toEqual(indexLinks);

    for (const [, title] of referenceDoc.matchAll(/^#{2,3} (.+)$/gm)) {
      expect(slugify(title)).toBe(referenceSlugify(title));
    }
  });
});

describe('methodLinker', () => {
  it('throws when a SUPPORT method has no heading in reference.md', () => {
    const anchors = new Map([['info', 'device-info-options']]);
    expect(() =>
      methodLinker(anchors, {
        info: SUPPORT.info,
        openURL: SUPPORT.openURL,
      }),
    ).toThrow(/no reference heading.*openURL/);
  });

  it('links every SUPPORT method to a real heading anchor in packages/device/docs/reference.md', () => {
    const anchors = referenceAnchors(referenceDoc);
    const table = renderTable(referenceDoc);
    const rows = table.split('\n').filter(line => line.startsWith('| [`device.'));
    expect(rows).toHaveLength(Object.keys(SUPPORT).length);

    for (const [key, row] of Object.entries(SUPPORT)) {
      const slug = anchors.get(key);
      expect(slug, `missing anchor for ${key}`).toBeTruthy();
      expect(table).toContain(`| [\`device.${row.call}\`](${REFERENCE_URL}#${slug}) |`);
    }
  });
});

describe('docs/device.md method table links', () => {
  it('links every method in docs/device.md to an existing heading anchor in packages/device/docs/reference.md', () => {
    const from = deviceDoc.indexOf(START_MARKER);
    const to = deviceDoc.indexOf(END_MARKER);
    expect(from).toBeGreaterThanOrEqual(0);
    expect(to).toBeGreaterThan(from);

    const section = deviceDoc.slice(from + START_MARKER.length, to);
    const anchors = referenceAnchors(referenceDoc);
    const realSlugs = new Set(anchors.values());

    // Skip the Markdown header and separator rows; every remaining table row is a method.
    const tableRows = section
      .split('\n')
      .filter(line => line.startsWith('|'))
      .slice(2);
    expect(tableRows).toHaveLength(Object.keys(SUPPORT).length);

    const expectedPrefix = `${REFERENCE_URL}#`;
    const seenMethods = [];
    for (const row of tableRows) {
      const match = /^\| \[`device\.([\w.]+)\([^`]*\)`\]\(([^)]+)\)\s*\|/.exec(row);
      expect(match, `unlinked or malformed method row: ${row}`).not.toBeNull();
      const [, method, href] = match;
      expect(href.startsWith(expectedPrefix), `${method}: unexpected href ${href}`).toBe(true);
      const slug = href.slice(expectedPrefix.length);
      expect(realSlugs.has(slug), `${method}: #${slug} is not a heading in reference.md`).toBe(
        true,
      );
      expect(slug, `${method}: anchor does not match its own reference.md heading`).toBe(
        anchors.get(method),
      );
      seenMethods.push(method);
    }
    expect(seenMethods).toEqual(Object.keys(SUPPORT));
  });
});

describe('every cell-api/device link in docs/device.md', () => {
  // Inline link destinations into the reference, with an optional `<...>` wrapper and title.
  const linkPattern =
    /\]\(\s*<?(https:\/\/ganymede-server\.com\/docs\/cell-api\/device[^)\s>]*)>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)/g;

  it('points at a heading in packages/device/docs/reference.md, so a renamed method fails', () => {
    const slugs = new Set(referenceAnchors(referenceDoc).values());
    const hrefs = [...deviceDoc.matchAll(linkPattern)].map(m => m[1]);
    // Any cell-api/device text the pattern did not capture is a link it can't check.
    expect(
      hrefs.length,
      'a cell-api/device reference is not a plain [text](url) link (title, <...>, or bare URL)',
    ).toBe(deviceDoc.split('cell-api/device').length - 1);
    for (const href of hrefs) {
      const [base, slug] = href.split('#');
      expect(base, `${href}: not the reference page`).toBe(REFERENCE_URL);
      if (slug === undefined) continue;
      expect(slugs.has(slug), `${href}: #${slug} is not a heading in reference.md`).toBe(true);
    }
  });

  it('links the first mention of each device.* method in every section of the prose', () => {
    const from = deviceDoc.indexOf(START_MARKER);
    const to = deviceDoc.indexOf(END_MARKER);
    const prose = deviceDoc.slice(0, from) + '\n' + deviceDoc.slice(to + END_MARKER.length);
    const unlinked = [];
    let seen = new Set();
    let fence = null;
    for (const line of prose.split(/\r?\n/)) {
      const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line);
      if (fence) {
        if (marker && marker[1][0] === fence[0] && marker[1].length >= fence.length) fence = null;
        continue;
      }
      if (marker && !(marker[1][0] === '`' && marker[2].includes('`'))) {
        fence = marker[1];
        continue;
      }
      if (/^#{1,6} /.test(line)) seen = new Set();
      // A method named with or without its call parentheses
      // (`device.photos.save(...)`, `device.photos.save`); a namespace
      // (`device.contacts`) is no SUPPORT key, so it is left out.
      for (const span of line.matchAll(/`([^`]+)`/g)) {
        const call = /^device\.([\w.]+?)(?:\(|$)/.exec(span[1]);
        if (!call || !(call[1] in SUPPORT) || seen.has(call[1])) continue;
        seen.add(call[1]);
        const linked =
          line[span.index - 1] === '[' && line.startsWith('](', span.index + span[0].length);
        if (!linked) unlinked.push(`device.${call[1]}: ${line.trim()}`);
      }
    }
    expect(unlinked, 'first mention in a section is not linked to the reference').toEqual([]);
  });
});
