## 2026-11-28, blank lines around tables when editing ganymede.toml (#998)

Follow-up from the review of PR #997 (#995, shared config file).

Investigation against `toml_edit 0.25.19+spec-1.1.0` (`e14c5a2`) showed that
`config_file::apply` already keeps blank lines before existing `[table]`
headers when editing a file that starts with top-level keys, both with and
without comments above the tables: `toml_edit`'s parser stores the blank
line in each table's `decor.prefix` (`"\n# Tailnet peers.\n"` or `"\n"`)
and `visit_table` writes it verbatim after the previous line's newline.

Two real spacing edges did show up at the boundary before the first
`[table]` header:

- **Adding the first top-level key to a table-only file.** When the file
  starts with `[tailscale]` (or `# Tailnet peers.\n[tailscale]`, or a
  nested header such as `[kernel_providers.reserve]`), that first table's
  parsed `decor.prefix` has no leading newline (`""` or
  `"# Tailnet peers.\n"`). Adding a top-level key (`{"port": 2}`) places
  it before the table with no blank line between them, because `toml_edit`
  only applies its `"\n"` default when a table's prefix is unset.
- **Removing everything before the first `[table]`.** Deleting the last
  top-level key (`{"port": null}`) or deleting the first table
  (`{"tailscale": null}`) left the next table's `"\n"` separator prefix at
  the top of the file as an orphaned leading blank line.

`apply_to` now tracks whether the root table had values and whether the
file started with a blank line, then runs `keep_first_table_spacing` after
`merge_table`. It finds the first visible table in `DocumentMut`'s display
order (`first_visible_table_path`, matching `toml_edit`'s position sort
and skipping empty implicit parents):

- If top-level keys were added where there were none and the first table's
  explicit prefix does not start with a newline, prepend `"\n"`.
- If no top-level keys remain and the file did not originally start with a
  blank line, strip a single leading newline from the first table's prefix.

Tests in `crates/ganymede-server/src/config_file.rs`:

- `blank_lines_between_tables_survive_edits`: covers blank-line-separated
  tables both with and without comments above them when editing a top-level
  key, adding a top-level key, and merging into existing tables.
- `adding_a_top_level_key_before_tables_keeps_a_blank_line`: covers adding
  a top-level key to table-only files (with comments, without comments, and
  with a nested header under an implicit parent table).
- `removing_everything_before_a_table_leaves_no_leading_blank_line`: covers
  removing the last top-level key (with and without comments on the table)
  and removing the first table.

Removing the `keep_first_table_spacing` call in `apply_to` fails both
`adding_a_top_level_key_before_tables_keeps_a_blank_line` and
`removing_everything_before_a_table_leaves_no_leading_blank_line`.
