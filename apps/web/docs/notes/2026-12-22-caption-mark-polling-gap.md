## 2026-12-22, The sidebar keeps the page's stopped mark across a polling gap (ganymede-ui#1493)

**Cause.** The open page reports its server stopped once, then polling pauses
(Mac asleep, iPad in the background) past
`ReachabilitySchedule.maxPollGapSeconds`, then a poll fails.
`PlaceReachability.recorded` took the gap as the start of a new outage and
dropped the mark. `PageModel` passes on only changes, so the caption said
"Reconnecting…" for about 30 s while the page said the server wasn't running.

**Fix.** `PlaceReachability` keeps the ids the page marked (`pageStopped`), and
a polling gap doesn't end their outage. An answering poll, the page's `false`,
a server change and unwatching the machine clear the mark. Without a mark the
gap rule is as before. `pageReported(serverStopped: true)` no longer sets the
last failure's time: the mark does that job (#1474).

**Checks.** No Swift toolchain in the container, so the Swift was read, not run.
New `PlaceTests` cases cover the mark across later gaps and each way it is
cleared.
