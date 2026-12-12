## 2026-12-12, screenshot script fails a simulator that doesn't boot (#1344)

`capture_ios_sim` in `apple/scripts/capture-screenshots.sh` had the bug
#1341 fixed in `run-uitests.sh`: it read `status=$?` inside
`if ! xcrun simctl bootstatus …; then`, where `$?` is the negated
result, always 0. A simulator that failed to boot returned 0 and the
script finished with no screenshots for that device. The status is now
read in an `else` branch, so the function returns `bootstatus`'s exit
code and `set -e` stops the script.
