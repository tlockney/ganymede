## 2026-11-29, review eval follow-ups (#821)

Closed the five pre-baseline review-eval follow-up items tracked on #821
from the #828 review and Gaps entries 19 to 21:

- **Fixed inverted finding text (`evals/review/cases/ganymede-827-copy-test.json`).**
  Changed `"fails every test"` to `"fails no test"` so the judge scores
  against the actual defect rather than its negation.
- **Paginated issue comments (`evals/review/issue-mcp.mjs`).**
  `ghGet` now runs `gh api --paginate --slurp` for `get_comments` (leaving
  single-object `get` unpaginated) and flattens the resulting array of page
  arrays (`flattenPages`) into a single JSON array before `beforeDate`
  filters it. Using `--slurp` avoids concatenated `[...][...]` JSON output
  across pages, handles empty `[[]]` and single-page responses cleanly, and
  fails loudly if an unslurped or non-array payload arrives.
- **Added cases for Gaps entries 19, 20, and 21.** Added
  `ganymede-827-lock-test.json`, `ganymede-827-copy-others.json`, and
  `ganymede-827-move-lock.json`, all class E (`missed`) cases from #827.
  Because commit `61f91d6` merged `main` at `bd2dabb` (#828) into the #827
  branch, all three use `bd2dabb8203938cd63cfe86966a2b7d1b3191941` as
  `base` (their true merge-base with `main`), keeping each diff scoped to
  #827's 15 files instead of pulling #828's diff in alongside it. Updated
  the counts in `evals/review/README.md` to 10 `known`, 11 `missed`, 5
  `clean` (25 findings).
