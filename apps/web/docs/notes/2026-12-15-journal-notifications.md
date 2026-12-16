## 2026-12-15, journal notifications (#1391)

Last open step of #697: tell the person when the agent in a journal asks
something, or finishes (Thomas, 2026-11-20).

- `src/lib/journal-notify.ts` is the decision, apart from React:
  `shouldNotify(event, state)`. An ask is a Markdown cell with agent
  metadata whose last prose line ends in `?` or that has a line starting
  with an `@` mention (the journal marks the person's request to the agent
  as `@agent`; the agent's request back uses the same form). Fenced code
  doesn't count; code the agent ran and recorded steps never do. It says no
  for: a cell that is no ask, a cell with no id, history (the ids there at
  open), a duplicate (per cell id), the journal in view, and the setting
  off. "Finished" is the last agent leaving the room, with the journal's
  opt-in and the same view and duplicate rules. A cell the person was
  viewing, or that arrived with the setting off, still counts as seen, so it
  doesn't notify later.
- `useJournalNotifications` keeps the state for one `JournalView`: the
  history ids at mount, the notified keys, window focus and visibility, and
  the agents in the room (from the rooms list; unknown is not "left").
- Settings (`journal-notify-settings.ts`, local storage): "Notify when the
  agent asks" (default on; in the Settings sheet and in the journal header,
  which is the only place the apps show it) and "Notify when finished" per
  server and path, which follows a rename or move like the reading position.
- Delivery (`journal-notify-deliver.ts`). In the apps the page posts
  `{id, title, body, path}` to a new `notify` handler
  (`postNotification` in `native.ts`); the window's `NotifyHandler` adds its
  place, and `JournalNotifications.swift` shows it with
  UNUserNotificationCenter, asking permission the first time. A tap is
  routed by that place, as `Place.linkAction` routes a click on the same
  `ganymede://open?path=` link (`JournalNotification.route`): this device's
  windows follow the link (its path is from the app's server root, which
  the link handler resolves); a connected machine's, and this Mac's
  background server's (`.thisMac(backgroundMountID)`, whose paths are from
  its `root_dir`), run `open` in a window of that place
  (`.openOnMachine`), never against this Mac's disk. The handler is every
  place's (`Place.Capability.notify`). The link encodes the path with
  `AppURL.adding`, so non-ASCII names round-trip. In a browser the
  Notification API is used only when permission is already granted; the
  page asks on a click, "Allow notifications" in the journal header and in
  Settings, shown while the permission is undecided.
- `JournalNotifier` is the center's delegate, so it also answers for
  `device.notifications` (the scheduler only takes the role when there is
  none): `willPresent` shows banner, list and sound, and a tap without a
  `journalPath` is ignored without an error.
- Round 2 (review): an unselected tab's page is still in the window, only
  hidden by opacity, so `PageModel.tabSelected` (set by the Mac and iPad tab
  hosts as the selection changes) is part of `windowIsActive`, and the page
  is told `off` on deselect. A tap selects the tab that owns the page
  (`WorkspaceTabs.selectTab(owning:)`, `IPadTabStore.selectTab(owning:)`) and
  skips pages with no web view; with no window left a machine's tap does
  nothing but log (documented). The page's observers go in `deinit` and when
  its web view is replaced or cleared. `PageModelTests` use two seams
  (`windowActivityProbe`, `scriptRunner`) so they assert the command sent.
  The asking line, not the first line, is the body; `@scope/pkg` is not a
  mention; "Notify when the agent asks" in Settings is written only when
  changed.
- Round 3 (review): recorded steps and cells written by the notebook's own
  code (`agent.by: 'kernel'`) are not asks (`classifyProvenance`); fences
  follow CommonMark (up to 3 spaces of indent, no backtick in a backtick
  opener's info string, closer length and nothing after it); the
  notification id carries the server, `server#path#key`.
- "In view" is `visibilityState` and the window's activity. In a web view
  `document.hasFocus()` follows the first responder, so the app says
  (`window-active` command from `PageModel`, on window key/app active on
  the Mac and scene activation on iOS, and when the page connects); a
  browser, never told, uses `hasFocus()` (`window-activity.ts`).
- "Finished" needs the agent absent from two rooms answers in a row
  (`FINISHED_CONFIRMATIONS`), so a reconnect doesn't notify.
- Not covered: a journal that isn't open as a journal view (another tab, or
  shown as a notebook) isn't watched, neither are machines' journals the
  person hasn't opened, and on iPhone and iPad nothing arrives while the
  app is in the background (the page is suspended). That needs a
  rooms-level watcher in the app and background delivery:
  ganymede-ui#1397.
- Tests: `journal-notify.test.ts` (asks, finishes with and without opt-in,
  viewing, duplicate, history, no id, off), `journal-notify-deliver.test.ts`,
  `journal-notify-settings.test.ts` (`moveNotifyFinished`: rename, folder
  move, delete), `useJournalNotifications.test.tsx` (finished transition,
  the two-answer debounce, seen is seen, the opt-in, the app's window
  word and the `visibilityState` condition), `window-activity.test.ts`,
  `JournalView.test.tsx` (an ask after open posts to the app, history and the
  viewed journal don't, both header checkboxes, "Allow notifications"),
  `SettingsSheet.test.tsx`, an App rename test, and Swift
  `JournalNotificationsTests` (the message, routing by place, `Café.ipynb`
  and `日本.ipynb` through `AppURL`), `PlaceTests` and `PageModelTests`.
  Swift isn't built in the Linux container.
- By hand on a Mac and an iPhone or iPad (#1205, #1206): see the steps in
  the PR description.
- `docs/apps-journal.md`, "Notifications", with an "Unreleased" note.
