## 2026-12-15, Vega-Lite charts in the apps (tlockney/ganymede-ui#1386)

ganymede-ui now draws `application/vnd.vegalite.v5+json`, `.v6+json`,
`application/vnd.vega.v5+json` and `.v6+json` in the notebook and the
journal. `docs/data-output.md` said the apps don't draw Vega-Lite; it now
names the drawn types, with an `**Unreleased in ganymede-ui.**` note until
ganymede-ui releases. The published page (`ganymede nb publish`) still
doesn't draw them, and the text says so.

Round two: the `{ spec: true }` paragraph in `docs/data-output.md` now says
the apps draw the spec (SVG when the data URL can't load), with the same
note. `docs/jupyter-api.md` is cdp-kernel's file (it has the same sentence
at line 669), not this repo's.
