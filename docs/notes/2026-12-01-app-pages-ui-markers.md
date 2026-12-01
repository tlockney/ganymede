## 2026-12-01, Markers for ganymede-ui's in-app Python kernel and iPad Find tab (#1063)

ganymede-ui's `main` now runs Pyodide as an in-app `python` kernel
beside the TypeScript one (ganymede-ui#292), gives the iPad one Find tab
in place of Search, Outline and the pinned outline card
(ganymede-ui#1073), and lists several folders in the iPad and iPhone
sidebar (ganymede-ui#465). Ganymede's pages still describe the released
apps, so the places that say otherwise get `**Unreleased in
ganymede-ui.**` notes instead of new text: `docs/app.md` (three
sections), `docs/in-app-kernel.md`, `docs/known-gaps.md` (two items),
`docs/architecture.md`, `docs/security.md`, `docs/ipados.md`, and the
landing page's iPad card as an HTML comment. ganymede-ui's next release
lists them and opens the issue to rewrite them. This also covers #1056.
