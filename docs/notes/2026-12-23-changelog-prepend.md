## 2026-12-23, the release prepends to CHANGELOG.md (#1236)

`scripts/release.sh` adds "Pick up ..." lines to each release's section of
`CHANGELOG.md` by hand, but the next release rebuilt the file from history
with `git cliff -o`, which dropped them. v0.24.0 lost six. They are back,
and from 0.23.0 down the file is the one v0.23.0 shipped. The 0.24.0
section also gains #1239, which merged after its release pull request but
before the tag.

The release now prepends only the new section, as the apps' changelog
already did. `scripts/prepend-changelog.sh` does it for both files: it
drops the version's section if a rerun finds one, prepends, and squeezes
the double blank line git-cliff leaves. A dry run prints the section.
Older sections are no longer rebuilt, so a change to the commit rules in
`cliff.toml` applies to new sections only.

The rebuild did have one use: a pull request merged after the release
branch was cut and before the tag reached the changelog at the next
release. The script now looks for those in the last tag, by their links,
and adds them to that release's section.

git-cliff takes the header off the existing file only when it matches the
configured one, so a change to `header` in `cliff.toml` has to be made in
`CHANGELOG.md` too.
