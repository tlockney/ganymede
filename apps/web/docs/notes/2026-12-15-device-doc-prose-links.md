## 2026-12-15, link device.* methods in the prose of docs/device.md (#1389)

The generated table in [`docs/device.md`](../device.md) already linked each
method to its entry in the `device` reference. The prose now links too: the
first mention of a method in each section (`device.on`, `device.has()`,
`device.info()`, `device.folders.pick()`, `device.shortcuts.run()`, the Vision
methods, the `device.secrets` methods and so on) points at the same
`https://ganymede-server.com/docs/cell-api/device#<slug>` anchor, which is
VitePress's slug of the reference heading. Later mentions stay plain.

`scripts/device-table.test.mjs` now checks every `cell-api/device#anchor`
link in the whole of `docs/device.md`, not only the table's, against the
headings in `packages/device/docs/reference.md`. Renaming a method there
without updating the doc fails `npm test`.
