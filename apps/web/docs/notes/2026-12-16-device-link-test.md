## 2026-12-16, device.md link test sees mentions without parentheses (#1425)

`scripts/device-table.test.mjs` checks that the first mention of each
`device.*` method in every section of docs/device.md links to the cell API
reference. It matched only spans like `` `device.x.y(` ``, so a first
mention written as `` `device.photos.save` `` could lose its link without a
failure. It now matches a backticked `device.<name>` with or without the
call's parentheses, and still checks only names in `SUPPORT`, so a
namespace mention (`device.contacts`) stays out.

The wider check found two first mentions that weren't linked:
`device.ui.alert` in the server-kernel prompts section and
`device.widget.update` after the support table. Both link to their
reference entries now.
