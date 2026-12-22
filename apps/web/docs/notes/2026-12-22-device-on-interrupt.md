## 2026-12-22, device.on handlers survive an interrupt (ganymede-ui#1479)

`device.on` reads one `events.watch` stream with no cell signal. That wasn't
enough: on an interrupt, cdp-kernel cancels every host request in flight,
the waiting `stream.next` included, and the engine transport (`src/host.ts`)
binds each call to the running cell. The stream failed with `cancelled` and
every handler was removed.

A cancelled events stream is now closed and opened again, keeping the
handlers. A change in that moment isn't replayed. Swift checks appearance
and a Mac's battery only once a second, and a new watch starts from the
current values, so a change to those up to about a second before the
interrupt can be missed until the next one.

The 100th `cancelled` failure in a one-second window gives up as before, so
a host that cancels every call can't make it spin. Cancels are counted over
time because a host may answer `events.watch` and cancel every
`stream.next`: a count that any answer resets would never stop that.

The `XCTExpectFailure` in `MacDeviceInAppUITests` is gone. Its test,
`testARemovedHandlerStopsAndAnInterruptKeepsOne`, now asserts the handler
runs after an interrupt.
