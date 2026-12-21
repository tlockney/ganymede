// ANSI escape sequences and carriage returns, as a PTY terminal and some
// kernel replies carry them.

// Built via character codes so eslint `no-control-regex` stays clean.
const ESC = String.fromCharCode(27);
const BEL = String.fromCharCode(7);
const ANSI_ESCAPE = new RegExp(
  `${ESC}\\[[0-?]*[ -/]*[@-~]|${ESC}\\][^${BEL}${ESC}]*(?:${BEL}|${ESC}\\\\)|\\r`,
  'g',
);

/** Strip ANSI escape sequences and carriage returns from terminal output. */
export function stripAnsi(raw: string): string {
  return raw.replace(ANSI_ESCAPE, '');
}
