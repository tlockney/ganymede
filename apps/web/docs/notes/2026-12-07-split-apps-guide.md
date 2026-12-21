## 2026-12-07, Split the apps guide into pages (#1270)

`docs/apps.md` had grown to about 2,200 lines. It is now an overview
(intro, Install, Spotlight, Crash reports, Developer settings, and a
list of the other pages) plus eight pages beside it:
[`apps-mac.md`](../apps-mac.md),
[`apps-mac-automation.md`](../apps-mac-automation.md),
[`apps-ipad-iphone.md`](../apps-ipad-iphone.md),
[`apps-machines.md`](../apps-machines.md),
[`apps-code.md`](../apps-code.md),
[`apps-journal.md`](../apps-journal.md),
[`apps-duckdb.md`](../apps-duckdb.md) and
[`apps-publish.md`](../apps-publish.md).

The pages stay flat in `docs/` because Ganymede's site copies
`docs/*.md` only; tlockney/ganymede#1101 nests them in the site's
sidebar. `apps.md` keeps its URL, so the apps' Help › Apps Guide link
is unchanged.

The text moved by line range with a script, headings shifted one level
where a former `##` section became a page, and each `](#anchor)` link
rewritten to the page that now holds the anchor (a section that became
a page title links to the page). A check compared every non-blank line
of the old page with the new pages, ignoring heading marks and link
targets: nothing was lost; the only additions are the page titles, the
short intros and the overview's page list. Links into the old anchors
from `shortcuts.md`, `device.md`, `design/connected-machines.md` and the
README point to the new pages.
