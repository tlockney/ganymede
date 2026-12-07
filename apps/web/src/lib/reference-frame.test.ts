import { describe, expect, it } from 'vitest';
import {
  MAX_EXAMPLE_BYTES,
  isTypeScriptLanguage,
  pageLabel,
  parseFrameMessage,
  referenceUrl,
} from './reference-frame';

const insert = (over: Record<string, unknown> = {}) => ({
  type: 'ganymede-reference-example',
  action: 'insert',
  code: 'go()',
  language: 'typescript',
  ...over,
});

describe('referenceUrl (#1178)', () => {
  it('is reference.html beside the app, with the page, the scheme and the anchor', () => {
    expect(referenceUrl({ page: 'jupyter', anchor: 'jupyter-display' }, 'dark')).toBe(
      'reference.html?page=jupyter&theme=dark#jupyter-display',
    );
    expect(referenceUrl({ page: 'host' }, 'light')).toBe('reference.html?page=host&theme=light');
    expect(referenceUrl({}, 'light')).toBe('reference.html?theme=light');
  });

  it('escapes what it was given', () => {
    expect(referenceUrl({ page: 'a b&c', anchor: 'x y#z' }, 'light')).toBe(
      'reference.html?page=a+b%26c&theme=light#x%20y%23z',
    );
  });
});

describe('parseFrameMessage (#1178)', () => {
  it('takes an example message of the right shape', () => {
    expect(parseFrameMessage(insert())).toEqual({
      type: 'example',
      action: 'insert',
      code: 'go()',
      language: 'typescript',
    });
    expect(parseFrameMessage(insert({ action: 'copy' }))).toMatchObject({ action: 'copy' });
  });

  it('takes the page message', () => {
    expect(parseFrameMessage({ type: 'ganymede-reference-page', page: 'host' })).toEqual({
      type: 'page',
      page: 'host',
    });
  });

  it('refuses the wrong shape', () => {
    for (const data of [
      null,
      'insert',
      42,
      {},
      insert({ type: 'other' }),
      insert({ action: 'delete' }),
      insert({ action: undefined }),
      insert({ code: 3 }),
      insert({ code: '' }),
      insert({ language: null }),
      insert({ language: 'x'.repeat(41) }),
      { type: 'ganymede-reference-page' },
      { type: 'ganymede-reference-page', page: 5 },
    ]) {
      expect(parseFrameMessage(data), JSON.stringify(data)).toBeNull();
    }
  });

  it('refuses code past 100 KB, counting bytes as the apps do', () => {
    expect(parseFrameMessage(insert({ code: 'a'.repeat(MAX_EXAMPLE_BYTES) }))).not.toBeNull();
    expect(parseFrameMessage(insert({ code: 'a'.repeat(MAX_EXAMPLE_BYTES + 1) }))).toBeNull();
    // 3 bytes each: under the cap in characters, over it in bytes.
    expect(
      parseFrameMessage(insert({ code: '€'.repeat(Math.floor(MAX_EXAMPLE_BYTES / 3)) })),
    ).not.toBeNull();
    expect(
      parseFrameMessage(insert({ code: '€'.repeat(Math.floor(MAX_EXAMPLE_BYTES / 3) + 1) })),
    ).toBeNull();
  });
});

describe('isTypeScriptLanguage and pageLabel (#1178)', () => {
  it('accepts typescript and ts, trimmed and lower-cased, as the apps do', () => {
    for (const l of ['typescript', 'TypeScript', ' ts ', 'TS'])
      expect(isTypeScriptLanguage(l)).toBe(true);
    for (const l of ['python', 'javascript', '', null, undefined]) {
      expect(isTypeScriptLanguage(l)).toBe(false);
    }
  });

  it('names a page from the index, the first with none given, else the id', () => {
    const index = {
      pages: [
        { id: 'a', label: 'Alpha', title: '', packageName: '', packageVersion: '', entries: [] },
        { id: 'b', label: 'Beta', title: '', packageName: '', packageVersion: '', entries: [] },
      ],
    };
    expect(pageLabel(index, 'b')).toBe('Beta');
    expect(pageLabel(index, undefined)).toBe('Alpha');
    expect(pageLabel(index, 'zzz')).toBe('zzz');
    expect(pageLabel(undefined, 'b')).toBe('b');
    expect(pageLabel(undefined, undefined)).toBe('');
  });
});
