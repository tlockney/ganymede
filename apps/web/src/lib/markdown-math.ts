/**
 * Markdown math extraction and DOM hydration with Pandoc `tex_math_dollars`
 * inline rules.
 *
 * Upstream `@jupyterlab/rendermime`'s `removeMath` scans raw Markdown before
 * parsing and only aborts an unclosed `$` on a blank line (`\n\s*\n`), with no
 * currency checks. Two dollar amounts in a tight list (like `$16.11M` in item 1
 * and `$182,747` in item 5) swallow every item between them into one inline
 * MathJax expression, and same-line pairs like `($0 and $78,990)` collapse into
 * math as well.
 *
 * This module applies Pandoc's inline `$...$` boundary rules — no whitespace
 * after an opening `$`, no whitespace before a closing `$`, no digit
 * immediately after a closing `$`, and no crossing Markdown block boundaries —
 * while keeping `$$...$$`, `\\(...\\)`, `\\[...\\]` and `\begin{...}...\end{...}`
 * working as in JupyterLab. Both rendered Markdown (`SanitizedMarkdown`) and
 * Live Markdown preview (`markdown-preview-render.ts`) share this scanner so
 * edit and view modes agree.
 */

export interface TextSpan {
  from: number;
  to: number;
}

export interface MathMatch {
  from: number;
  to: number;
  /** Expression body without outer delimiters (used by Live Markdown preview). */
  tex: string;
  /** Full TeX string formatted for MathJax (e.g. `$x$`, `$$x$$`, `\(x\)`, `\begin{...}...\end{...}`). */
  raw: string;
  display: boolean;
}

export interface FindMathOptions {
  /** Also recognize `\\(...\\)`, `\\[...\\]`, and `\begin{env}...\end{env}`. */
  allowLatexDelimiters?: boolean;
  /** Skip HTML tags/comments and Markdown link destinations `](...)` when outside math. */
  skipInlineMarkup?: boolean;
}

export interface ExtractedMathEntry {
  /** Exact substring from the normalized Markdown source (for restoring in code/attributes). */
  source: string;
  /** Math string ready for MathJax (`\\(...\\)` unescaped to `\(...\)`, etc.). */
  raw: string;
  display: boolean;
}

export interface ExtractedMath {
  text: string;
  prefix: string;
  entries: readonly ExtractedMathEntry[];
}

const BEGIN_ENV_RE = /^\\begin\{([a-z]*\*?)\}/i;
const END_ENV_RE = /^\\end\{([a-z]*\*?)\}/i;
const SKIP_TEXT_ANCESTORS = new Set(['PRE', 'CODE', 'SCRIPT', 'STYLE', 'TEXTAREA']);

/** Normalize and merge sorted or unsorted skip ranges. */
export function mergeSpans(spans: TextSpan[]): TextSpan[] {
  if (spans.length <= 1) return spans.slice();
  const sorted = spans.slice().sort((a, b) => a.from - b.from || a.to - b.to);
  const merged: TextSpan[] = [{ from: sorted[0]!.from, to: sorted[0]!.to }];
  for (let i = 1; i < sorted.length; i++) {
    const cur = sorted[i]!;
    const prev = merged[merged.length - 1]!;
    if (cur.from <= prev.to) {
      prev.to = Math.max(prev.to, cur.to);
    } else {
      merged.push({ from: cur.from, to: cur.to });
    }
  }
  return merged;
}

function isAsciiSpace(code: number): boolean {
  return (
    code === 32 /* ' ' */ ||
    code === 9 /* '\t' */ ||
    code === 10 /* '\n' */ ||
    code === 13 /* '\r' */
  );
}

function isAsciiDigit(code: number): boolean {
  return code >= 48 /* '0' */ && code <= 57; /* '9' */
}

