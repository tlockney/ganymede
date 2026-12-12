## 2026-12-12, new-notebook tests ran a command before the page connected (#1338)

The review of #1339 found three `new-notebook` tests in App.test.tsx with
the same race as the DuckDB console tests: they wait only for
`window.ganymede`, and `new-notebook` returns false and does nothing until
the page has a backend.

The test that opens one notebook after another now runs its first command
with `commandOnceConnected`. The other two start two commands at once, or
leave one pending, on purpose, so a retry doesn't fit: they call
`waitForBackend` first, which runs `clear-recents` until it returns true.
Clearing the recent files needs the backend and changes nothing in a test
that has none.
