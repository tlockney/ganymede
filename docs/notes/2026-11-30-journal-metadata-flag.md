## 2026-11-30, notebook-level journal metadata flag (#1057)

Notebooks created through `ganymede mcp`'s `notebook_open` (`Notebooks::create`
in `crates/ganymede-server/src/mcp.rs`) now write `metadata.ganymede.journal =
true` alongside any `kernelspec` metadata, so frontends recognize newly created
journals immediately — before the agent writes its first cell with
`metadata.ganymede.agent` — and future "Convert to Journal" workflows share the
same explicit notebook-level marker. Opening an existing notebook leaves its
metadata untouched.

Published HTML downloadable notebook copies (`Page::notebook_copy` in
`crates/ganymede-nbformat/src/html.rs`) preserve `metadata.ganymede.journal =
true` when set while continuing to strip all other `metadata.ganymede` keys
(such as `params`) and ignoring non-`true` values. `Page::new`'s `self.journal`
continues to check cell-level `metadata.ganymede.agent` so the exported
"Marked cells were written by a person; the rest by the agent" legend only
appears when agent cells are actually present.

Verified with `cargo fmt --check`, `cargo clippy -p ganymede-nbformat -p
ganymede-server --tests -- -D warnings`, `cargo test -p ganymede-nbformat`, and
`cargo test -p ganymede-server --test http mcp_`.