function isAsciiAlpha(code: number): boolean {
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

/** CommonMark §2.1 ASCII punctuation character (backslash-escapable). */
function isAsciiPunctuation(c: number): boolean {
  return (
    (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
  );
}

function isEscaped(text: string, index: number): boolean {
  let backslashes = 0;
  for (let i = index - 1; i >= 0 && text.charCodeAt(i) === 92 /* '\\' */; i--) {
    backslashes++;
  }
  return backslashes % 2 === 1;
}

function hasBlankLineBreak(text: string, from: number, to: number): boolean {
  return /\n[ \t]*\n/.test(text.slice(from, to));
}

function skipIndexFor(
  pos: number,
  skips: readonly TextSpan[],
  cursor: { idx: number },
): number | null {
  while (cursor.idx < skips.length && skips[cursor.idx]!.to <= pos) {
    cursor.idx++;
  }
  if (cursor.idx < skips.length && skips[cursor.idx]!.from <= pos && pos < skips[cursor.idx]!.to) {
    return skips[cursor.idx]!.to;
  }
  return null;
}

/** Count leading blockquote `>` markers on the line starting at `lineStart`. */
function lineQuotePrefix(
  text: string,
  lineStart: number,
  scanTo: number,
): { depth: number; contentStart: number } {
  let j = lineStart;
  let depth = 0;
  while (j < scanTo) {
    const start = j;
    let spaces = 0;
    while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32 /* ' ' */) {
      spaces++;
      j++;
    }
    if (j < scanTo && text.charCodeAt(j) === 62 /* '>' */) {
      depth++;
      j++;
      if (j < scanTo && (text.charCodeAt(j) === 32 || text.charCodeAt(j) === 9)) j++;
      continue;
    }
    j = start;
    break;
  }
  return { depth, contentStart: j };
}

function isAtxHeadingStart(text: string, contentStart: number, scanTo: number): boolean {
  let j = contentStart;
  let spaces = 0;
  while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  if (j >= scanTo || text.charCodeAt(j) !== 35 /* '#' */) return false;
  let k = j;
  while (k < scanTo && k - j < 6 && text.charCodeAt(k) === 35) k++;
  return k >= scanTo || isAsciiSpace(text.charCodeAt(k));
}

/**
 * The blockquote depth of the line containing `pos`, and whether that line is a
 * single-line ATX heading (after the quote prefix and any list markers, so
 * `- ## Title` and `> 1. ## Title` count). An inline span opened on a heading
 * line cannot continue past the line's end.
 */
function lineContextAt(
  text: string,
  pos: number,
  scanTo: number,
): { depth: number; inHeading: boolean } {
  let lineStart = pos;
  while (lineStart > 0 && text.charCodeAt(lineStart - 1) !== 10) {
    lineStart--;
  }
  const { depth, contentStart } = lineQuotePrefix(text, lineStart, scanTo);
  let at = contentStart;
  for (
    let end = listMarkerEnd(text, at, scanTo);
    end !== -1;
    end = listMarkerEnd(text, at, scanTo)
  ) {
    at = end;
  }
  return { depth, inHeading: isAtxHeadingStart(text, at, scanTo) };
}

function isThematicBreakStart(text: string, contentStart: number, scanTo: number): boolean {
  let j = contentStart;
  let spaces = 0;
  while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  if (j >= scanTo) return false;
  const ch = text.charCodeAt(j);
  if (ch !== 45 /* '-' */ && ch !== 42 /* '*' */ && ch !== 95 /* '_' */) return false;
  let count = 0;
  let k = j;
  while (k < scanTo) {
    const c = text.charCodeAt(k);
    if (c === 10 || c === 13) break;
    if (c === ch) count++;
    else if (c !== 32 && c !== 9) return false;
    k++;
  }
  return count >= 3;
}

/** Index just past a list marker and the spaces after it at `contentStart`, or `-1`. */
function listMarkerEnd(text: string, contentStart: number, scanTo: number): number {
  let j = contentStart;
  let spaces = 0;
  while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  if (j >= scanTo) return -1;
  const ch = text.charCodeAt(j);
  let after = -1;
  if (ch === 45 /* '-' */ || ch === 42 /* '*' */ || ch === 43 /* '+' */) {
    after = j + 1;
  } else if (isAsciiDigit(ch)) {
    let k = j;
    while (k < scanTo && k - j < 9 && isAsciiDigit(text.charCodeAt(k))) k++;
    if (
      k < scanTo &&
      (text.charCodeAt(k) === 46 /* '.' */ || text.charCodeAt(k) === 41) /* ')' */
    ) {
      after = k + 1;
    }
  }
  if (after === -1) return -1;
  if (after < scanTo && !isAsciiSpace(text.charCodeAt(after))) return -1;
  while (after < scanTo && (text.charCodeAt(after) === 32 || text.charCodeAt(after) === 9)) after++;
  return after;
}

function startsWithListMarker(text: string, contentStart: number, scanTo: number): boolean {
  return listMarkerEnd(text, contentStart, scanTo) !== -1;
}

/**
 * A setext underline: up to 3 leading spaces, one or more of a single
 * character, `=` or `-` (`==`, `--`), optional trailing blanks.
 */
function isSetextUnderlineStart(text: string, contentStart: number, scanTo: number): boolean {
  let j = contentStart;
  let spaces = 0;
  while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  const ch = j < scanTo ? text.charCodeAt(j) : -1;
  if (ch !== 61 /* '=' */ && ch !== 45 /* '-' */) return false;
  while (j < scanTo && text.charCodeAt(j) === ch) j++;
  while (j < scanTo && (text.charCodeAt(j) === 32 || text.charCodeAt(j) === 9)) j++;
  return j >= scanTo || text.charCodeAt(j) === 10 || text.charCodeAt(j) === 13;
}

/**
 * Whether the line starting at `lineStart` begins a new Markdown block
 * (blank line, blockquote depth change, ATX heading, setext underline, code
 * fence, list item, or thematic break) that terminates an unclosed single-`$` inline span.
 */
function isInlineMathLineBreakBoundary(
  text: string,
  lineStart: number,
  scanTo: number,
  openQuoteDepth: number,
): boolean {
  const { depth, contentStart } = lineQuotePrefix(text, lineStart, scanTo);
  if (depth !== openQuoteDepth) return true;

  let j = contentStart;
  while (j < scanTo && (text.charCodeAt(j) === 32 || text.charCodeAt(j) === 9)) j++;
  // Blank line or end of range.
  if (j >= scanTo || text.charCodeAt(j) === 10 || text.charCodeAt(j) === 13) return true;

  // Code fence: 3+ backticks or tildes.
  const ch = text.charCodeAt(j);
  if (ch === 96 /* '`' */ || ch === 126 /* '~' */) {
    let k = j;
    while (k < scanTo && text.charCodeAt(k) === ch) k++;
    if (k - j >= 3) return true;
  }

  return (
    isAtxHeadingStart(text, contentStart, scanTo) ||
    isThematicBreakStart(text, contentStart, scanTo) ||
    isSetextUnderlineStart(text, contentStart, scanTo) ||
    startsWithListMarker(text, contentStart, scanTo)
  );
}

/** Whether an unescaped single `$` at `i` may open inline math (Pandoc rules). */
export function canOpenInlineDollar(text: string, i: number, scanTo: number): boolean {
  if (i + 1 >= scanTo) return false;
  return !isAsciiSpace(text.charCodeAt(i + 1));
}

/** Whether an unescaped single `$` at `i` may close inline math (Pandoc rules). */
export function canCloseInlineDollar(
  text: string,
  i: number,
  contentStart: number,
  scanTo: number,
): boolean {
  if (i <= contentStart) return false;
  if (isAsciiSpace(text.charCodeAt(i - 1))) return false;
  if (i + 1 < scanTo && isAsciiDigit(text.charCodeAt(i + 1))) return false;
  return true;
}

/**
 * If `text` at `i` begins an HTML comment, autolink, or HTML tag (when outside
 * math), return the index immediately past its closing `>`; otherwise `-1`.
 */
function skipHtmlOrAutolinkAt(text: string, i: number, scanTo: number): number {
  if (text.charCodeAt(i) !== 60 /* '<' */ || i + 2 >= scanTo) return -1;
  // HTML comment `<!-- ... -->`
  if (text.startsWith('<!--', i)) {
    const close = text.indexOf('-->', i + 4);
    return close !== -1 && close + 3 <= scanTo ? close + 3 : -1;
  }
  const next = text.charCodeAt(i + 1);
  // Closing tag `</tag>`
  if (next === 47 /* '/' */) {
    let j = i + 2;
    if (j >= scanTo || !isAsciiAlpha(text.charCodeAt(j))) return -1;
    while (j < scanTo) {
      const c = text.charCodeAt(j);
      if (isAsciiAlpha(c) || isAsciiDigit(c) || c === 45) j++;
      else break;
    }
    while (j < scanTo && (text.charCodeAt(j) === 32 || text.charCodeAt(j) === 9)) j++;
    return j < scanTo && text.charCodeAt(j) === 62 /* '>' */ ? j + 1 : -1;
  }
  if (!isAsciiAlpha(next)) return -1;
  // Autolink `<scheme:...>` or `<user@host>` (no spaces or `<` before `>`).
  let j = i + 1;
  let sawColonOrAt = false;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (c === 62 /* '>' */) {
      if (sawColonOrAt) return j + 1;
      break;
    }
    if (isAsciiSpace(c) || c === 60) break;
    if (c === 58 /* ':' */ || c === 64 /* '@' */) sawColonOrAt = true;
    j++;
  }
  // Open HTML tag `<tagName ...>`
  j = i + 2;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (isAsciiAlpha(c) || isAsciiDigit(c) || c === 45) j++;
    else break;
  }
  if (j >= scanTo) return -1;
  const afterName = text.charCodeAt(j);
  if (afterName !== 62 /* '>' */ && afterName !== 47 /* '/' */ && !isAsciiSpace(afterName)) {
    return -1;
  }
  let quote = 0;
  let expectAttrValue = false;
  let inAttrValue = false;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (quote !== 0) {
      if (c === quote) {
        quote = 0;
        inAttrValue = false;
      } else if (c === 10 && j + 1 < scanTo && text.charCodeAt(j + 1) === 10) {
        return -1;
      }
    } else if (expectAttrValue) {
      if (isAsciiSpace(c)) {
        if (c === 10 && j + 1 < scanTo && text.charCodeAt(j + 1) === 10) return -1;
      } else if (c === 34 /* '"' */ || c === 39 /* "'" */) {
        expectAttrValue = false;
        quote = c;
      } else if (c === 62 /* '>' */ || c === 60 /* '<' */ || c === 61 /* '=' */) {
        return -1;
      } else {
        expectAttrValue = false;
        inAttrValue = true;
      }
    } else {
      if (c === 34 /* '"' */ || c === 39 /* "'" */) return -1;
      else if (c === 61 /* '=' */) {
        expectAttrValue = true;
        inAttrValue = false;
      } else if (isAsciiSpace(c)) {
        if (c === 10 && j + 1 < scanTo && text.charCodeAt(j + 1) === 10) return -1;
        inAttrValue = false;
      } else if (c === 36 /* '$' */ && !inAttrValue) return -1;
      else if (c === 62 /* '>' */) return j + 1;
      else if (c === 60 /* '<' */) return -1;
    }
    j++;
  }
  return -1;
}

