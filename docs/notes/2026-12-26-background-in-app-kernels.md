## 2026-12-26, the background server offers the in-app kernels (#1302)

- The background server opens its kernel provider socket only with
  `[kernel_providers] enabled = true`, and nothing in the app wrote it, so
  notebooks on that server had no `cdp-browser` or `python` kernel. The app
  now writes it, with `reserve` for those names in a signed build: before
  Settings turns the server on, and for one already on at app start or when
  its status changes.
- A file with an `enabled` value, `true` or `false`, is left alone, and so
  are `reserve` entries, matched without case.
- A server running without the setting is restarted through the same path as
  one left over from an update: at once with no kernels, else after asking.
  Only the check right after a write does this, so a server that can't open
  the socket isn't restarted again.
- A server already asked about for an update in the same run isn't asked
  about again for the setting.
- `ganymede.toml` is shared with hand-run `ganymede serve`, which then opens
  the socket too.
