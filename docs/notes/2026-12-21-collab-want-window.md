## 2026-12-21, the waiter's window in the room-lock tests (#1151)

`a_waiting_room_renews_its_mark_on_each_retry` failed once on main's
macOS e2e job (435341f, 2026-12-21), "the stale mark was never renewed";
the next two main runs passed. The commit touched nothing in the server.

The tests run on paused time. After the owner's last client leaves, the
owner's room retires on the tick a second later, and the waiter takes the
lock on its next once-a-second retry. Both land on whole seconds, so the
waiter's second retry and the test's last look, at 2 s, can fall on the
same virtual instant, and which runs first decides the test. The renewal
test lines its leave up with the waiter's retries (it sleeps three poll
intervals first), which makes the tie likelier.

`writable_within` now gets 4 s in that test and in
`an_empty_room_releases_its_lock_when_another_servers_room_waits`, as
`a_dirty_room_saves_before_it_releases_its_lock` already had. The
owner's own delay in these tests is 30 s, so 4 s still tells an early
release from a late one.
