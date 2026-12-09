/**
 * ANSI escape handling for text a kernel colored for a terminal (#1196): Node and Deno's
 * `util.inspect` with colors puts SGR codes in `richInspectVariables`' `text/plain`.
 *
 * `parseAnsi` turns the text into styled runs for rendering as spans, `stripAnsi` gives the
 * plain text for Copy. SGR (`ESC [ ... m`) sets the style; every other CSI sequence, OSC
 * sequence (hyperlinks, titles) and lone `ESC x` is dropped, never shown. Pure.
 */

export type AnsiColor = { index: number } | { rgb: string };

export type AnsiRun = {
  text: string;
  fg?: AnsiColor;
  bg?: AnsiColor;
  bold?: true;
  dim?: true;
  italic?: true;
  underline?: true;
};

type Style = Omit<AnsiRun, 'text'>;

const ESC = '\u001b';
const CSI_C1 = '\u009b';
const BEL = '\u0007';

/** True when `text` has an escape introducer (ESC or the C1 CSI), so `parseAnsi` has work to do. */
export function hasAnsi(text: string): boolean {
  return text.includes(ESC) || text.includes(CSI_C1);
}

function hex(n: number): string {
  return n.toString(16).padStart(2, '0');
}

function rgbColor(r: number, g: number, b: number): AnsiColor {
  return { rgb: `#${hex(r)}${hex(g)}${hex(b)}` };
}

const CUBE_LEVELS = [0, 95, 135, 175, 215, 255];

/** The color for a 256-color palette index: 0-15 stay theme indexes, the rest resolve to rgb. */
function paletteColor(n: number): AnsiColor {
  if (n < 16) return { index: n };
  if (n < 232) {
    const c = n - 16;
    return rgbColor(
      CUBE_LEVELS[Math.floor(c / 36)] ?? 0,
      CUBE_LEVELS[Math.floor(c / 6) % 6] ?? 0,
      CUBE_LEVELS[c % 6] ?? 0,
    );
  }
  const level = 8 + (n - 232) * 10;
  return rgbColor(level, level, level);
}

function channel(value: number | undefined): number | undefined {
  return value !== undefined && value >= 0 && value <= 255 ? value : undefined;
}

/** Applies one SGR parameter list to `style`. Malformed numbers are ignored. */
function applySgr(style: Style, params: string): void {
  const codes =
    params === ''
      ? [0]
      : params.split(';').map(p => (/^\d{1,5}$/.test(p) ? +p : p === '' ? 0 : NaN));
  for (let i = 0; i < codes.length; i++) {
    const code = codes[i] as number;
    if (Number.isNaN(code)) continue;
    if (code === 0) {
      delete style.fg;
      delete style.bg;
      delete style.bold;
      delete style.dim;
      delete style.italic;
      delete style.underline;
    } else if (code === 1) style.bold = true;
    else if (code === 2) style.dim = true;
    else if (code === 3) style.italic = true;
    else if (code === 4) style.underline = true;
    else if (code === 22) {
      delete style.bold;
      delete style.dim;
    } else if (code === 23) delete style.italic;
    else if (code === 24) delete style.underline;
    else if ((code >= 30 && code <= 37) || (code >= 90 && code <= 97)) {
      style.fg = { index: code >= 90 ? code - 90 + 8 : code - 30 };
    } else if ((code >= 40 && code <= 47) || (code >= 100 && code <= 107)) {
      style.bg = { index: code >= 100 ? code - 100 + 8 : code - 40 };
    } else if (code === 39) delete style.fg;
    else if (code === 49) delete style.bg;
    else if (code === 38 || code === 48) {
      const mode = codes[i + 1];
      let color: AnsiColor | undefined;
      if (mode === 5) {
        const n = channel(codes[i + 2]);
        if (n !== undefined) color = paletteColor(n);
        i += 2;
      } else if (mode === 2) {
        const r = channel(codes[i + 2]);
        const g = channel(codes[i + 3]);
        const b = channel(codes[i + 4]);
        if (r !== undefined && g !== undefined && b !== undefined) color = rgbColor(r, g, b);
        i += 4;
      } else {
        // An unknown color mode: its arguments are unknown, so the rest is dropped.
        return;
      }
      if (color) {
        if (code === 38) style.fg = color;
        else style.bg = color;
      }
    }
  }
}

function sameColor(a: AnsiColor | undefined, b: AnsiColor | undefined): boolean {
  if (!a || !b) return a === b;
  if ('index' in a) return 'index' in b && a.index === b.index;
  return 'rgb' in b && a.rgb === b.rgb;
}

