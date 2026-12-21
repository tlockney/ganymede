## 2026-12-12, UI test script fails a simulator that doesn't boot (#1341)

`run_sim` in `apple/scripts/run-uitests.sh` read `status=$?` inside
`if ! xcrun simctl bootstatus …; then`. After `!`, `$?` is the negated
result, 0, so a simulator that failed to boot returned 0 and the platform
counted as passed with no tests run. The status is now read in an `else`
branch, where `$?` is the command's own exit code. Found on the Mac mini
while diagnosing the nightly UI Tests failures (#1190).
