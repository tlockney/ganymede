## 2026-12-13, SVG generic font families on Linux (#1131)

**Cause.** `svg.rs` loads system fonts into a `fontdb::Database`.
fontdb 0.24 sets each generic family (serif, sans-serif, monospace,
cursive, fantasy) to the first family fontconfig's alias list prefers,
whether or not it is installed. On a host without that family,
`<text font-family="sans-serif">` matched no face and drew nothing.

**Fix.** `system_fonts()` loads the system fonts, then
`fix_generic_families` checks each generic with a `Database::query`. A
generic that finds no face is pointed at the first installed family from a
short preference list (DejaVu, Liberation, Noto, then platform fonts).
Sans-serif goes first; if none of its list is installed it takes the first
face in the database. Serif and monospace fall back to the sans-serif
choice, and so do cursive and fantasy. Generics that already resolve are
untouched, and an empty database is left as is. No new dependencies.

**Tests.** A database with sans-serif set to a missing family is fixed,
all generics then resolve, and `<text font-family="sans-serif">` rendered
through it draws ink. Another test checks a resolving generic is
unchanged, and one that an empty database is a no-op. The tests don't use
`FONTCONFIG_FILE` as the issue suggested: env vars are process-global
(`set_var` is unsafe in edition 2024 and races other tests) and the static
`FONTS` cell loads once. Setting the generic to a missing family gives the
same state fontdb builds from such a fonts.conf. The tests skip on a host
with no fonts.
