## 2026-12-21, Import ganymede-ui with its history (#1184)

First step of merging ganymede-ui into this repository (#1183). Its whole
history comes in through one merge: `apple/` is now `apps/apple/` and the
rest of ganymede-ui is `apps/web/`. All 1,305 ganymede-ui commits are
there (`git rev-list --count <merge>^2`), with their authors, dates and
messages; `git log -- apps` shows the 1,189 that change files, as
`git log` does in ganymede-ui. Later app platforms get sibling
`apps/<platform>/` folders; shared code stays in `apps/web/` or the Rust
crates.

`scripts/import-ganymede-ui.sh` does the rewrite with `git filter-repo`.
It also turns each bare `#N` in the imported messages into
`ganymede-ui#N`, which GitHub doesn't link, so they neither mention nor
close this repository's issues; references written as
`tlockney/ganymede#N` stay as they were. Commit signatures are dropped by
the rewrite. It is deterministic, so until the cutover a re-run on
ganymede-ui's newer `main` gives the same commits plus the new ones;
merge a re-run without `--allow-unrelated-histories`, so git refuses
rather than importing the history twice if the commits came out
different.

ganymede-ui stays the place to change the apps until the cutover: don't
edit `apps/` here before then. Nothing in `apps/` builds or runs here yet:
its workflows sit inert in `apps/web/.github/`, and its scripts still
expect ganymede-ui's layout. The next step wires CI, path filters,
`.dockerignore` and the paths themselves; the repository files (README,
CLAUDE.md, CONTRIBUTING, CHANGELOG) merge later.
