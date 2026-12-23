## 2026-12-23, Reopen notebooks at launch (#1224)

**Cause.** The Mac app keeps each window's tabs in `@SceneStorage`, which
macOS drops at Quit unless `NSQuitAlwaysKeepsWindows` is true in the app's
defaults. The app never set it.

**Changed.**

- `ReopenWindows` sets that default to true before AppKit starts. The new
  Settings › General toggle (on by default) is acted on by the app itself.
- A saved page tab records the file on this Mac and a bookmark to it. At
  launch `RestoredTabs` follows a moved file, keeps the tab of a missing or
  trashed one, moves this Mac's tabs between the background server and the
  app's own, and leaves out tabs of machines removed from Settings.
- A machine's page that gets no answer (a network error, or `api/status`
  answering 404, 502 or 504, or the same while the services start) now waits
  and retries with backoff instead of opening the Connect sheet. After a
  minute, a 404 is reported as a machine that may not be connected.

**Learned.**

- A save replaces the file, so the bookmark is taken again after each save.
- The background server's paths are under its root, which isn't kept. A tab
  on it without a saved file (a folder, or a set saved by an earlier build)
  can't be moved to the app's server, so it is left out while that server is
  turned off. The same goes for its text editor tabs. While the server is on
  but not verified yet, they are kept and the page waits for the mount.
- The page keys the agent conversation, recents, positions and kept device
  permissions by path. It has to move them before it opens a moved notebook,
  so a command after load is too late. The app sets
  `window.ganymedeMoved = {from, to}` with a document-start, main-frame
  script, and the page applies it, on its first connection and only when `to`
  is the notebook it opens, with the same function `file-moved` uses.
- It can't be a URL parameter: notebook output can link to the app's own page
  with any query, which would move another notebook's permissions, secrets
  and conversation to the one the link opens.
- The tab keeps the old path, and saves it, until the page reports a
  notebook open: the page applies the move before it opens one. Spending it
  when the load committed lost it when the web view was made again for a
  changed place, or at a Quit while the page waited for a machine. A notebook
  moved again before then keeps the older path.
- There is no move when the notebook now opens on another server
  than it was saved on, except from the background server to the app's own,
  where the saved absolute path is the old one.
- `ServiceManager.ready` never rejects. A failed start leaves no kernel
  specs, so the page asks `api/kernelspecs` again to learn why.
- Synthesized enum `Codable` decodes an optional associated value with
  `decodeIfPresent`, so sets saved without the new key still decode.

**Measured on a Mac** (macOS 27, the build before the wait below). Tabs
never came back.

- A restored window's `@SceneStorage` values and `target` are all empty at
  `onAppear`. They arrive 180 to 550 ms later, 70 to 220 ms after
  `didFinishRestoringWindowsNotification`, the four within about 4 ms of each
  other and in no fixed order. The window had saved its start screen over
  them by then.
- A restored window appears before that notification. The start window the
  app opens when nothing was saved appears after it.
- `attachHostWindow` runs many times per window, sometimes before `onAppear`.
- A file opened from the Finder at launch went into the restored window as if
  it were blank, and the tabs that arrived afterwards were lost.
- With the setting turned off and then Quit, macOS still saved the windows
  and restored them, though our key and `NSQuitAlwaysKeepsWindows` both read
  false: it reads the latter at launch. `isRestorable = false` at Quit didn't
  help. Quitting with no window open left nothing to restore.
- After a force quit, tabs opened about 32 s before it were lost, and tabs
  opened about 45 s before it came back. One try each.

**Changed after that.**

- A window that appears while macOS is restoring, without its tabs, waits
  (`SavedTabsWait`): 50 ms after the saved tabs arrive, 1 s after another
  value while they haven't (old versions saved only a target), 3 s after the
  notification with none, or 10 s without the notification. Meanwhile it
  writes none of the values.
- The panel, inspector and Zen mode values arrive as late, so they are read
  when the wait ends, not at `onAppear`, where a window quit in Zen mode
  stayed in it.
- Files and links asked for while a window waits are held until the last one
  has its tabs.
- A tab opened while the window waits is kept beside the restored ones.
- `NSQuitAlwaysKeepsWindows` stays true with the setting off, and the app acts
  on the setting. Written false, it was still read as false in the run that
  turned the setting on again, and that Quit lost the tabs (2 of 2 tries on a
  Mac).
- A window saves a stamp beside its tabs, and turning the setting off changes
  the stamp. What arrives with another stamp is left out, and of the windows
  it leaves empty only one stays. Closing the windows at Quit instead didn't
  work on a Mac: macOS still had them saved, so each came back empty, and a
  crash soon after turning the setting on brought back the old tabs.
- A command the person queued or ran on a window's first page (New Notebook
  during the wait) keeps that page as a tab. Commands the app sends on its
  own don't (`PageModel.appCommands`).
- A 404 for `api/kernelspecs` waits only when `api/status` answers 404 too,
  so a server without kernel specs still connects.
- macOS no longer brings back the API Reference, Terminal and Editor scenes'
  windows (`restorationBehavior(.disabled)`): they don't check the setting.
- Saved values that arrive after `init` verify this Mac's servers before
  places are read, as `init` does.
- A remote keeps its id when its address is edited, so its tab follows a
  moved file only while its server is verified as this Mac's own. Unverified,
  the tab keeps its path, and the saved file is dropped once the page saves.
