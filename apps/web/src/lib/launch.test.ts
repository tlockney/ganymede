import { describe, expect, it } from 'vitest';
import {
  clean,
  hasDotSegment,
  readLaunch,
  titleFor,
  withDir,
  withOpen,
  launchMove,
  unheardMoves,
} from './launch';

describe('readLaunch', () => {
  it('opens nothing by default, at the root', () => {
    expect(readLaunch('')).toEqual({ dir: '' });
    expect(readLaunch('?token=abc')).toEqual({ dir: '' });
  });

  it('opens a notebook in its own folder', () => {
    expect(readLaunch('?open=work/moons/Orbits.ipynb')).toEqual({
      open: 'work/moons/Orbits.ipynb',
      dir: 'work/moons',
    });
    expect(readLaunch('?open=Orbits.ipynb')).toEqual({ open: 'Orbits.ipynb', dir: '' });
  });

  it('reads a console tab’s session, in lower case, only beside console=duckdb (#735)', () => {
    const id = '0F8FAD5B-D9CB-469F-A165-70867728950E';
    expect(readLaunch(`?dir=a&console=duckdb&session=${id}`)).toEqual({
      dir: 'a',
      console: 'duckdb',
      session: id.toLowerCase(),
    });
    expect(readLaunch('?console=duckdb&session=not-an-id')).toEqual({ dir: '', console: 'duckdb' });
    expect(readLaunch(`?dir=a&session=${id}`)).toEqual({ dir: 'a' });
  });

  it('opens the DuckDB console on a folder with console=duckdb (#729)', () => {
    expect(readLaunch('?dir=/Users/me/work&console=duckdb')).toEqual({
      dir: 'Users/me/work',
      console: 'duckdb',
    });
    expect(readLaunch('?console=duckdb')).toEqual({ dir: '', console: 'duckdb' });
    // No other console, and none beside a notebook.
    expect(readLaunch('?dir=a&console=sql')).toEqual({ dir: 'a' });
    expect(readLaunch('?open=a/b.ipynb&console=duckdb')).toEqual({ open: 'a/b.ipynb', dir: 'a' });
  });

  it('drops leading and trailing slashes from absolute paths', () => {
    expect(readLaunch('?open=%2FUsers%2Fme%2FOrbits.ipynb')).toEqual({
      open: 'Users/me/Orbits.ipynb',
      dir: 'Users/me',
    });
    expect(readLaunch('?dir=/Users/me/notes/')).toEqual({ dir: 'Users/me/notes' });
  });

  it('collapses repeated slashes, so the path matches the sidebar', () => {
    expect(readLaunch('?open=/Users//me///Orbits.ipynb')).toEqual({
      open: 'Users/me/Orbits.ipynb',
      dir: 'Users/me',
    });
  });

  it('takes the folder from dir when given', () => {
    expect(readLaunch('?open=a/b.ipynb&dir=a/c')).toEqual({ open: 'a/b.ipynb', dir: 'a/c' });
    expect(readLaunch('?open=a/b.ipynb&dir=')).toEqual({ open: 'a/b.ipynb', dir: '' });
  });

  it('decodes spaces and other characters', () => {
    expect(readLaunch('?open=My%20Notes%2FMoons%20%26%20rings.ipynb').open).toBe(
      'My Notes/Moons & rings.ipynb',
    );
  });
});

describe('titleFor on a machine (#701)', () => {
  it('names the machine on a notebook’s title and when none is open', () => {
    expect(titleFor('a/Orbits.ipynb', 'm4mini')).toBe('Orbits · m4mini');
    expect(titleFor(undefined, 'm4mini')).toBe('m4mini');
    expect(titleFor('a/Orbits.ipynb')).toBe('Orbits');
  });
});

describe('titleFor', () => {
  it("is the notebook's name, or the app's", () => {
    expect(titleFor('a/Orbits.ipynb')).toBe('Orbits');
    expect(titleFor(undefined)).toBe('Ganymede');
  });
});

describe('withOpen', () => {
  it('sets or removes open and keeps the rest', () => {
    expect(withOpen('?x=1', 'a/b c.ipynb')).toBe('?x=1&open=a%2Fb+c.ipynb');
    expect(readLaunch(withOpen('', 'a/b c.ipynb')).open).toBe('a/b c.ipynb');
    expect(withOpen('?open=a.ipynb&x=1', undefined)).toBe('?x=1');
    expect(withOpen('?open=a.ipynb', undefined)).toBe('');
  });
});

describe('withDir', () => {
  it('keeps the folder for a reload, unless the page would start there anyway', () => {
    expect(withDir('', 'Users/me')).toBe('?dir=Users%2Fme');
    expect(readLaunch(withDir('?x=1', 'a b/c')).dir).toBe('a b/c');
    expect(withDir('?dir=Users%2Fme', '')).toBe('');
    // The open notebook's folder is the default.
    expect(withDir('?open=a%2Fb.ipynb&dir=x', 'a')).toBe('?open=a%2Fb.ipynb');
    // The root, with a notebook open elsewhere, has to be said.
    expect(readLaunch(withDir('?open=a%2Fb.ipynb', '')).dir).toBe('');
  });
});

