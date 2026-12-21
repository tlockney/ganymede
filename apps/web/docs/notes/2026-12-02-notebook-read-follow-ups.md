## 2026-12-02, Agent notebook_read: surrogate and join tests, newline-only outputs (#1138)

Follow-ups from the review of #1136 (#1133), in [`packages/agent/src/tools.ts`](../../packages/agent/src/tools.ts):

- `describeCell` filtered empty outputs before trimming each output's trailing newline, so an output that was only `\n` became an empty string and showed as a blank line under `[output]`. It now trims first and filters after.
- Added a test for `clipText`'s surrogate-pair guard: a source of 9,999 ASCII characters then an emoji is cut before the emoji, never after its high surrogate.
- Added a test that a cell's outputs are joined with a newline (`a\nb`), which `join('')` would fail, and that a newline-only output between them is dropped. That test fails without the filter change.

Commands: `npm ci`, `npm run check`, `npm test`, `npm run build`. Nothing Playwright covers changed, so `npm run e2e` was not run.
