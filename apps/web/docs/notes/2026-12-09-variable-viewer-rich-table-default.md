## 2026-12-09, A jupyter.table value opens in the Variables viewer's Table view (#1252)

A cdp-kernel `jupyter.table(...)` value opened in the expanded Variables
viewer in Raw, with Table enabled but not chosen. The viewer picks its first
view before the rich bundle arrives, and `defaultModalView` picks Table only
for tabular types and expandable tabular collections. A `jupyter.table` value
is an `Object` with `variablesReference` 0, so it got Raw, even though its
bundle carries a DataResource table (#1202 expects those in Table).

`useVariableModal` now revisits the choice when the bundle arrives. In
`loadRich`, if the bundle has a table, the view is not Table (Raw, or a Tree a
breadcrumb restored), the target is not expandable and the person has not
picked a view at this level, the view becomes Table. A view counts as picked
when the person presses a view button. A fresh open (a new variable or kernel)
and a drill-in clear the flag. A level saves the flag in `ModalLevelState`
(`viewPicked`) when the person drills in from it, and a breadcrumb restores it,
so a restored Raw that the person chose stays Raw, while a restored view the
app chose moves to Table if that level's value is now a table value (for
example after a refresh turned an ancestor into one). When the picked view is no
longer available (Table with no table in the new bundle, Tree on a value that
is no longer expandable), `loadRich` clears the flag before it decides, since
the pick no longer applies, so a table in the bundle still takes over; a
refresh that forces a picked Tree to Raw clears it too. A value that is
expandable never switches on its own: its Raw stays Raw.
The stale-session guards run first, so a bundle that arrives after the person
moved on changes nothing.

Refresh no longer forces a non-expandable, non-tabular value to Raw when the
view is Table. It keeps Table and `loadRich` falls back to Raw if the new
bundle has no table (clearing the flag, so a table that returns on a later
refresh shows Table again). A refresh does not count as a pick. While the
bundle reloads, the Table button stays enabled when the view is Table (the
refresh clears the previous table, which would otherwise leave the pressed
button disabled), and the Table pane reads "Reading <name>…" instead of "No
entries".

Tests: `src/lib/useVariableModal.test.ts` covers a table bundle switching to
Table, an HTML/text/PNG bundle staying in Raw, a person's pick before the
bundle arrives, a stale bundle after opening another variable, a drill-in
after a pick (Tree) into a table value, a rerender with another variable after
a pick, a breadcrumb restoring a picked Raw and a not-picked view at a level
that a refresh made a table value, refresh in Table, a refresh that drops
and restores the table after a Table pick, a picked Tree restored or refreshed
onto a table value (Table), and a table arriving for a value that is
expandable again (stays Raw). `src/components/VariableModal.test.tsx`
covers the Raw/loading state before the bundle, the open in Table, and, on
refresh, the loading state and an enabled Table button. The e2e test
"shows cdp-kernel's rich values in Table and Raw" now expects Table to be
pressed when the dialog opens.
