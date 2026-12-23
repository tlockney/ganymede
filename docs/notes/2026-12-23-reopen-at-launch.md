## 2026-12-23, Reopen notebooks at launch (#1224)

**Cause.** The Mac app keeps each window's tabs in `@SceneStorage`, which
macOS drops at Quit unless `NSQuitAlwaysKeepsWindows` is true in the app's
defaults. The app never set it.

**Changed.**

- `ReopenWindows` writes that default before AppKit starts, from the new
  Settings › General toggle (on by default).
- A saved page tab records the file on this Mac and a bookmark to it. At
  launch `RestoredTabs` follows a moved file, keeps the tab of a missing or
  trashed one, moves this Mac's tabs between the background server and the
  app's own, and leaves out tabs of machines removed from Settings.
- A machine's page that gets no answer (a network error, or `api/status`
  answering 404, 502 or 504) now waits and retries with backoff instead of
  opening the Connect sheet.

**Learned.**

- A save replaces the file, so the bookmark is taken again after each save.
- The background server's paths are under its root, which isn't kept. A tab
  on it without a saved file (a folder, or a set saved by an earlier build)
  can't be moved to the app's server, so it is left out while that server is
  off. The same goes for its text editor tabs.
- Synthesized enum `Codable` decodes an optional associated value with
  `decodeIfPresent`, so sets saved without the new key still decode.
