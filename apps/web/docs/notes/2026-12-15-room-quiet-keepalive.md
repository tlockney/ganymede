## 2026-12-15, A quiet notebook's room no longer drops every 30 seconds (#1374)

`IOSReferenceTabUITests.testIPadWokenNotebookReconnectsAndTakesEdits`
failed once on CI: with no Reconnecting banner showing, a tap on Add Code
Cell added no cell. The issue suspected the server closed a woken tab's
socket about 30 s after waking.

### Cause

It was the client, and not only on a woken tab. y-websocket closes a socket
that has heard nothing for 30 s (`messageReconnectTimeout`), relying on the
server to echo the client's own awareness, which y-protocols renews every
15 s. Ganymede sends an awareness update to the other clients only
(`Target::Others` in `ganymede-documents`' room), and its 30 s pings are
websocket control frames that a page never sees. So a lone client in a
quiet notebook heard nothing, and y-websocket dropped and reopened its
socket every 30 s. Each time the room was briefly not live: the notebook
went read-only, the add-cell bar hid and the banner flashed, for the
fraction of a second the reconnect and resync took. A probe against
`ganymede serve` 0.21.0 with y-websocket 3.1.0 showed the close at 30.0 s
and again 33 s later; the woken iPad tab is a lone client, and the UI test
tapped about 40 s after the wake, near the second drop.

### What changed

- `NotebookRoom` checks its socket every 5 s and, when it has heard nothing
  for 10 s (`KEEPALIVE_AFTER_MS`, on y-websocket's own clock), sends
  y-websocket's awareness query (message type 3). Ganymede answers it
  with the room's awareness, so the socket hears something well inside
  30 s. `jupyter-collaboration` (pycrdt-websocket's `YRoom.serve`, checked
  in 0.16.9) ignores the query, but it echoes each client's awareness back
  to that client, so a stock Jupyter server (#706) never went quiet and
  never needed it. A socket that is busy anyway sends nothing extra.
  Against a server that ignored the query and echoed nothing, the room
  would behave as before.
- The UI test watches for the banner through its 40 s wait, and taps Add
  Code Cell only once it is hittable with no banner. If no cell appears it
  attaches a screenshot and says whether the banner showed and whether the
  add-cell bar was there.

The server could also echo a client's awareness back to it, as
y-websocket's reference server does (tlockney/ganymede#1154); that is
Ganymede's to decide, and the client no longer needs it.

### Tests

- `room.test.ts`: a lone, quiet connection stays up for 95 s, live
  throughout, with about one query per quiet stretch; a busy connection
  sends none, and a disposed room stops. The test mocks `lib0/time` so
  y-websocket's check runs on the fake clock, which needs y-websocket
  inlined in `vitest.config.ts`. Without the keep-alive the first test sees
  a second socket.
- e2e `ganymede.spec.ts`: a notebook open on a real `ganymede serve` keeps
  its one room socket for 40 s with no banner. It fails without the
  change (the socket closes and a new one opens).
- `IOSReferenceTabUITests.testIPadWokenNotebookReconnectsAndTakesEdits`,
  as above.
