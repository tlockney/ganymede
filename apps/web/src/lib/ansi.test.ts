import { describe, expect, it } from 'vitest';
import { hasAnsi, parseAnsi, stripAnsi } from './ansi';

const E = '\u001b';

describe('parseAnsi', () => {
  it('returns text without escapes unchanged as one run', () => {
    expect(parseAnsi('plain { a: 1 }\n')).toEqual([{ text: 'plain { a: 1 }\n' }]);
    expect(parseAnsi('')).toEqual([]);
  });

  it('parses the issue example line', () => {
    const line = `{ name: ${E}[32m'Io'${E}[39m, radiusKm: ${E}[33m1821.6${E}[39m }`;
    expect(parseAnsi(line)).toEqual([
      { text: '{ name: ' },
      { text: "'Io'", fg: { index: 2 } },
      { text: ', radiusKm: ' },
      { text: '1821.6', fg: { index: 3 } },
      { text: ' }' },
    ]);
    expect(stripAnsi(line)).toBe("{ name: 'Io', radiusKm: 1821.6 }");
  });

  it('maps basic, bright and background colors to indexes', () => {
    expect(parseAnsi(`${E}[31mr${E}[92mg${E}[44mb${E}[105mm`)).toEqual([
      { text: 'r', fg: { index: 1 } },
      { text: 'g', fg: { index: 10 } },
      { text: 'b', fg: { index: 10 }, bg: { index: 4 } },
      { text: 'm', fg: { index: 10 }, bg: { index: 13 } },
    ]);
  });

  it('handles bold, dim, italic, underline and their resets', () => {
    expect(parseAnsi(`${E}[1ma${E}[2mb${E}[22mc${E}[3;4md${E}[23me${E}[24mf`)).toEqual([
      { text: 'a', bold: true },
      { text: 'b', bold: true, dim: true },
      { text: 'c' },
      { text: 'd', italic: true, underline: true },
      { text: 'e', underline: true },
      { text: 'f' },
    ]);
  });

  it('handles 256-color and truecolor, foreground and background', () => {
    expect(parseAnsi(`${E}[38;5;1ma${E}[38;5;196mb${E}[38;5;244mc${E}[48;5;21md`)).toEqual([
      { text: 'a', fg: { index: 1 } },
      { text: 'b', fg: { rgb: '#ff0000' } },
      { text: 'c', fg: { rgb: '#808080' } },
      { text: 'd', fg: { rgb: '#808080' }, bg: { rgb: '#0000ff' } },
    ]);
    expect(parseAnsi(`${E}[38;2;1;2;3;48;2;255;0;16mx`)).toEqual([
      { text: 'x', fg: { rgb: '#010203' }, bg: { rgb: '#ff0010' } },
    ]);
  });

  it('resets with 0, empty params, 39 and 49', () => {
    expect(parseAnsi(`${E}[1;31;42ma${E}[mb`)).toEqual([
      { text: 'a', bold: true, fg: { index: 1 }, bg: { index: 2 } },
      { text: 'b' },
    ]);
    expect(parseAnsi(`${E}[31;42ma${E}[39mb${E}[49mc${E}[0md`)).toEqual([
      { text: 'a', fg: { index: 1 }, bg: { index: 2 } },
      { text: 'b', bg: { index: 2 } },
      { text: 'cd' },
    ]);
  });

  it('keeps unclosed codes to the end and merges adjacent equal styles', () => {
    expect(parseAnsi(`${E}[31mred ${E}[31mstill ${E}[1mbold`)).toEqual([
      { text: 'red still ', fg: { index: 1 } },
      { text: 'bold', fg: { index: 1 }, bold: true },
    ]);
  });

  it('omits empty runs', () => {
    expect(parseAnsi(`${E}[31m${E}[32m${E}[0m`)).toEqual([]);
  });

  it('keeps the text after a CSI sequence that ends at a non-parameter byte', () => {
    expect(stripAnsi(`a${E}[31\nbc`)).toBe('a\nbc');
    expect(parseAnsi(`a${E}[31\nbc`)).toEqual([{ text: 'a\nbc' }]);
  });

  it('ignores malformed numbers safely', () => {
    expect(parseAnsi(`${E}[38;5;999mx${E}[38;2;1;2mx${E}[38;9mx`)).toEqual([{ text: 'xxx' }]);
    expect(parseAnsi(`${E}[99999999999;31mz`)).toEqual([{ text: 'z', fg: { index: 1 } }]);
  });

  it('drops other CSI sequences', () => {
    expect(parseAnsi(`a${E}[2Kb${E}[1Ac${E}[?25ld${E}[2;3He`)).toEqual([{ text: 'abcde' }]);
  });

  it('keeps hyperlink text and drops OSC sequences (BEL and ST terminated)', () => {
    expect(parseAnsi(`${E}]8;;https://x.test${E}\\link${E}]8;;${E}\\ after`)).toEqual([
      { text: 'link after' },
    ]);
    expect(parseAnsi(`${E}]0;title\u0007text`)).toEqual([{ text: 'text' }]);
  });

  it('drops only the introducer of an unterminated OSC and keeps the text after it', () => {
    expect(parseAnsi(`a${E}]x rest`)).toEqual([{ text: 'ax rest' }]);
    expect(parseAnsi(`ab${E}]8;;unterminated`)).toEqual([{ text: 'ab8;;unterminated' }]);
    // A terminated one still drops its parameters.
    expect(parseAnsi(`a${E}]0;title\u0007b`)).toEqual([{ text: 'ab' }]);
  });

  it('lets the second ESC of ESC ESC start a new sequence', () => {
    expect(parseAnsi(`a${E}${E}[31mb`)).toEqual([{ text: 'a' }, { text: 'b', fg: { index: 1 } }]);
    expect(stripAnsi(`${E}${E}${E}[0mx`)).toBe('x');
  });

  it('skips the character after a lone ESC by code point, never half a surrogate pair', () => {
    expect(parseAnsi(`a${E}\u{1F600}b`)).toEqual([{ text: 'ab' }]);
    expect(stripAnsi(`${E}\u{1F600}`)).toBe('');
    const out = stripAnsi(`x${E}\u{1F4A9}y`);
    expect(out).toBe('xy');
    expect(out).not.toMatch(/[\ud800-\udfff]/);
    // An astral character that is not escaped survives whole.
    expect(stripAnsi(`${E}[0m\u{1F600}`)).toBe('\u{1F600}');
  });

  it('drops a lone ESC and the character after it, and a trailing ESC', () => {
    expect(parseAnsi(`a${E}7b${E}`)).toEqual([{ text: 'ab' }]);
  });

  it('drops an unterminated CSI at the end', () => {
    expect(parseAnsi(`ab${E}[31`)).toEqual([{ text: 'ab' }]);
  });

  it('supports the C1 CSI introducer', () => {
    expect(parseAnsi('\u009b32mg\u009b0m')).toEqual([{ text: 'g', fg: { index: 2 } }]);
  });
});

describe('stripAnsi and hasAnsi', () => {
  it('strips colors, other CSI and OSC', () => {
    expect(stripAnsi(`${E}[1;31mhi${E}[0m ${E}[2K${E}]8;;u${E}\\there${E}]8;;${E}\\`)).toBe(
      'hi there',
    );
  });

  it('returns text without escapes as is', () => {
    expect(stripAnsi('no escapes')).toBe('no escapes');
  });

  it('detects escapes', () => {
    expect(hasAnsi('plain')).toBe(false);
    expect(hasAnsi(`${E}[0m`)).toBe(true);
    expect(hasAnsi('\u009b0m')).toBe(true);
  });
});
