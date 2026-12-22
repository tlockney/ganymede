## 2026-12-22, device.on handlers survive an interrupt (ganymede-ui#1479)

`device.on` reads one `events.watch` stream with no cell signal. That wasn't
enough: on an interrupt, cdp-kernel cancels every host request in flight,
the waiting `stream.next` included, and the engine transport (`src/host.ts`)
binds each call to the running cell. The stream failed with `cancelled` and
every handler was removed.

A cancelled events stream is now closed and opened again, keeping the
handlers. A change in that moment isn't replayed. After 5 cancelled calls in
a row with no answer it gives up as before, so a host that only answers
`cancelled` can't make it spin.

The `XCTExpectFailure` in `MacDeviceInAppUITests` is gone. The Swift UI test
was not run for this change.
