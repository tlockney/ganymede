/**
 * Longer fences and values stay plain text, like long streaming replies (#1139). Lives apart
 * from `code-highlight.ts` so a component can check the limit without loading CodeMirror.
 */
export const MAX_HIGHLIGHTED_CODE_LENGTH = 20_000;
