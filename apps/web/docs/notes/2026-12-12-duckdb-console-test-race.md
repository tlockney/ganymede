## 2026-12-12, DuckDB console tests ran a command before the page connected (#1338)

`opens a fresh DuckDB console each time…` failed once on a pull request
that changed only e2e files: its first `new-duckdb-console` returned
false. The test waited only for `window.ganymede`, which is up before
the fake backend's connect resolves, and the command returns false and
does nothing until the page has a backend. Three other DuckDB console
tests start the same way.

`commandOnceConnected` in App.test.tsx runs such a command until it
returns true, and those four tests use it for their first command. A new
test whose first command needs the backend should do the same, rather
than waiting on `window.ganymede` alone.
