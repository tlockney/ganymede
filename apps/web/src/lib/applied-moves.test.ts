import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  MAX_APPLIED_MOVES,
  isMoveApplied,
  markMoveApplied,
  resetAppliedMovesForTests,
} from './applied-moves';

const KEY = 'ganymede-ui:applied-moves';

beforeEach(() => resetAppliedMovesForTests());
afterEach(() => vi.restoreAllMocks());

describe('applied moves (#1232)', () => {
  it('knows what it marked, and what another page stored since', () => {
    expect(isMoveApplied('a')).toBe(false);
    markMoveApplied('a');
    expect(isMoveApplied('a')).toBe(true);
    expect(JSON.parse(localStorage.getItem(KEY)!)).toEqual(['a']);
    localStorage.setItem(KEY, JSON.stringify(['b']));
    expect(isMoveApplied('b')).toBe(true);
    // Another page's write doesn't take away what this one applied.
    expect(isMoveApplied('a')).toBe(true);
  });

  it('keeps the newest ids, more than the app’s 500', () => {
    expect(MAX_APPLIED_MOVES).toBe(1000);
    for (let i = 0; i <= MAX_APPLIED_MOVES; i++) markMoveApplied(`m${i}`);
    const ids = JSON.parse(localStorage.getItem(KEY)!) as string[];
    expect(ids).toHaveLength(MAX_APPLIED_MOVES);
    expect(ids[0]).toBe('m1');
    expect(ids.at(-1)).toBe(`m${MAX_APPLIED_MOVES}`);
  });

  it.each(['not json', '{}', 'null', '"a"', '[1, null]'])('reads %s as none', raw => {
    localStorage.setItem(KEY, raw);
    expect(isMoveApplied('a')).toBe(false);
    markMoveApplied('a');
    expect(JSON.parse(localStorage.getItem(KEY)!)).toEqual(['a']);
  });

  it('throws nothing when storage is refused, and remembers for this page', () => {
    const refuse = () => {
      throw new DOMException('refused', 'SecurityError');
    };
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(refuse);
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(refuse);
    expect(isMoveApplied('a')).toBe(false);
    markMoveApplied('a');
    expect(isMoveApplied('a')).toBe(true);
  });
});
