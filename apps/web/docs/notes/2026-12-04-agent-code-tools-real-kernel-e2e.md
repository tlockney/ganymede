## 2026-12-04, Agent code tools tested against a real cdp-kernel (#1174)

#1151's `code_check` and `code_definition` were tested with fake kernels
only. This adds an e2e test that drives the same objects against the
server's real `cdp-node` kernel, one level below the agent.

### Design

A spec can't reach the agent's language service from the page, and a
production window hook is not wanted. So there is a build mode for tests:

- `npm run build:e2e` is `tsc -p . && vite build --mode e2e`. `vite.config.ts`
  treats `e2e` as the normal app (only `quicklook` and `runner` are special).
- `src/lib/e2e-hooks.ts` has `E2E_HOOKS` (`import.meta.env.MODE === 'e2e'`)
  and `exposeForE2E(name, value)`, which sets `window.__ganymedeE2E[name]`
  and returns a remover (it deletes the entry only if it still holds that
  value). Every call site sits inside `if (E2E_HOOKS)`, so a production
  build folds it away.
- `NotebookPane` registers `agentLanguage:<path>` while a notebook is open.
  It calls the controller's existing `languageService()`, so the test uses
  the pane's own `createAgentLanguageService(notebook, typeErrors, language)`
  and nothing is built twice.
- Production builds carry no hook. `scripts/check-no-e2e-hooks.mjs` fails
  if any file in `dist/` contains `__ganymedeE2E`; CI's `build` job runs it
  after `npm run build`.
- The e2e jobs (`ci.yml`, `e2e-webkit.yml`, `e2e-cdp-kernel-main.yml`) build
  with `build:e2e`. `release.yml` and the other builds stay plain.
  `scripts/ci-changes.sh` needed no change: `src/` and `scripts/` paths
  fall to the default case, which runs every job.
- CONTRIBUTING.md, docs/architecture.md and the comment in
  `playwright.config.ts` say to build with `build:e2e` before `npm run e2e`.

### What the test covers

`e2e/language-features.spec.ts`, "agent code tools: check and definition
against the real kernel": a notebook with a Markdown cell, a code cell
(`const answer: number = 42;`), a Markdown cell, a code cell
(`answer.toFixed(1);`) and a last code cell (`1;`). Only the last one runs
(`ControlOrMeta+Enter`, so it also runs on a Mac and in nightly WebKit), to
start the kernel; the test then asserts that the first and second code cells
have no execution count.

- `check('const n: number = "x";')` returns an error diagnostic whose message
  mentions the type mismatch; `check('const ok: number = 1;')` returns `[]`;
  no `.cm-lintRange` appears on any cell.
- `definition(3, 2)` (notebook index 3) returns spots that all name notebook
  cell 1, one of which covers `answer`. The defining cell is code cell 0 to
  the kernel, so a mapping that returned the kernel's index would fail.
  `definition(2, 0)` (a Markdown cell) returns null.
- With no hook (a plain build), the test fails and says to build with
  `npm run build:e2e`; it never skips.

### What was run

- Server 0.19.1 and `@tlockney/cdp-kernel@0.18.0` (the versions CI pins).
- `npx playwright test e2e/language-features.spec.ts`: 2 passed.
- With the `exposeForE2E` registration commented out and `build:e2e`
  rebuilt, the new test failed with the "build with `npm run build:e2e`"
  message; restored, it passed.
- `node scripts/check-no-e2e-hooks.mjs` failed after `build:e2e` and passed
  after the plain `npm run build`.
- Full Chromium suite on the `build:e2e` build: 183 passed, 3 failed
  (`recovery.spec.ts` twice, `webkit-duckdb-console.spec.ts`). The same three
  fail on a plain build of origin/main in this container, so they are not
  from this change.
- `npm run check`, `npm test` and `npm run build` pass.
- After the pre-push review: with the test's new fixture, changing
  `createAgentLanguageService` to return the kernel's code-cell index fails
  the test; restored, `e2e/language-features.spec.ts` passes 2 of 2.