function sameStyle(a: Style, b: Style): boolean {
  return (
    sameColor(a.fg, b.fg) &&
    sameColor(a.bg, b.bg) &&
    a.bold === b.bold &&
    a.dim === b.dim &&
    a.italic === b.italic &&
    a.underline === b.underline
  );
}

/** Index just past the CSI sequence whose parameters start at `from`, or `text.length`. */
function csiEnd(text: string, from: number): number {
  for (let i = from; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c >= 0x40 && c <= 0x7e) return i + 1;
    // Parameter (0x30-0x3f) and intermediate (0x20-0x2f) bytes continue the sequence; any
    // other byte ends it malformed, and what follows is text.
    if (c < 0x20 || c > 0x3f) return i;
  }
  return text.length;
}

/**
 * Index just past the OSC string that starts at `from` (after BEL or `ESC \`). An unterminated
 * one is not a string at all: only its introducer is dropped (`from`), so the text after it
 * stays and a stray `ESC ]` cannot swallow the rest of the value.
 */
function oscEnd(text: string, from: number): number {
  for (let i = from; i < text.length; i++) {
    if (text[i] === BEL) return i + 1;
    if (text[i] === ESC && text[i + 1] === '\\') return i + 2;
  }
  return from;
}

/** Splits `text` into runs of one style each, dropping every escape sequence. */
export function parseAnsi(text: string): AnsiRun[] {
  if (text === '') return [];
  if (!hasAnsi(text)) return [{ text }];
  const runs: AnsiRun[] = [];
  const style: Style = {};
  let last: Style = {};
  const push = (chunk: string) => {
    if (chunk === '') return;
    const prev = runs[runs.length - 1];
    if (prev && sameStyle(last, style)) {
      prev.text += chunk;
      return;
    }
    last = { ...style };
    runs.push({ ...last, text: chunk });
  };
  let pos = 0;
  while (pos < text.length) {
    let next = pos;
    while (next < text.length && text[next] !== ESC && text[next] !== CSI_C1) next++;
    push(text.slice(pos, next));
    if (next >= text.length) break;
    const introducer = text[next];
    let paramsFrom: number;
    if (introducer === CSI_C1) {
      paramsFrom = next + 1;
    } else if (text[next + 1] === '[') {
      paramsFrom = next + 2;
    } else if (text[next + 1] === ']') {
      pos = oscEnd(text, next + 2);
      continue;
    } else {
      // A lone ESC and the one character it escapes (a whole code point, never half of a
      // surrogate pair). Another ESC is not escaped: it starts the next sequence.
      const after = text.codePointAt(next + 1);
      pos =
        after === undefined || text[next + 1] === ESC
          ? next + 1
          : next + 1 + (after > 0xffff ? 2 : 1);
      continue;
    }
    const end = csiEnd(text, paramsFrom);
    if (end > paramsFrom && text[end - 1] === 'm') {
      const params = text.slice(paramsFrom, end - 1);
      if (/^[0-9;]*$/.test(params)) applySgr(style, params);
    }
    pos = end;
  }
  return runs;
}

/** `text` without any escape sequence: what `parseAnsi` would render, as one string. */
export function stripAnsi(text: string): string {
  if (!hasAnsi(text)) return text;
  return parseAnsi(text)
    .map(run => run.text)
    .join('');
}

/** The basic-color backgrounds light enough to need dark text (`.gn-ansi-bg-N` in app.css). */
const LIGHT_BACKGROUNDS: ReadonlySet<number> = new Set([2, 3, 6, 7, 9, 10, 11, 12, 13, 14, 15]);

/** The CSS classes (`gn-ansi-*`, defined in app.css) that style `run`, or undefined for none. */
export function ansiRunClass(run: AnsiRun): string | undefined {
  const names: string[] = [];
  if (run.fg && 'index' in run.fg) names.push(`gn-ansi-fg-${run.fg.index}`);
  if (run.bg && 'index' in run.bg) {
    names.push(`gn-ansi-bg-${run.bg.index}`);
    // A background with no foreground of its own gets one that reads on it.
    if (!run.fg)
      names.push(LIGHT_BACKGROUNDS.has(run.bg.index) ? 'gn-ansi-on-light' : 'gn-ansi-on-dark');
  }
  if (run.bold) names.push('gn-ansi-bold');
  if (run.dim) names.push('gn-ansi-dim');
  if (run.italic) names.push('gn-ansi-italic');
  if (run.underline) names.push('gn-ansi-underline');
  return names.length > 0 ? names.join(' ') : undefined;
}
