## 2026-12-13, SVG generic font families on Linux (#1131)

**Cause.** `svg.rs` loads system fonts into a `fontdb::Database`.
fontdb 0.24 walks every `<alias>` block in fontconfig's config; each one
overwrites the generic family (serif, sans-serif, monospace, cursive,
fantasy) with that block's first entry, installed or not, so the last
alias block for a generic wins (not necessarily what `fc-match` returns). On a host without that family,
`<text font-family="sans-serif">` matched no face and drew nothing.

**Fix.** `system_fonts()` loads the system fonts, then
`fix_generic_families` checks each generic with a `Database::query`. A
generic that finds no face is pointed at the first installed family from a
short fixed preference list (DejaVu, Liberation, Noto, platform fonts,
then FreeFont, Bitstream Vera, Roboto, Nimbus and TeX Gyre). The list is fixed because fontdb
doesn't expose fontconfig's alias list, so the fix can't walk it.
Sans-serif goes first; if none of its list is installed it takes a face
that isn't monospaced, else the first face. Monospace falls back to any
monospaced face, then to the sans-serif choice; serif, cursive and fantasy
fall back to the sans-serif choice. Generics that already resolve are
untouched, and an empty database is left as is. No new dependencies.

**Tests.** A database with all five generics set to a missing family is
fixed, all generics then resolve, and `<text font-family="sans-serif">`
rendered through it draws ink. Two deterministic tests build a database with
`push_face_info`, using a real font file's source under family names on no
list ("Unlisted Mono 1131", monospaced, pushed first, then "Unlisted Sans
1131"): sans-serif skips the monospaced face, monospace takes it, and serif
follows sans-serif; with only proportional unlisted faces, monospace falls
back to the sans-serif choice; with only a monospaced unlisted face, sans-serif
takes it anyway. Removing the any-face fallback, the
non-monospaced preference, or the any-monospaced-face fallback each fails
one of them. A resolving generic is unchanged, and an empty
database keeps every generic name. An end-to-end test runs the real
`to_png` in a child process (the test binary re-run with `FONTCONFIG_FILE`
set to a fonts.conf preferring a missing family for sans-serif and serif).
It is a child because env vars are process-global (`set_var` is unsafe in
edition 2024 and races other tests) and the static `FONTS` cell loads once.
It runs on Linux only and skips when the font directories hold no fonts; the other tests skip on a host with no fonts.
