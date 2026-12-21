// Code-point conversions for the agent's code tools (#1151).
//
// The kernel counts cursor positions, inspect and completion ranges, and
// the app's type errors in code points (what Jupyter means by character),
// while JavaScript indexes strings in UTF-16 units. These convert between
// the two, and between offsets and the 1-based line and column the kernel
// reports definitions in.

function isLowSurrogate(unit: number): boolean {
  return unit >= 0xdc00 && unit <= 0xdfff;
}

function isPair(code: string, index: number): boolean {
  const lead = code.charCodeAt(index);
  return (
    lead >= 0xd800 &&
    lead <= 0xdbff &&
    index + 1 < code.length &&
    isLowSurrogate(code.charCodeAt(index + 1))
  );
}

/** The number of code points in `code`. */
export function codePointLength(code: string): number {
  let length = 0;
  for (let index = 0; index < code.length; index++) {
    if (isPair(code, index)) index++;
    length++;
  }
  return length;
}

/** A code-point offset into `code` as a UTF-16 index, clamped to the text. */
export function codePointToOffset(code: string, offset: number): number {
  if (offset <= 0) return 0;
  let index = 0;
  for (let point = 0; point < offset && index < code.length; point++) {
    index += isPair(code, index) ? 2 : 1;
  }
  return index;
}

/** A UTF-16 index into `code` as a code-point offset, clamped to the text. */
export function offsetToCodePoint(code: string, offset: number): number {
  const end = Math.min(Math.max(offset, 0), code.length);
  let point = 0;
  for (let index = 0; index < end; point++) {
    index += isPair(code, index) ? 2 : 1;
  }
  return point;
}

/**
 * The 1-based line and column (in code points) of a UTF-16 `offset` into
 * `code`. A column counts from 1 at the line's first character.
 */
export function offsetToLineColumn(code: string, offset: number): { line: number; column: number } {
  const end = Math.min(Math.max(offset, 0), code.length);
  let line = 1;
  let column = 1;
  for (let index = 0; index < end; index++) {
    if (code.charCodeAt(index) === 10) {
      line++;
      column = 1;
      continue;
    }
    if (isPair(code, index)) index++;
    column++;
  }
  return { line, column };
}

/**
 * The code-point offset of a 1-based `line` and `column` in `code`, or null
 * when either is outside the code. A column may be one past the line's last
 * character, the position after it, as in an editor.
 */
export function lineColumnToCodePoint(code: string, line: number, column: number): number | null {
  if (!Number.isInteger(line) || !Number.isInteger(column) || line < 1 || column < 1) return null;
  const lines = code.split('\n');
  const text = lines[line - 1];
  if (text === undefined) return null;
  const length = codePointLength(text);
  if (column > length + 1) return null;
  let offset = 0;
  for (let index = 0; index < line - 1; index++) offset += codePointLength(lines[index]!) + 1;
  return offset + column - 1;
}

/** The text of the 1-based `line` in `code`, or `''` past the end. */
export function lineText(code: string, line: number): string {
  return code.split('\n')[line - 1] ?? '';
}
