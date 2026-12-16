## 2026-12-16, The rename test moves the owner's room before the waiter's (#1150)

`a_client_joining_after_a_rename_marks_the_new_path`, added with #1151,
failed once on Linux CI: the waiter's room was writable after the rename.
On a move each room drops its lock and takes one on the new path. The test
sent the move to both rooms before either handled it, so the waiter's room
could take the new path's lock before the owner's room did. The test now
waits for the owner's room to handle the move, and checks that it still
holds the lock, before it moves the waiter's room. The server code is
unchanged: two servers that learn of a rename at different times can still
swap which one holds the lock, which this test doesn't cover.
