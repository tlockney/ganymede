// Tool result helpers shared by the notebook tools (#123) and the code
// tools (#1151): the shape pi-durable takes, and the clip every result
// goes through so one big answer can't flood the model.

/** The most characters any tool result keeps before it is clipped. */
export const MAX_TEXT = 4000;

/** `text` cut to `limit` characters, with a note on what was left out. */
export function clip(text: string, limit = MAX_TEXT): string {
  return text.length > limit
    ? `${text.slice(0, limit)}\n[... ${text.length - limit} more characters]`
    : text;
}

/** A tool result with one text block. */
export function text(value: string) {
  return { output: [{ type: 'text' as const, text: value }] };
}

/** A tool result that went wrong: the same text, flagged as an error. */
export function fail(message: string) {
  return { ...text(message), isError: true };
}
