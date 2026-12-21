## 2026-12-04, reference_read picks the best match tier across pages (#1191)

Two follow-ups from the review of #1189 (which added `reference_read`, #1158).

### What changed

`reference_read` with `entry` and no `page` now compares match tiers across
pages. Before, any entry matching on two pages failed as "matches entries
on several pages", even when one page matched exactly and the other only as
a prefix: `host` and `prompt` failed because jupyter has the entry and
another page has `HostEvents` or `PromptOptions`. `widget` still asks for a
page: it is exact on both jupyter (`jupyter.widget(options)`) and device
(`device.widget`), two different APIs; only the `WidgetOptions` prefix match
stopped counting. Now only the pages whose best tier is the lowest count.
One page left reads as it does for a single page (its body, or the
ambiguous answer if several of its entries tie). Several pages left still
fail, and now list each page's matches with `Parent > Child` where names
repeat, so the agent can pass them back. Tier semantics and the
`Parent > Child` query are unchanged; `bestMatches` became `bestMatch`,
which also returns the tier.

A clipped `##` entry (for example `device.secrets`, 8.7 KB) that holds
`###` entries now ends with `Read single entries with reference_read(page,
entry).` after the `[... N more characters]` marker. `###` entries and `##`
entries without children are unchanged. Both the page+entry and the
no-page path go through one `entryAnswer` helper.

No change to the tool's name, parameters or description, the index, or page
answers. The existing Unreleased note on `reference_read` covers it.

### Verified

`reference-tool.test.ts` covers the case table: exact or case-insensitive on
one page and prefix on another, exact on both, prefix on both, repeated
names, ambiguity on the winning page only, and the hint on a long `##`
with and without `###` entries, a long `###`, and a short `##`. A test reads
`host` and `prompt` against the real bundled jupyter, widgets and device
pages, and checks that `widget` there lists both `jupyter.widget(options)`
and `device.widget`. Run with the source change stashed, the new
behavior tests fail.
