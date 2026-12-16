## 2026-12-16, Echo a client's awareness back to it (#1154)

A room sent a client's awareness update to the other clients only.
y-websocket's reference server (`awarenessChangeHandler` in `utils.js`)
and `jupyter-collaboration` send it to every connection, the sender too,
and y-websocket relies on that: it closes a socket that has heard nothing
for 30 s (`messageReconnectTimeout`), and its own awareness renewal every
15 s only counts once the server echoes it. So a lone client in a quiet
notebook was dropped and reconnected every 30 s, read-only for a moment
each time. ganymede-ui PR 1448 (open, for ganymede-ui#1374) works
around it in the app with an awareness query; other y-websocket clients
would still be dropped.

`Room::receive` now sends an awareness update to `Target::All`.

Tests: `a_lone_clients_awareness_and_its_renewals_are_echoed_to_it`
(rooms.rs) and `a_lone_client_hears_its_own_awareness_back` (http.rs,
over the websocket); both fail without the change. A probe with stock
y-websocket 3.1.0 (from ganymede-ui's `node_modules`) against `ganymede
serve`: before, the socket closed at 30.0 s and 63.1 s; after, it stayed
open for the whole 70 s.
