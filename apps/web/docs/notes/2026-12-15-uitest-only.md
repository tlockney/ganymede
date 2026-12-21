## 2026-12-15, run chosen XCUITests from UI Tests (#1395)

The UI Tests workflow takes an `only_testing` input, and `apple/scripts/run-uitests.sh` reads it as `UITEST_ONLY`: test classes or `Class/testMethod`, space- or comma-separated. Mac names go to the Mac target, `IOS…` names to the iOS one, `Screenshot…` names to both; a platform with no names is skipped. Empty runs every test, as before.

Why: turning the by-hand checks in #1199 to #1205 into XCUITests means many dispatched runs of one new class on a branch. A full Mac suite run holds a scarce macOS runner far longer than the class needs.
