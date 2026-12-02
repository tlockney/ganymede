## 2026-12-02, Markdown math: a `--` setext underline is a block boundary (#1116)

`isSetextUnderlineStart` in [`src/lib/markdown-math.ts`](../../src/lib/markdown-math.ts) accepted only `=` underlines. A level-2 setext underline of exactly `--` is neither a thematic break (that needs three) nor a list marker, so `Price $10\n--\nNormal cost$` still matched as math across it, and in ``Title `a\n--\nb` and $y$`` the backtick span still crossed it and hid `$y$`. The helper now accepts a run of one character, `=` or `-`, with up to three leading spaces and trailing blanks, as CommonMark defines a setext underline. `isInlineMathLineBreakBoundary` and the backtick search share it, so both stop at the underline.

Tests in [`src/lib/markdown-math.test.ts`](../../src/lib/markdown-math.test.ts) cover `--` with and without indent and trailing blanks, the backtick case, and the inverses: `a -- b` inside a paragraph line, a `-- b` line, and a mixed `-=` line still let the span cross, and a code span across a `-- b` line still pairs. Mutations, both caught: accepting only `=`, and accepting a mix of `=` and `-` on one line.

Also trimmed the first paragraph of [`2026-12-01-markdown-math-followups.md`](2026-12-01-markdown-math-followups.md), which still described the removed `isInAtxHeadingLine` helper and said only a single `$` ends at the heading.

Commands: `npm ci`, `npm run check`, `npm test`, `npm run build`. `npm run e2e` was not run here: this container has no `ganymede` binary or `cdp-node` kernelspec, so the end-to-end suite is left to CI.
