## 2026-11-29, review eval Gap 29 case (#821)

Added the review replay eval case for `review-prompt.md` Gap 29
(`tlockney/ganymede-ui#667`, tracked in the 2026-11-17 comment on #821) and
extended the harness with the minimal support needed to replay it faithfully:

- **Optional `extraIssues` (`evals/review/cases.mjs`, `issue-mcp.mjs`,
  `tools.mjs`, `run.mjs`).** A case can now declare `extraIssues: [{ repo,
  number }]` for other issues the diff or PR references (here
  `tlockney/ganymede-ui#399`). `caseIssues` deduplicates the main issue and
  extras; `issue-mcp.mjs` passes them through `CASE_EXTRA_ISSUES` and enforces
  the exact allowlist and `beforeDate` comment cutoff on every allowed issue
  (without listing extra issues in denial messages, avoiding steering);
  `tools.mjs` adds exact `Bash(gh api repos/<repo>/issues/<n>)` rules (never
  `/comments`, so comments stay date-filtered); and `checkIssues` verifies
  `gh` can read every allowed issue before runs start. Verified against live
  GitHub that `#399`'s live body does not mention `#666` and its `#666`
  by-hand item was added in comment `6962451884` (`2026-11-17T22:10:43Z`),
  after head `94b0b1de` (`2026-11-17T21:52:50Z`), so `beforeDate` hides it
  without needing a body snapshot.
- **Optional `prBody` (`evals/review/cases.mjs`, `run.mjs`).** Cases whose
  defect depends on PR text (such as `Closes #666` and the Verification
  checklist claiming the by-hand check is tracked on `#399`) can supply
  `prBody`, appended as `PR_BODY:` before `DIFF` in `assemblePrompt`. Cases
  that omit `prBody` produce byte-identical prompts.
- **New case `evals/review/cases/ganymede-ui-667.json`.** Class `D`
  (`Docs and process`), `Medium`, `missed`, diffing `2c4f3403` (the sole
  parent and merge-base on `main`) to `94b0b1de` (passed pre-push review,
  flagged by GitHub review `5947460898`). Brings the set to 27 cases (10
  `known`, 12 `missed`, 5 `clean`; 26 findings).
- **README updates (`evals/review/README.md`).** Documented `extraIssues` and
  `prBody`, updated counts, and clarified the baseline cost sentence from PR
  #1044's review nit (`The 21-case baseline at 2 runs (42 reviews)...`).
- **Lock exit-listener cleanup (`evals/review/store.mjs`).** Adding another
  `runEval` test in `run.test.mjs` tripped Node's `MaxListenersExceededWarning`
  (11 `exit` listeners on `process`) because `lock()`'s `release` never
  removed its `exit` listener; `release()` now calls `process.off("exit",
  release)`.