/** Skip spaces/tabs and at most one newline (never crossing a blank line). */
function skipLinkWhitespace(text: string, i: number, scanTo: number): number {
  let j = i;
  let sawNewline = false;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (c === 32 || c === 9) {
      j++;
    } else if (c === 10 && !sawNewline) {
      sawNewline = true;
      j++;
    } else {
      break;
    }
  }
  return j;
}

/** Scan a CommonMark link destination (`<...>` or bare non-space with balanced parens). */
function scanLinkDestination(
  text: string,
  i: number,
  scanTo: number,
  stopAtParen: boolean,
): number {
  if (i >= scanTo) return -1;
  if (text.charCodeAt(i) === 60 /* '<' */) {
    let j = i + 1;
    while (j < scanTo) {
      const c = text.charCodeAt(j);
      if (c === 92 /* '\\' */ && j + 1 < scanTo && isAsciiPunctuation(text.charCodeAt(j + 1))) {
        j += 2;
        continue;
      }
      if (c === 62 /* '>' */) return j + 1;
      if (c === 10 || c === 13 || c === 60) return -1;
      j++;
    }
    return -1;
  }
  let j = i;
  let parenDepth = 0;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (c === 92 /* '\\' */ && j + 1 < scanTo && isAsciiPunctuation(text.charCodeAt(j + 1))) {
      j += 2;
      continue;
    }
    if (c <= 32 || c === 127) break;
    if (c === 40 /* '(' */) {
      parenDepth++;
    } else if (c === 41 /* ')' */) {
      if (parenDepth === 0) {
        if (stopAtParen) break;
        return -1;
      }
      parenDepth--;
    }
    j++;
  }
  return j > i && parenDepth === 0 ? j : -1;
}