describe('paths that climb out (#740)', () => {
  it('are no path', () => {
    for (const bad of ['../x', 'a/../../x', './a', 'a/..', '..', 'a/%2e%2E/b', 'a\\..\\b']) {
      expect(hasDotSegment(bad), bad).toBe(true);
      expect(clean(bad), bad).toBe('');
    }
  });

  it('leave ordinary names alone', () => {
    for (const ok of ['a/..b/c.d', '.hidden/x', 'a...b', 'Users/me/a.ipynb', '']) {
      expect(hasDotSegment(ok), ok).toBe(false);
    }
    expect(clean('/Users//me/a.ipynb/')).toBe('Users/me/a.ipynb');
  });

  it('are not read from open= or dir=', () => {
    expect(readLaunch('?open=../../a.ipynb&dir=../x')).toEqual({ dir: '' });
  });
});

describe('launchMove (#1224)', () => {
  const moved = { from: '/old/a.ipynb', to: '/b/a.ipynb' };

  it('is the old path when `to` is the notebook that opens', () => {
    expect(launchMove(moved, 'b/a.ipynb')).toEqual({ from: 'old/a.ipynb' });
  });

  it('has the time the app gave (#1232)', () => {
    expect(launchMove({ ...moved, at: 1_766_000_000_125 }, 'b/a.ipynb')).toEqual({
      from: 'old/a.ipynb',
      at: 1_766_000_000_125,
    });
  });

  it.each([undefined, null, '1766000000125', NaN, Infinity])('has no time for at %s', at => {
    expect(launchMove({ ...moved, at }, 'b/a.ipynb')).toStrictEqual({ from: 'old/a.ipynb' });
  });

  it.each([
    ['another notebook opens', moved, 'b/c.ipynb'],
    ['nothing opens', moved, undefined],
    ['nothing moved', undefined, 'b/a.ipynb'],
    ['the paths are the same', { from: 'a.ipynb', to: 'a.ipynb' }, 'a.ipynb'],
    ['a path climbs out', { from: '../a.ipynb', to: 'b.ipynb' }, 'b.ipynb'],
    ['it is no move', { from: 1, to: 'b.ipynb' }, 'b.ipynb'],
  ])('is nothing when %s', (_, global, open) => {
    expect(launchMove(global, open)).toBeUndefined();
  });
});

describe('unheardMoves (#1232)', () => {
  it('reads renames and trashes in the order given, with clean paths', () => {
    expect(
      unheardMoves([
        { id: '1', from: '/a.ipynb', to: 'b.ipynb/', at: 2 },
        { id: '2', from: 'dir//sub', to: null, at: 1 },
      ]),
    ).toEqual([
      { id: '1', from: 'a.ipynb', to: 'b.ipynb', at: 2 },
      { id: '2', from: 'dir/sub', to: null, at: 1 },
    ]);
  });

  it.each([
    ['a from with a dot segment', { id: 'i', from: 'a/../b', to: 'c', at: 1 }],
    ['a to with a dot segment', { id: 'i', from: 'a', to: 'b/%2e%2e/c', at: 1 }],
    ['an empty from', { id: 'i', from: '/', to: 'c', at: 1 }],
    // Not a trash: its `to` is no path.
    ['an empty to', { id: 'i', from: 'a', to: '', at: 1 }],
    ['no to', { id: 'i', from: 'a', at: 1 }],
    ['a to that isn’t a string', { id: 'i', from: 'a', to: 3, at: 1 }],
    ['one path', { id: 'i', from: 'a', to: '/a', at: 1 }],
    ['no at', { id: 'i', from: 'a', to: 'b' }],
    ['an at that isn’t finite', { id: 'i', from: 'a', to: 'b', at: Infinity }],
    ['an at that isn’t a number', { id: 'i', from: 'a', to: 'b', at: '1' }],
    ['no id', { from: 'a', to: 'b', at: 1 }],
    ['an empty id', { id: '', from: 'a', to: 'b', at: 1 }],
    ['an id that isn’t a string', { id: 1, from: 'a', to: 'b', at: 1 }],
    ['no entry at all', null],
  ])('leaves out %s', (_, move) => {
    const kept = { id: 'k', from: 'x', to: 'y', at: 1 };
    expect(unheardMoves([move, kept])).toEqual([kept]);
  });

  it.each([
    ['nothing', undefined],
    ['null', null],
    ['a string', 'b1'],
    ['an object', { moves: [] }],
  ])('is empty for %s', (_, value) => {
    expect(unheardMoves(value)).toEqual([]);
  });
});
