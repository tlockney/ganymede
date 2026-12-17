## 2026-12-17, Native sidebar caption follows the page's server-stopped state (#1464)

Follow-up to #1427 / #1466. The page's banner says "_machine_'s server isn't
running." at once on a 1001 `server shutting down` close, or 30 s after its
room drops; the native Files caption turned only after ~30-40 s of failed
`api/status` polls, so the two disagreed for a while.

- Page: `PageState.serverStopped` (`src/lib/native.ts`) is tri-state,
  reported through the controller (beside `offlineEdits`) into `App.tsx`'s
  posted state (`shown?.serverStopped`, omitted when undefined). `NotebookPane`
  computes it from `useServerStopped` and the room: `true` while the room is
  down and the hook says stopped; `false` only while a room is open and live
  (connected, not offline); `undefined` otherwise (no notebook or room, down
  but not yet stopped, closed for good). The hook call moved above the
  controller effect so the report can use it. `shown` is already a dependency
  of the posting effect, so a change posts. The journal view (`JournalView`)
  has no separate path into `shown`, but it is drawn by `NotebookPane` over
  the same room, whose value covers it; JournalView's own `useServerStopped`
  only feeds its banner.
- Why tri-state: a plain boolean turned `false` on closing the notebook, on a
  room change, for a room closed for good and in a reloaded page's first
  state, and native took every `false` as "back", clearing a caption (and the
  poll's outage clock) that was still right. Now only a live room says
  `false`, and "no news" is absent.
- Native: `PageState.serverStopped` (`Bool?`, absent from an older page or a
  page with no news). `PageModel` keeps the last non-nil value the page
  reported in `reportedStopped`, apart from `state`, so a reloaded page's
  first state (nil) changes nothing. In `update(_:)`: a new `true` while the
  last was not `true` calls `reachability.pageReported(serverStopped: true, …)`;
  a `false` while the last was `true` calls it with `false`; nil does nothing.
  The page's `place` must be a machine. `forgetPage()` resets
  `reportedStopped` without telling reachability (a poll answers for the
  machine), so a new page's `false` clears nothing it never marked.
  `PageModel.reachability` defaults to `PlaceReachability.shared`; tests
  replace it.
- `PlaceReachability.pageReported`: `true` marks the machine stopped and
  unreachable at once (starting the outage clock if it has none); `false`
  clears the flag, the clock and the last failure, so a stale clock can't
  re-mark it at the next failed poll, and leaves `reachable` to the next poll.
  A machine that isn't watched (no poll task) is ignored, so `watch` stays the
  authority on which machines have state. `false` only reaches it from a page
  whose room reconnected after it reported stopped. A successful poll still
  clears the flag.
- Several pages of one machine (tabs): any page's `true` marks it; a page's
  change to `false` clears it, and failed polls mark it again after 30 s if it
  is still down.
- docs/apps-machines.md: the caption follows the page at once and clears when
  the notebook's room reconnects; closing the notebook leaves it as is (still
  under the section's Unreleased note).
- Tests: `NotebookPane.test.tsx` (undefined while down but not yet stopped
  and when closed for good, true after the shutdown close, false once live),
  `App.test.tsx` (the posted state carries `false` and omits an undefined
  value), `PlaceTests.swift` (marks at once, a poll clears it, the page's
  false clears it and the clock, failed polls after `true` keep the mark,
  unwatched and this device ignored), `PageModelTests.swift` (default
  reachability is the shared one; the hop on change only; true then false with
  no poll clears; nil is no news; `forgetPage` makes a new page's `false`
  clear nothing; no machine place does nothing), `PageStateTests.swift`
  (decoding). `apple/` can't build in the cloud container this was written
  in, so the Swift was read, not run.