/** Scan a CommonMark delimited link title (`"..."`, `'...'`, or `(...)`). */
function scanLinkTitle(text: string, i: number, scanTo: number): number {
  if (i >= scanTo) return -1;
  const open = text.charCodeAt(i);
  const close =
    open === 34 /* '"' */ ? 34 : open === 39 /* "'" */ ? 39 : open === 40 /* '(' */ ? 41 : 0;
  if (close === 0) return -1;
  let j = i + 1;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (c === 92 /* '\\' */ && j + 1 < scanTo && isAsciiPunctuation(text.charCodeAt(j + 1))) {
      j += 2;
      continue;
    }
    if (c === close) return j + 1;
    if (open === 40 && c === 40) return -1;
    if (c === 10) {
      let k = j + 1;
      while (k < scanTo && (text.charCodeAt(k) === 32 || text.charCodeAt(k) === 9)) k++;
      if (k < scanTo && text.charCodeAt(k) === 10) return -1;
    }
    j++;
  }
  return -1;
}

/**
 * If `text` at `i` is `](` starting a valid CommonMark §6.3 inline link/image
 * destination (and optional delimited title), return the index immediately past
 * the closing `)`; otherwise `-1`.
 */
function skipLinkDestinationAt(text: string, i: number, scanTo: number): number {
  if (
    text.charCodeAt(i) !== 93 /* ']' */ ||
    i + 1 >= scanTo ||
    text.charCodeAt(i + 1) !== 40 /* '(' */ ||
    isEscaped(text, i)
  ) {
    return -1;
  }
  let j = skipLinkWhitespace(text, i + 2, scanTo);
  if (j < scanTo && text.charCodeAt(j) === 41 /* ')' */) return j + 1;

  const afterDest = scanLinkDestination(text, j, scanTo, true);
  if (afterDest === -1) return -1;

  j = skipLinkWhitespace(text, afterDest, scanTo);
  if (j < scanTo && text.charCodeAt(j) === 41 /* ')' */) return j + 1;

  // An optional title requires at least one whitespace separator after the destination.
  if (j === afterDest) return -1;
  const afterTitle = scanLinkTitle(text, j, scanTo);
  if (afterTitle === -1) return -1;

  j = skipLinkWhitespace(text, afterTitle, scanTo);
  return j < scanTo && text.charCodeAt(j) === 41 /* ')' */ ? j + 1 : -1;
}

/**
 * If `text` at `lineStart` begins a CommonMark §4.7 link reference definition
 * (`[label]: destination ["title"]`), return the index past the line; else `-1`.
 */
