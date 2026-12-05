## 2026-12-05, iPad sidebar Reference tab in the app docs (#1078)

ganymede-ui#1160 adds a Reference tab to the iPad sidebar (and the Mac's):
an index of the bundled cell API reference whose entries open in a
main-view tab. The `**Unreleased in ganymede-ui.**` note in `docs/app.md`
listed the iPad sidebar tabs as Files, Find, Running, Recents and
Journals; it now names the Reference tab too, under the same note, since
no ganymede-ui release has it yet.

The same note now also names the iPhone's Help › API Reference row from
#1160. The Mac sidebar list in `docs/app.md` and the Mac screenshot alt
texts in `docs/app.md` and `site/index.html` stay right until ganymede-ui
releases #1160, so they get `<!-- **Unreleased in ganymede-ui.** ... -->`
markers instead, for its release script to list.
