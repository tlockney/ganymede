## 2026-12-15, Kernel protocols page (#1136)

docs/kernel-protocols.md is the language-neutral spec a kernel author needs
without reading cdp-kernel (#1096): the run contract (`GANYMEDE_PARAMS`, named
results), the table data resource and the `ganymede.table.v1` paging comm, and
short summaries of the host and device APIs with links to their full specs.
Every shape was taken from the code that sends or reads it: the server's
`params.rs`, `results.rs` and `run.rs`, cdp-kernel's `table.mjs` and
`table-paging.mjs`, and ganymede-ui's `table-output.ts`. Everything it
describes is in the latest release, so it has no "Unreleased" note.

The kernel and the viewer differ in small ways the page states as they are: the
kernel's reply echoes the requested `offset` and the viewer ignores it, and the
kernel clamps an offset past the end to an empty page. The two sort
comparisons are separate copies (`compareEncoded` in cdp-kernel,
`compareValues` in ganymede-ui) and treat a non-numeric value in a column of
unknown type slightly differently; the page describes the common rule.
