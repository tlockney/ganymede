## 2026-12-20, Chart gallery on the site (#1186)

cdp-kernel's chart gallery (`docs/charts.md` and its 29-example notebook) is
now a page at `/docs/cell-api/charts`, after `jupyter` in Cell APIs.
`fetch-cell-api` copies it like the reference pages, with the outputs the
notebook saved after each `ts cell` block; its links to cdp-kernel's guides
go to cdp-kernel.org.

Five examples are Plotly. Their outputs carry the figure JSON, an HTML
script that loads plotly.js, and a text summary. `output()` in
`fetch-examples.mjs` now checks for the figure before images and HTML and
writes a `.nb-plotly` element (escaped, `v-pre`) with the summary in a
`<pre>`. `theme/plotly.ts`, a copy of cdp-kernel's, draws the figure from
plotly.js's CDN (pinned with an integrity hash, as there) and marks it
`nb-plotly-drawn`, which hides the summary; if the load fails the summary
stays. The figure keeps a light panel in dark mode, like other outputs. The
examples pages get this too. The page uses only released cdp-kernel
features, so it has no Unreleased note.

Fix round: Plotly sized a figure from its element, padding and border
included, so each figure grew about 78px a second, and padding added after
drawing pushed the SVG past its panel (clipped colorbars, a sideways scroll on
iPhone Safari). `drawPlotly` now draws in a bare `.nb-plotly-plot` div inside
the `.nb-plotly` panel, which keeps the padding and border, and marks the panel
drawn before drawing so the inner div measures the panel's content width.
cdp-kernel has the same fix: cdp-kernel#603 (its PR merges before this one).

On a touch screen (`(hover: none)`) the figures get no modebar: it can't hide
on hover there and covers the title. Phones lose its zoom and pan (touch
gestures do those) and its download and reset buttons. Elsewhere it shows on
hover, Plotly's default.
