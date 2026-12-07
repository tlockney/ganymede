import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  filterReferenceIndex,
  loadReferenceIndex,
  ReferenceIndexUnreachable,
  normalizeReferenceText,
  parseReferenceIndex,
  resetReferenceIndexForTests,
  type ReferenceIndexPage,
} from './reference-index';

const page = (id: string, label: string, titles: string[]): ReferenceIndexPage => ({
  id,
  label,
  title: `${label} reference`,
  packageName: '@scope/pkg',
  packageVersion: '1.2.3',
  entries: titles.map((title, i) => ({ title, anchor: `${id}-${i}`, level: i % 2 ? 3 : 2 })),
});

const PAGES = [
  page('jupyter', 'jupyter', ['jupyter', 'jupyter.display(obj)', 'Résumé']),
  page('host', 'Host API', ['host.notebooks.run(path)', 'host.files.read(path)']),
];

afterEach(() => {
  resetReferenceIndexForTests();
  vi.unstubAllGlobals();
});

describe('parseReferenceIndex (#1178)', () => {
  it('reads the pages and their entries as the build writes them', () => {
    expect(
      parseReferenceIndex({
        pages: [
          {
            id: 'a',
            label: 'A',
            title: 'A ref',
            packageName: 'p',
            packageVersion: '1.0.0',
            entries: [{ title: 'T', anchor: 't', level: 3 }],
          },
        ],
      }),
    ).toEqual({
      pages: [
        {
          id: 'a',
          label: 'A',
          title: 'A ref',
          packageName: 'p',
          packageVersion: '1.0.0',
          entries: [{ title: 'T', anchor: 't', level: 3 }],
        },
      ],
    });
  });

  it('refuses anything that is not an index', () => {
    expect(parseReferenceIndex(null)).toBeNull();
    expect(parseReferenceIndex('<html>')).toBeNull();
    expect(parseReferenceIndex({})).toBeNull();
    expect(parseReferenceIndex({ pages: [{ id: 1 }] })).toBeNull();
    expect(
      parseReferenceIndex({
        pages: [{ id: 'a', label: 'A', entries: [{ title: 1, anchor: 'x' }] }],
      }),
    ).toBeNull();
  });
});

describe('filterReferenceIndex (#1178, as ReferenceIndex.filtered)', () => {
  it('keeps every page for an empty query', () => {
    expect(filterReferenceIndex(PAGES, '')).toEqual(PAGES);
    expect(filterReferenceIndex(PAGES, '  . ')).toEqual(PAGES);
  });

  it('folds case, accents, spaces and dots', () => {
    expect(normalizeReferenceText(' Résumé.X ')).toBe('resumex');
    const found = filterReferenceIndex(PAGES, 'host notebooks');
    expect(found.map(p => p.id)).toEqual(['host']);
    expect(found[0]!.entries.map(e => e.title)).toEqual(['host.notebooks.run(path)']);
    expect(filterReferenceIndex(PAGES, 'RESUME')[0]!.entries.map(e => e.title)).toEqual(['Résumé']);
  });

  it('a page whose label matches keeps all its entries', () => {
    const found = filterReferenceIndex(PAGES, 'host api');
    expect(found).toHaveLength(1);
    expect(found[0]!.entries).toHaveLength(2);
  });

  it('a page whose entries match shows only those, and none when nothing matches', () => {
    const found = filterReferenceIndex(PAGES, 'display');
    expect(found.map(p => [p.id, p.entries.map(e => e.title)])).toEqual([
      ['jupyter', ['jupyter.display(obj)']],
    ]);
    expect(filterReferenceIndex(PAGES, 'zzz')).toEqual([]);
  });
});

describe('loadReferenceIndex (#1178)', () => {
  it('fetches reference-index.json beside the page, once', async () => {
    const fetchMock = vi.fn(async () => new Response(JSON.stringify({ pages: PAGES })));
    vi.stubGlobal('fetch', fetchMock);
    const first = await loadReferenceIndex();
    expect(first?.pages.map(p => p.id)).toEqual(['jupyter', 'host']);
    await loadReferenceIndex();
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const url = (fetchMock.mock.calls[0] as unknown as [URL])[0];
    expect(String(url)).toMatch(/\/reference-index\.json$/);
  });

  it('is null when the build has none, and asks again next time', async () => {
    const fetchMock = vi.fn(async () => new Response('not found', { status: 404 }));
    vi.stubGlobal('fetch', fetchMock);
    expect(await loadReferenceIndex()).toBeNull();
    expect(await loadReferenceIndex()).toBeNull();
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it('is null for a page that is not JSON', async () => {
    vi.stubGlobal('fetch', async () => new Response('<!doctype html>'));
    expect(await loadReferenceIndex()).toBeNull();
  });

  it('rejects when it can’t be reached, and asks again next time', async () => {
    const fetchMock = vi
      .fn()
      .mockRejectedValueOnce(new TypeError('offline'))
      .mockResolvedValueOnce(new Response('down', { status: 503 }))
      .mockResolvedValue(new Response(JSON.stringify({ pages: PAGES })));
    vi.stubGlobal('fetch', fetchMock);
    await expect(loadReferenceIndex()).rejects.toBeInstanceOf(ReferenceIndexUnreachable);
    await expect(loadReferenceIndex()).rejects.toBeInstanceOf(ReferenceIndexUnreachable);
    expect((await loadReferenceIndex())?.pages).toHaveLength(2);
    expect(fetchMock).toHaveBeenCalledTimes(3);
  });
});
