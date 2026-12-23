## 2026-12-23, release.sh and a stale main-build tag (#1227)

`scripts/release.sh` exited with status 1 and no output on a Mac whose
local `main-build` tag was older than origin's. The rolling tag moves
with every main build, and `git fetch --tags` refuses to move a local
tag unless forced; `--quiet` hid its message. The fetches now pass
`--force`, and an ERR trap (with `set -E`, so it reaches functions)
names the failing command and line, since most of the script's commands
run quiet. Checked by hand: with a stale tag the dry run gets past the
fetch and the cdp-kernel pin check.
