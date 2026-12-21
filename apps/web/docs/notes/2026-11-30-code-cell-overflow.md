## 2026-11-30, code cell right-edge overflow (#1074)

Code cells with lines wider than the card overflowed past the card's right
border by 6 px (matching `--jp-cell-collapser-width`) on narrow desktop web
views (such as the Mac app's web view beside its native sidebar) and narrow
`601–719px` `.touch-ui` windows, and lost 6 px of their right padding on wider
and phone viewports. Collapsed code cells with a long first line also
overflowed past the card edge.

- In [`src/styles/jupyter.css`](../../src/styles/jupyter.css), added
  `min-width: 0` to `.notebook-page .jp-InputArea` so overriding JupyterLab's
  `overflow: hidden` to `overflow: visible` (for the floating cell toolbar
  capsule) no longer locks the `width: 100%` flex item above `calc(100% - 6px)`
  beside `.jp-InputCollapser`.
- Scoped the `@media (max-width: 719.98px)` `padding-right: 0` override on
  `.jp-CodeCell > .jp-Cell-inputWrapper` to `.touch-ui` so narrow non-touch
  desktop web views (`chrome=native`) retain the card's `14px` right margin.
- Added `min-width: 0` on `.notebook-page .jp-Placeholder` and
  `overflow: hidden` on `.notebook-page .jp-Placeholder-content` so collapsed
  placeholders shrink beside `.jp-Collapser` and clip long first lines inside
  the card.
- Added Playwright regression tests in
  [`e2e/cell-card.spec.ts`](../../e2e/cell-card.spec.ts) verifying expanded
  and collapsed long-line bounds and `elementFromPoint` hit-testing at `1280px`
  and `680px` (both `.touch-ui` and non-touch desktop).
