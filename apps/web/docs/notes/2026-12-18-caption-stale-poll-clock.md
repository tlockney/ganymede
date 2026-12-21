## 2026-12-18, Native caption keeps the page's stopped mark across a stale poll clock (#1474)

Follow-up (Low) from the review of #1472 (#1464). When the page reports its
machine's server stopped, `PlaceReachability.pageReported(serverStopped: true)`
marked it but left `lastFailure` as it was. If polling had paused during an
earlier outage (Mac asleep, iPad in the background), that last failure could
be older than `ReachabilitySchedule.maxPollGapSeconds`, so the next failed
poll took the gap for a new outage, reset its clock and dropped the mark: the
caption said "Reconnecting…" for 30 s while the page said the server isn't
running.

The page's report now counts as the outage's latest failure
(`lastFailure[id] = now`). `PlaceTests` gains
`testThePageReportingStoppedAfterAPollingGapKeepsTheMark` (old failure, page
reports stopped past the gap, a failed poll keeps the mark). The review's nit
is done too: the `.thisDevice` assertion in the unwatched-machines test
couldn't fail (this device has no machine id), so it is gone and the test is
renamed `testThePageReportingIgnoresUnwatchedMachines`.
