## 2026-12-21, the iPad tab-keys test waits for its count (#1205)

`IOSKeyDeliveryUITests.testIPadKeysGoWithTheSelectedTab`, added by
ganymede-ui#1449, failed on iPad at that PR's own commit and on main on
2026-12-19: right after the notebook's tab came back it read 0 editors,
where 2 were expected, though the wait just before had seen them. The
iPad suite on the commit before ganymede-ui#1449 passed whole, so the
test, not a later change, was the cause.

A key that leaked from the other tab would insert cells, so a leak reads
as more editors, never 0. The 0 is a single read of the count while the
returning tab's web view lists no children (ganymede-ui#1227). The test
now waits until the count is exactly the expected one, for both of its
last checks, and says the count it saw when it gives up. On ganymede-ui's
`claude/ipad-tab-keys-wait` the whole iPad suite passed (47 tests).