function skipRefLinkDefAt(text: string, lineStart: number, scanTo: number): number {
  const { contentStart } = lineQuotePrefix(text, lineStart, scanTo);
  let j = contentStart;
  let spaces = 0;
  while (j < scanTo && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  if (j >= scanTo || text.charCodeAt(j) !== 91 /* '[' */) return -1;
  j++;
  let hasNonSpace = false;
  while (j < scanTo) {
    const c = text.charCodeAt(j);
    if (c === 92 /* '\\' */ && j + 1 < scanTo && isAsciiPunctuation(text.charCodeAt(j + 1))) {
      hasNonSpace = true;
      j += 2;
      continue;
    }
    if (c === 93 /* ']' */) break;
    if (c === 91 /* '[' */) return -1;
    if (c === 10) {
      let k = j + 1;
      while (k < scanTo && (text.charCodeAt(k) === 32 || text.charCodeAt(k) === 9)) k++;
      if (k < scanTo && text.charCodeAt(k) === 10) return -1;
    } else if (!isAsciiSpace(c)) {
      hasNonSpace = true;
    }
    j++;
  }
  if (
    !hasNonSpace ||
    j + 1 >= scanTo ||
    text.charCodeAt(j) !== 93 ||
    text.charCodeAt(j + 1) !== 58 /* ':' */
  ) {
    return -1;
  }
  j = skipLinkWhitespace(text, j + 2, scanTo);
  const afterDest = scanLinkDestination(text, j, scanTo, false);
  if (afterDest === -1) return -1;

  // Destination must be followed by optional spaces to EOL/EOF, or whitespace + title + optional spaces to EOL/EOF.
  let tail = afterDest;
  while (tail < scanTo && (text.charCodeAt(tail) === 32 || text.charCodeAt(tail) === 9)) tail++;
  if (tail >= scanTo || text.charCodeAt(tail) === 10) {
    return tail < scanTo ? tail + 1 : scanTo;
  }
  const titleStart = skipLinkWhitespace(text, afterDest, scanTo);
  if (titleStart === afterDest) return -1;
  const afterTitle = scanLinkTitle(text, titleStart, scanTo);
  if (afterTitle === -1) return -1;
  let end = afterTitle;
  while (end < scanTo && (text.charCodeAt(end) === 32 || text.charCodeAt(end) === 9)) end++;
  if (end >= scanTo || text.charCodeAt(end) === 10) {
    return end < scanTo ? end + 1 : scanTo;
  }
  return -1;
}

/** Match a CommonMark fenced code opener at `lineStart`. */
function matchCodeFenceStart(
  text: string,
  lineStart: number,
  len: number,
): { openDepth: number; fenceChar: number; fenceLen: number; eol: number } | null {
  const { depth: openDepth, contentStart } = lineQuotePrefix(text, lineStart, len);
  let j = contentStart;
  let spaces = 0;
  while (j < len && spaces < 3 && text.charCodeAt(j) === 32) {
    spaces++;
    j++;
  }
  const ch = j < len ? text.charCodeAt(j) : -1;
  if (ch !== 96 /* '`' */ && ch !== 126 /* '~' */) return null;
  let k = j;
  while (k < len && text.charCodeAt(k) === ch) k++;
  const fenceLen = k - j;
  if (fenceLen < 3) return null;
  let eol = text.indexOf('\n', k);
  if (eol === -1) eol = len;
  // Backtick fence info strings cannot contain backticks (CommonMark §4.5).
  if (ch === 96 && text.slice(k, eol).includes('`')) return null;
  return { openDepth, fenceChar: ch, fenceLen, eol };
}

function isIndentedCodeLine(
  text: string,
  lineStart: number,
  len: number,
): { isIndented: boolean; isBlank: boolean; depth: number } {
  const { depth, contentStart } = lineQuotePrefix(text, lineStart, len);
  let j = contentStart;
  let col = 0;
  while (j < len) {
    const c = text.charCodeAt(j);
    if (c === 32) {
      col++;
      j++;
    } else if (c === 9) {
      col += 4 - (col % 4);
      j++;
    } else {
      break;
    }
  }
  const isBlank = j >= len || text.charCodeAt(j) === 10;
  return { isIndented: !isBlank && col >= 4, isBlank, depth };
}

/**
 * Collect fenced code blocks, indented code blocks, link reference definitions,
 * and inline code spans in normalized Markdown (`\n` line endings) in linear time.
 */
export function collectMarkdownCodeSkips(text: string): TextSpan[] {
  const skips: TextSpan[] = [];
  const len = text.length;
  let i = 0;
  let canStartBlock = true;
  let inListBlock = false;
  let prevQuoteDepth = 0;

  // Block-bounded cache of backtick run lengths known to have no closing match.
  const unmatchedUntil = new Map<number, number>();

  while (i < len) {
    const atLineStart = i === 0 || text.charCodeAt(i - 1) === 10;
    if (atLineStart) {
      const fence = matchCodeFenceStart(text, i, len);
      if (fence) {
        let line = fence.eol < len ? fence.eol + 1 : len;
        let fenceEnd = len;
        while (line < len) {
          const { depth: curDepth, contentStart: curContent } = lineQuotePrefix(text, line, len);
          if (curDepth < fence.openDepth) {
            fenceEnd = line;
            break;
          }
          let p = curContent;
          let sp = 0;
          while (p < len && sp < 3 && text.charCodeAt(p) === 32) {
            sp++;
            p++;
          }
          let q = p;
          while (q < len && text.charCodeAt(q) === fence.fenceChar) q++;
          let lineEnd = text.indexOf('\n', line);
          if (lineEnd === -1) lineEnd = len;
          if (q - p >= fence.fenceLen) {
            let tail = q;
            while (
              tail < lineEnd &&
              (text.charCodeAt(tail) === 32 || text.charCodeAt(tail) === 9)
            ) {
              tail++;
            }
            if (tail === lineEnd) {
              fenceEnd = lineEnd < len ? lineEnd + 1 : len;
              break;
            }
          }
          line = lineEnd < len ? lineEnd + 1 : len;
        }
        skips.push({ from: i, to: fenceEnd });
        canStartBlock = true;
        inListBlock = false;
        prevQuoteDepth = fence.openDepth;
        i = fenceEnd;
        continue;
      }

      const lineInfo = isIndentedCodeLine(text, i, len);
      if (lineInfo.depth !== prevQuoteDepth) {
        canStartBlock = true;
        inListBlock = false;
        prevQuoteDepth = lineInfo.depth;
      }

      if (lineInfo.isBlank) {
        canStartBlock = true;
      } else if (lineInfo.isIndented && canStartBlock && !inListBlock) {
        // CommonMark §4.4 indented code block: consume consecutive indented or blank lines.
        let line = i;
        let lastCodeEnd = i;
        while (line < len) {
          const cur = isIndentedCodeLine(text, line, len);
          let lineEnd = text.indexOf('\n', line);
          if (lineEnd === -1) lineEnd = len;
          const nextLine = lineEnd < len ? lineEnd + 1 : len;
          if (cur.depth === lineInfo.depth && cur.isIndented) {
            lastCodeEnd = nextLine;
            line = nextLine;
          } else if (cur.depth === lineInfo.depth && cur.isBlank) {
            line = nextLine;
          } else {
            break;
          }
        }
        skips.push({ from: i, to: lastCodeEnd });
        canStartBlock = true;
        i = lastCodeEnd;
        continue;
      } else {
        // CommonMark §4.7 link reference definitions cannot interrupt a paragraph.
        if (canStartBlock) {
          const afterRef = skipRefLinkDefAt(text, i, len);
          if (afterRef !== -1) {
            skips.push({ from: i, to: afterRef });
            canStartBlock = true;
            inListBlock = false;
            i = afterRef;
            continue;
          }
        }
        const { contentStart } = lineQuotePrefix(text, i, len);
        if (
          isAtxHeadingStart(text, contentStart, len) ||
          isThematicBreakStart(text, contentStart, len)
        ) {
          canStartBlock = true;
          inListBlock = false;
        } else if (startsWithListMarker(text, contentStart, len)) {
          inListBlock = true;
          canStartBlock = false;
        } else {
          if (!lineInfo.isIndented) {
            let leading = 0;
            while (contentStart + leading < len && text.charCodeAt(contentStart + leading) === 32) {
              leading++;
            }
            if (leading < 2) inListBlock = false;
          }
          canStartBlock = false;
        }
      }
    }

    if (text.charCodeAt(i) === 96 /* '`' */ && !isEscaped(text, i)) {
      let runEnd = i + 1;
      while (runEnd < len && text.charCodeAt(runEnd) === 96) runEnd++;
      const tickLen = runEnd - i;
      const deadUntil = unmatchedUntil.get(tickLen);
      if (deadUntil !== undefined && i < deadUntil) {
        i = runEnd;
        continue;
      }
      // Search for an exact `tickLen` run of backticks before a block boundary.
      // An ATX heading is a single line: a backtick run opened on it cannot close past its end.
      const { depth: tickQuoteDepth, inHeading: tickInHeading } = lineContextAt(text, i, len);
      let j = runEnd;
      let matchedEnd = -1;
      let stopPos = len;
      while (j < len) {
        const c = text.charCodeAt(j);
        if (c === 10) {
          if (tickInHeading || isInlineMathLineBreakBoundary(text, j + 1, len, tickQuoteDepth)) {
            stopPos = j;
            break;
          }
          j++;
          continue;
        }
        if (c === 96) {
          let closeEnd = j + 1;
          while (closeEnd < len && text.charCodeAt(closeEnd) === 96) closeEnd++;
          if (closeEnd - j === tickLen) {
            matchedEnd = closeEnd;
            break;
          }
          j = closeEnd;
          continue;
        }
        j++;
      }
      if (matchedEnd !== -1) {
        skips.push({ from: i, to: matchedEnd });
        i = matchedEnd;
      } else {
        unmatchedUntil.set(tickLen, stopPos);
        i = runEnd;
      }
      continue;
    }

    i++;
  }

  return skips;
}

type OpenKind = '$' | '$$' | '\\(' | '\\[' | 'env';

/**
 * Scan math segments in `text`, respecting escapes, `skips`, balanced `{`/`}`
 * braces, paragraph/block boundaries, and Pandoc inline `$...$` currency rules.
 */
export function findMathRanges(
  text: string,
  skips: readonly TextSpan[],
  scanFrom = 0,
  scanTo = text.length,
  options: FindMathOptions = {},
): MathMatch[] {
  const allowLatexDelimiters = options.allowLatexDelimiters ?? false;
  const skipInlineMarkup = options.skipInlineMarkup ?? false;
  const out: MathMatch[] = [];
  const mergedSkips = mergeSpans([...skips]);
  const skipCursor = { idx: 0 };

  let openPos = -1;
  let openKind: OpenKind | null = null;
  let openDelimLen = 0;
  let openQuoteDepth = 0;
  let openInHeading = false;
  // Recorded by `noteOpen` at every open site, so `reset` need not clear it.
  let envName = '';
  let envDepth = 0;
  let braces = 0;
  let lastValidClose = -1;
  let lastValidCloseDelimLen = 0;

  const reset = () => {
    openPos = -1;
    openKind = null;
    openDelimLen = 0;
    openQuoteDepth = 0;
    envName = '';
    envDepth = 0;
    braces = 0;
    lastValidClose = -1;
    lastValidCloseDelimLen = 0;
  };

  const noteOpen = (pos: number) => {
    const context = lineContextAt(text, pos, scanTo);
    openQuoteDepth = context.depth;
    openInHeading = context.inHeading;
  };

  const emit = (from: number, to: number, kind: OpenKind, startLen: number, endLen: number) => {
    if (kind === 'env') {
      const raw = text.slice(from, to);
      out.push({ from, to, tex: raw, raw, display: true });
      return;
    }
    const tex = text.slice(from + startLen, to - endLen);
    if (tex.trim().length === 0) return;
    if (kind === '\\(') {
      out.push({ from, to, tex, raw: `\\(${tex}\\)`, display: false });
    } else if (kind === '\\[') {
      out.push({ from, to, tex, raw: `\\[${tex}\\]`, display: true });
    } else if (kind === '$$') {
      out.push({ from, to, tex, raw: `$$${tex}$$`, display: true });
    } else {
      out.push({ from, to, tex, raw: `$${tex}$`, display: false });
    }
  };

  const flushFallback = (): number | null => {
    if (openPos !== -1 && lastValidClose !== -1 && openKind) {
      const resumeAt = lastValidClose;
      emit(openPos, lastValidClose, openKind, openDelimLen, lastValidCloseDelimLen);
      reset();
      return resumeAt;
    }
    reset();
    return null;
  };

  let i = scanFrom;
  const rewindTo = (pos: number) => {
    i = pos;
    while (skipCursor.idx > 0 && mergedSkips[skipCursor.idx - 1]!.to > i) {
      skipCursor.idx--;
    }
  };

  for (;;) {
    while (i < scanTo) {
      const skippedTo = skipIndexFor(i, mergedSkips, skipCursor);
      if (skippedTo !== null) {
        if (openPos !== -1 && hasBlankLineBreak(text, openPos, Math.min(skippedTo, scanTo))) {
          const resumed = flushFallback();
          if (resumed !== null) {
            rewindTo(resumed);
            continue;
          }
        }
        i = Math.max(i + 1, skippedTo);
        continue;
      }

      const ch = text.charCodeAt(i);

      if (openPos !== -1 && openKind !== null) {
        if (ch === 10 /* '\n' */) {
          let endsHere = openInHeading;
          let resumeAfter = i + 1;
          if (!endsHere && openKind === '$') {
            endsHere = isInlineMathLineBreakBoundary(text, i + 1, scanTo, openQuoteDepth);
          } else if (!endsHere) {
            let j = i + 1;
            while (j < scanTo && (text.charCodeAt(j) === 32 || text.charCodeAt(j) === 9)) j++;
            if (j < scanTo && text.charCodeAt(j) === 10) {
              endsHere = true;
              resumeAfter = j + 1;
            }
          }
          // An ATX heading ends at its own line end, so math opened on it cannot close past it.
          if (endsHere) {
            const resumed = flushFallback();
            if (resumed !== null) rewindTo(resumed);
            else i = resumeAfter;
            continue;
          }
        }

        if (ch === 123 /* '{' */ && !isEscaped(text, i)) {
          braces++;
          i++;
          continue;
        }
        if (ch === 125 /* '}' */ && !isEscaped(text, i) && braces > 0) {
          braces--;
          i++;
          continue;
        }

        if (openKind === '$' || openKind === '$$') {
          if (ch === 36 /* '$' */ && !isEscaped(text, i)) {
            let runEnd = i + 1;
            while (runEnd < scanTo && text.charCodeAt(runEnd) === 36) runEnd++;
            const runLen = runEnd - i;
            // 3+ consecutive `$` (e.g. `$$$`) is never a valid math delimiter.
            if (runLen >= 3) {
              if (openKind === '$' && braces === 0) {
                reset();
              }
              i = runEnd;
              continue;
            }
            if (openKind === '$$') {
              if (runLen === 2) {
                const closeEnd = i + 2;
                if (braces > 0) {
                  lastValidClose = closeEnd;
                  lastValidCloseDelimLen = 2;
                } else {
                  emit(openPos, closeEnd, '$$', 2, 2);
                  reset();
                  i = closeEnd;
                  continue;
                }
              }
              i = runEnd;
              continue;
            }
            // openKind === '$'
            if (runLen === 2) {
              // An unescaped `$$` at brace depth 0 cannot occur inside inline `$...$`;
              // abandon the unclosed `$` and let `$$` open display math.
              if (braces === 0) {
                reset();
                continue;
              }
              i = runEnd;
              continue;
            }
            // runLen === 1
            const canClose = canCloseInlineDollar(text, i, openPos + 1, scanTo);
            if (canClose) {
              const closeEnd = i + 1;
              if (braces > 0) {
                lastValidClose = closeEnd;
                lastValidCloseDelimLen = 1;
              } else {
                emit(openPos, closeEnd, '$', 1, 1);
                reset();
                i = closeEnd;
                continue;
              }
            } else if (braces === 0) {
              // Unescaped `$` at brace depth 0 cannot appear inside TeX inline math.
              // Abandon the earlier candidate (e.g. `$10`) and restart here if valid (e.g. `$x$`).
              reset();
              if (canOpenInlineDollar(text, i, scanTo)) {
                openPos = i;
                openKind = '$';
                openDelimLen = 1;
                noteOpen(i);
              }
            }
            i = runEnd;
            continue;
          }
        } else if (openKind === '\\(' || openKind === '\\[') {
          const closeChar = openKind === '\\(' ? 41 /* ')' */ : 93; /* ']' */
          if (
            ch === 92 /* '\\' */ &&
            i + 2 < scanTo &&
            text.charCodeAt(i + 1) === 92 &&
            text.charCodeAt(i + 2) === closeChar &&
            !isEscaped(text, i)
          ) {
            const closeEnd = i + 3;
            if (braces > 0) {
              lastValidClose = closeEnd;
              lastValidCloseDelimLen = 3;
            } else {
              emit(openPos, closeEnd, openKind, 3, 3);
              reset();
              i = closeEnd;
              continue;
            }
            i = closeEnd;
            continue;
          }
        } else if (openKind === 'env') {
          if (ch === 92 /* '\\' */ && !isEscaped(text, i)) {
            if (text.startsWith('\\begin{', i)) {
              const m = BEGIN_ENV_RE.exec(text.slice(i, Math.min(scanTo, i + 64)));
              if (m) {
                if (m[1]!.toLowerCase() === envName) envDepth++;
                i += m[0].length;
                continue;
              }
            } else if (text.startsWith('\\end{', i)) {
              const m = END_ENV_RE.exec(text.slice(i, Math.min(scanTo, i + 64)));
              if (m) {
                const endEnd = i + m[0].length;
                if (m[1]!.toLowerCase() === envName) {
                  envDepth--;
                  if (envDepth === 0) {
                    if (braces > 0) {
                      lastValidClose = endEnd;
                      lastValidCloseDelimLen = m[0].length;
                      envDepth = 1;
                    } else {
                      emit(openPos, endEnd, 'env', openDelimLen, m[0].length);
                      reset();
                      i = endEnd;
                      continue;
                    }
                  }
                }
                i = endEnd;
                continue;
              }
            }
          }
        }

        i++;
        continue;
      }

      // Outside any open math span.
      if (skipInlineMarkup) {
        if (ch === 60 /* '<' */) {
          const afterTag = skipHtmlOrAutolinkAt(text, i, scanTo);
          if (afterTag !== -1) {
            i = afterTag;
            continue;
          }
        } else if (ch === 93 /* ']' */) {
          const afterDest = skipLinkDestinationAt(text, i, scanTo);
          if (afterDest !== -1) {
            i = afterDest;
            continue;
          }
        }
      }

      if (ch === 36 /* '$' */ && !isEscaped(text, i)) {
        let runEnd = i + 1;
        while (runEnd < scanTo && text.charCodeAt(runEnd) === 36) runEnd++;
        const runLen = runEnd - i;
        if (runLen === 2) {
          openPos = i;
          openKind = '$$';
          openDelimLen = 2;
          noteOpen(i);
          braces = 0;
          lastValidClose = -1;
        } else if (runLen === 1 && canOpenInlineDollar(text, i, scanTo)) {
          openPos = i;
          openKind = '$';
          openDelimLen = 1;
          noteOpen(i);
          braces = 0;
          lastValidClose = -1;
        }
        i = runEnd;
        continue;
      }

      if (allowLatexDelimiters && ch === 92 /* '\\' */ && !isEscaped(text, i)) {
        if (
          i + 2 < scanTo &&
          text.charCodeAt(i + 1) === 92 &&
          (text.charCodeAt(i + 2) === 40 /* '(' */ || text.charCodeAt(i + 2) === 91) /* '[' */
        ) {
          openPos = i;
          openKind = text.charCodeAt(i + 2) === 40 ? '\\(' : '\\[';
          openDelimLen = 3;
          noteOpen(i);
          braces = 0;
          lastValidClose = -1;
          i += 3;
          continue;
        }
        if (text.startsWith('\\begin{', i)) {
          const m = BEGIN_ENV_RE.exec(text.slice(i, Math.min(scanTo, i + 64)));
          if (m) {
            openPos = i;
            openKind = 'env';
            openDelimLen = m[0].length;
            envName = m[1]!.toLowerCase();
            envDepth = 1;
            noteOpen(i);
            braces = 0;
            lastValidClose = -1;
            i += m[0].length;
            continue;
          }
        }
      }

      i++;
    }

    const resumed = flushFallback();
    if (resumed !== null && resumed < scanTo) {
      rewindTo(resumed);
      continue;
    }
    break;
  }

  return out;
}

/**
 * Extract math expressions from Markdown `source` and replace them with
 * collision-free alphanumeric placeholders before passing the text to `marked`.
 */
export function extractMarkdownMath(source: string): ExtractedMath {
  const normalized = source.replace(/\r\n?/g, '\n');
  if (!normalized.includes('$') && !normalized.includes('\\')) {
    return { text: normalized, prefix: '', entries: [] };
  }
  const skips = collectMarkdownCodeSkips(normalized);
  const matches = findMathRanges(normalized, skips, 0, normalized.length, {
    allowLatexDelimiters: true,
    skipInlineMarkup: true,
  });
  if (matches.length === 0) {
    return { text: normalized, prefix: '', entries: [] };
  }

  let prefix = 'GANYMEDEMATH';
  while (normalized.includes(prefix)) {
    prefix += 'X';
  }

  const entries: ExtractedMathEntry[] = [];
  let out = '';
  let cursor = 0;
  for (const m of matches) {
    out += normalized.slice(cursor, m.from);
    out += `${prefix}${entries.length}END`;
    entries.push({
      source: normalized.slice(m.from, m.to),
      raw: m.raw,
      display: m.display,
    });
    cursor = m.to;
  }
  out += normalized.slice(cursor);

  return { text: out, prefix, entries };
}

function isInsideSkippedElement(node: Node, root: HTMLElement): boolean {
  let cur: Node | null = node.parentNode;
  while (cur && cur !== root) {
    if (cur.nodeType === Node.ELEMENT_NODE && SKIP_TEXT_ANCESTORS.has((cur as Element).tagName)) {
      return true;
    }
    cur = cur.parentNode;
  }
  return false;
}

/**
 * Replace placeholders left by `extractMarkdownMath` inside `host` after
 * HTML rendering and sanitization.
 *
 * - Text nodes outside `<pre>` / `<code>` get `<span class="gn-math">` elements
 *   whose `textContent` is set safely (never `innerHTML`), and those spans are
 *   returned so only explicit math nodes are passed to MathJax.
 * - Any placeholder inside `<pre>`, `<code>`, or an element attribute (such as
 *   `<img alt>` or indented code blocks) is restored verbatim as plain text.
 */
export function hydrateMathPlaceholders(
  host: HTMLElement,
  extracted: ExtractedMath,
): HTMLElement[] {
  if (extracted.entries.length === 0 || !extracted.prefix) return [];

  const { prefix, entries } = extracted;
  const tokenRe = new RegExp(`${prefix}(\\d+)END`, 'g');
  const doc = host.ownerDocument;
  const mathNodes: HTMLElement[] = [];

  // Restore any placeholders that landed in attributes (e.g. `<img alt>` or `title`).
  for (const el of host.querySelectorAll('*')) {
    for (const attr of Array.from(el.attributes)) {
      if (attr.value.includes(prefix)) {
        el.setAttribute(
          attr.name,
          attr.value.replace(tokenRe, (whole, id: string) => entries[Number(id)]?.source ?? whole),
        );
      }
    }
  }

  // Collect text nodes first since we mutate the DOM while hydrating.
  const textNodes: Text[] = [];
  const walker = doc.createTreeWalker(host, NodeFilter.SHOW_TEXT);
  let cur: Node | null = walker.nextNode();
  while (cur) {
    if (cur.nodeValue && cur.nodeValue.includes(prefix)) {
      textNodes.push(cur as Text);
    }
    cur = walker.nextNode();
  }

  for (const textNode of textNodes) {
    const value = textNode.nodeValue ?? '';
    if (isInsideSkippedElement(textNode, host)) {
      textNode.nodeValue = value.replace(
        tokenRe,
        (whole, id: string) => entries[Number(id)]?.source ?? whole,
      );
      continue;
    }
    const frag = doc.createDocumentFragment();
    let lastIndex = 0;
    tokenRe.lastIndex = 0;
    let m: RegExpExecArray | null;
    while ((m = tokenRe.exec(value)) !== null) {
      if (m.index > lastIndex) {
        frag.appendChild(doc.createTextNode(value.slice(lastIndex, m.index)));
      }
      const entry = entries[Number(m[1])];
      if (entry) {
        const span = doc.createElement('span');
        span.className = entry.display ? 'gn-math gn-math-display' : 'gn-math gn-math-inline';
        span.textContent = entry.raw;
        mathNodes.push(span);
        frag.appendChild(span);
      } else {
        frag.appendChild(doc.createTextNode(m[0]));
      }
      lastIndex = m.index + m[0].length;
    }
    if (lastIndex < value.length) {
      frag.appendChild(doc.createTextNode(value.slice(lastIndex)));
    }
    textNode.parentNode?.replaceChild(frag, textNode);
  }

  return mathNodes;
}
