## 2026-12-26, the background server offers the in-app kernels (#1302)

- The background server opens its kernel provider socket only with
  `[kernel_providers] enabled = true`, and nothing in the app wrote it, so
  notebooks on that server had no `cdp-browser` or `python` kernel. The app
  now writes it, with `reserve` for those names in a signed build: before
  Settings turns the server on, and for one already on at app start or when
  its status changes.
- `enabled = false`, or a value that isn't a boolean, is left alone. With
  `enabled = true` a signed build adds only the missing `reserve` entries,
  matching names without case. `token = ""` gets nothing: the server opens
  no socket with auth off.
- A server running without the setting is restarted through the same path as
  one left over from an update: at once with no kernels, else after asking.
- The restart owed is kept in the app's defaults, so it survives a quit. It
  is cleared when a restart runs or fails (or one already queued covers it),
  on **Later**, when a check sees the server's socket, and when the server or
  the setting is off. A check that can't tell keeps it. So a server that can't open the
  socket isn't restarted twice.
- Added `reserve` entries alone don't restart a server that has its socket:
  it reads them at its next restart.
- A server already asked about for an update in the same run isn't asked
  again for the setting until the next launch.
- A failed restart now shows under Background Server too, not only under MCP.
- `ganymede.toml` is shared with hand-run `ganymede serve`, which then opens
  the socket too. `ganymede` 0.18.0 and earlier refuse the table.
