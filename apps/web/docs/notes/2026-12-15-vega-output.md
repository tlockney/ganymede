## 2026-12-15, Vega and Vega-Lite outputs (#1386)

Charts from altair or any kernel that emits `application/vnd.vegalite.v5+json`,
`.v6+json`, `application/vnd.vega.v5+json` or `.v6+json` now draw in the
notebook and the journal (both use the base rendermime in
`src/lib/jupyterlab.ts`). The expanded view has no chart target, so it
doesn't draw them; follow-up ganymede-ui#1399.

- `src/lib/vega-output.ts` compiles the spec with the app's vega 6.4.0 and
  vega-lite 6.5.0, draws it to an SVG string and shows that through the
  existing `ImageSVG` renderer (an `<img>`, so no script runs and it follows
  the theme's text color). The chart config uses `currentColor` and a
  transparent background; a spec's own `config` wins.
- Not `@jupyterlab/vega5-extension` (4.7.0): it pins vega 5, vega-lite 5 and
  vega-embed, a second copy of both libraries next to the vega 6 that
  `jupyter.chart` already ships. There is no vega6 extension on npm.
- One new dependency, `vega-interpreter` 2.3.2 (BSD-3-Clause, 50 kB
  unpacked, only dependency `vega-util`, already installed; same Vega
  organization as vega). Vega's default expression compiler uses
  `new Function`, which Quick Look's `preview.html` CSP forbids and which
  would run a notebook's expressions as code in the app's page. Rendering
  uses the interpreter for every output (`parse(..., { ast: true })`,
  `new View(..., { expr })`). A test runs a render with `Function` stubbed to
  throw.
- Bundle size: main chunk 1,581,192 to 1,583,734 bytes. Two new lazy chunks,
  vega (505 kB, 178 kB gzip) and vega-lite (298 kB), plus the small
  interpreter chunk (5 kB); both load on the first chart, no CDN. The trade-off:
  `kernel-modules` already serves its own copies of vega and vega-lite for
  `jupyter.chart` in the browser kernel, so the page now carries a second
  copy beside them (about 800 kB more in `dist`, only fetched when a chart
  draws). Sharing one copy would mean routing the page through the kernel's
  module URLs; not done here.
- An untrusted output may not fetch: the loader's `sanitize` rejects, and
  every data URL and image mark goes through it. Vega swallows a data failure
  into an empty dataset, so the tests check that nothing calls `fetch`. A
  trusted output resolves a relative data URL through the rendermime resolver
  (resolveUrl, then getDownloadUrl), as `@jupyterlab/vega5-extension` does.
- cdp-kernel's `jupyter.chart(spec, {spec: true})` sends the SVG and the
  Vega-Lite spec together, and this renderer outranks SVG. So when the bundle
  has `image/svg+xml` and the spec has a data URL that can't load (untrusted
  output, or the fetch fails), the kernel's SVG is shown. With no SVG, an
  untrusted chart shows a note under it: "Data not loaded: this notebook
  isn't trusted."
- Test gap: jsdom can't load images, so the image-mark test checks the SVG
  has an empty image href for an untrusted output, with no trusted control.
- A generation counter makes the newest `renderModel` win when two overlap,
  and a dispose before the chart resolves does nothing.
- Tests: `src/lib/vega-output.test.ts` (vitest + jsdom) draws an altair-shaped
  v5 bundle, a Vega spec, a bad then a good spec, the trust rules, a render
  with code generation blocked, dispose-before-resolve and overlapping
  renders. `e2e/offline-charts.spec.ts` draws a Vega-Lite display in the dark
  theme with the network blocked.
