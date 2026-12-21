## 2026-12-02, Graphviz example pinned for the Deno kernel (#1128)

The Examples workflow's `kernels (deno)` job started failing on 2026-12-01 in
`03 Charts and Diagrams`: the Graphviz cell threw "Graphviz text measurement
requires a Canvas 2D context". Node and Bun passed, and cdp-kernel hadn't
changed.

Cause: `@hpcc-js/wasm-graphviz` 1.32.0 (published 2026-11-30) measures label
text with a canvas. `Graphviz.load()` turns that on whenever `OffscreenCanvas`
exists, and Deno 2 defines `OffscreenCanvas` but its `getContext("2d")`
returns `null`, so the constructor throws. 1.30.0, the previous release, has no
canvas code. Checked by loading both versions in Deno 2.9.8: 1.30.0 renders,
1.32.0 throws.

Fix: the notebook imports `npm:@hpcc-js/wasm-graphviz@1.30.0` instead of `@1`,
as the Plot import is already pinned. Rerunning the notebook with 1.30.0 left
its saved outputs unchanged. Browsers have a real 2D context, so the apps
could use 1.32.0, but one version for every kernel keeps the example's output
the same everywhere. Move the pin when a release falls back to the old
measurement where the 2D context is missing.
