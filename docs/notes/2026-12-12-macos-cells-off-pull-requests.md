## 2026-12-12, macOS e2e and workstation cells off pull requests (#1117)

Pull requests waited 15 to 40 minutes for a macOS runner before
`e2e (macos-latest)` and `workstation (macos-latest)` started. #841's
path filter skipped them only when a pull request couldn't affect them,
and nearly every code change can, so most still waited. Now
`scripts/ci-changes.sh` gives `macos=false` for every pull request and
`macos=true` for every other event, and the per-path `macos` rules are
gone. The cells still report under their required names from an ubuntu
runner with every step skipped, so the ruleset needs no change.

Pushes to `main`, the weekly run and manual runs still test macOS, and
those cells have caught real bugs: two kernels starting at once grabbing
the same port, and a terminal resize race with macOS's shell. Such a bug
now shows up on `main` after the merge rather than on the pull request.
For a change that is likely to differ on macOS, run the CI workflow on
the branch by hand first. `ffi (macos-latest)` keeps its own filter
(#457) and still runs on pull requests that can affect ganymede-ffi.
