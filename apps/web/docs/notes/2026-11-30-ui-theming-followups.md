## 2026-11-30, UI theming review follow-ups (#1046)

Follow-up from Round 2 review of #1003 (`Refs #856`):

- Posted the native theming and WebKit HTML output-frame sync by-hand
  verification checklists on `#399` (Mac) and `#273` (iPad/iPhone), covering
  the unchanged Ganymede default, all four curated themes in Light and Dark,
  forced appearance overriding the OS setting, live switching with an open
  notebook (including HTML iframe and SVG outputs), and persistence across
  relaunch.
- Added unit tests in
  [`src/lib/output-frames.test.ts`](../../src/lib/output-frames.test.ts)
  exercising `renderFrame`'s `load`-time theme resync handler in
  [`src/lib/output-frames.ts`](../../src/lib/output-frames.ts): resyncing when
  `data-scheme` or `--text` changes before `load` (both before and after the
  `MutationObserver` runs, and `{ once: true }` teardown), skipping
  `postMessage` when nothing changed, and skipping when the frame was
  disposed/forgotten before `load`.
