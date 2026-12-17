## 2026-12-17, rooms.md follow-ups for the early room-lock release (#1153)

Low findings from the review of PR #1151 (#1150, an owner's empty room
closes after about a second when another server's room waits).

- The room list and the cell-id lifetime in `docs/rooms.md` are released
  sections, but they said a room closes "or about a second when another
  server's room waits", which v0.21.0 doesn't do. They now give the minute
  and point to "Two servers on one notebook", whose Unreleased note covers
  the early close.
- That noted section now says what the early close means for a client
  whose connection drops for over a second while another server waits: it
  can come back to a read-only room, because the other server took the
  file. Before #1151 it got its room back within the minute.
