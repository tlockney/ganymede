## 2026-12-07, automate the viewer's touch checks and fix the page-size picker (#1275)

- New test in `e2e/variable-viewer.spec.ts`, run at iPad (820×1180) and
  iPhone (390×844) widths with touch: the breadcrumb's ⤢, the Table, Tree
  and Raw tabs, the First, Previous, Next and Last page buttons, the page
  size picker and Close are at least 44px tall and wide, and tapping each tab, paging by tap and tapping Close work.
- The iPhone run opens the notebook at iPad width, hides the sidebar, then
  narrows the window, since the phone sidebar floats over the notebook.
- Checked that the test fails when the pager's 44px touch rule is removed
  (First page measured 20px).
- The first WebKit run found the page-size picker 18px tall: WebKit draws
  a native select at its own height and ignores `min-height` (#1275). On a
  touch screen the viewer's picker now drops the native look
  (`appearance: none`) and draws its own chevron, so it takes the 44px.
  Chromium honored the rule, so the Chromium run had passed. The test also
  checks the chevron is drawn (it fails without it). Refs #1202.
