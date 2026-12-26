## 2026-12-24, App screenshot script and doc paths after the repo merge (#1252)

`docs/scripts/app-screenshots.sh` no longer takes a ganymede-ui checkout:
it is `app-screenshots.sh [flags] [OUT_DIR]` and bootstraps `apps/apple` in
this tree. `bootstrap.sh` builds from the tree by default, so the script no
longer reads `GANYMEDE_REF` from `ci.yml` or clones a ganymede commit.

Docs, usage text, error messages and comments that gave `apple/...` paths as
from the repository root now give `apps/apple/...`.

The script was checked with stubbed `bootstrap.sh`, `capture-screenshots.sh`
and `npm`, not on a Mac. #1252 stays open for a run on a Mac and for the
book, which is generated outside the repository.
