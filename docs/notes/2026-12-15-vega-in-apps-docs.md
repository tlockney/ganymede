## 2026-12-15, Vega-Lite charts in the apps (tlockney/ganymede-ui#1386)

ganymede-ui now draws `application/vnd.vegalite.v5+json`, `.v6+json`,
`application/vnd.vega.v5+json` and `.v6+json` in the notebook and the
journal. `docs/data-output.md` said the apps don't draw Vega-Lite; it now
names the drawn types, with an `**Unreleased in ganymede-ui.**` note until
ganymede-ui releases. The published page (`ganymede nb publish`) still
doesn't draw them, and the text says so.
