/**
 * Code inside agent tool cards (#1139). A `kernel_execute` card shows its
 * `code` argument as a highlighted block in the open notebook's kernel
 * language; `shell_run` shows its `command` as Bash. Everything else stays
 * in the card's pretty-printed JSON.
 */

export interface ToolCodeBlock {
  /** The argument's text, shown as the highlighted block. */
  readonly code: string;
  /** The fence info word for the highlighter; empty means plain text. */
  readonly language: string;
}

/** The argument a tool shows as code, and the language it runs as. */
const CODE_ARGUMENTS: Record<string, { key: string; language?: string }> = {
  kernel_execute: { key: 'code' },
  shell_run: { key: 'command', language: 'bash' },
};

/**
 * Splits a tool call's arguments into the code argument and the JSON block
 * of everything else. Tools without a code argument return `code: null` and
 * an empty `rest`; the card renders them the way it always has.
 */
export function splitToolCode(
  name: string,
  args: Record<string, unknown>,
  kernelLanguage?: string,
): { code: ToolCodeBlock | null; rest: string } {
  const spec = CODE_ARGUMENTS[name];
  const value = spec ? args[spec.key] : undefined;
  // An empty string (a call whose arguments are still streaming) is not a
  // code block yet: the card renders as it does for other tools.
  if (!spec || typeof value !== 'string' || value === '') return { code: null, rest: '' };
  const rest = { ...args };
  delete rest[spec.key];
  let restText = '';
  try {
    if (Object.keys(rest).length > 0) restText = JSON.stringify(rest, null, 2);
  } catch {
    restText = '';
  }
  return {
    code: { code: value, language: spec.language ?? kernelLanguage ?? '' },
    rest: restText,
  };
}
