## 2026-11-30, hide Notebook | Journal switch on basic notebooks (#1083)

Added dual journal detection (`hasJournalFlag` + `isJournalNotebook` in
`src/lib/journal.ts`) recognizing notebooks marked with
`metadata.ganymede.journal === true` as well as older journals and notebooks
carrying cell-level `metadata.ganymede.agent` provenance. `NotebookPane` uses
`isJournalNotebook` for the initial view, eyebrow, and a live-updated
`isJournal` property on `NotebookController` (observing notebook
`metadataChanged`, cell `metadataChanged`, and `cells.changed`), and `App.tsx`
forwards `isJournal` in `PageState` to the Apple apps.

The prominent `Notebook | Journal` segmented control now appears only for
journals or while Journal view is active — hiding it on basic notebooks in
Notebook view across the web toolbar (`Toolbar.tsx`, moving focus to More when
returning to Notebook unmounts the switch on a basic notebook) and all three
Apple platforms via `PageState.showsJournalPicker` (`NativeChrome.swift`,
`Touch/IPadToolbar.swift`, `IPadChrome.swift`, and `Touch/PhoneHeader.swift`).
**View as Journal / Open as Notebook** stays available for all notebooks in
the View menu, `⋯` More menu, and Command Palette so users can still enter
Journal view on a basic notebook (e.g. to collaborate with a local agent).

Verified locally with `npm run check` (`tsc` across app/e2e/packages/agent,
`check-notes`, `check-unreleased`, `device-table`, `eslint`, `prettier`),
`npm run build`, and Vitest (`journal.test.ts`, `native.test.ts`,
`Toolbar.test.tsx`, `NotebookPane.test.tsx`, `App.test.tsx`,
`JournalView.test.tsx`, `palette.test.ts`, `journals.test.ts`). Apple XCTest
(`PageStateTests.swift`) and Playwright E2E (`e2e/journal.spec.ts`) run in CI.
