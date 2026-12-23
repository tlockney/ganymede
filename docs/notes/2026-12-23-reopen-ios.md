## 2026-12-23, Reopen notebooks on iPad and iPhone (#1225)

**Cause.** The iPad's tabs were only in `@SceneStorage`, which iPadOS drops
when the app is swiped away. The iPhone kept nothing.

**Changed.**

- The app keeps its own copy in `UserDefaults` (`LastOpen`): the iPad's last
  used window's tabs, and the iPhone's open notebook with its machine.
- An iPad scene with saved tabs of its own restores them, as before. Without,
  the first scene of a launch takes the app's copy, and no later one does.
  Tabs of a folder removed from the app are now left out, as a removed
  machine's already were.
- The iPhone opens the recorded notebook, or the list. It asks the page
  to `open` it (`PageModel.openUntilShown`), for this device as for a
  machine, not through `?open=`: the URL is worked out on every render, so
  removing the folder reloaded the page over other edits. A machine's place
  is switched to at once, so a link that arrives at launch comes after it.
- The iPhone records a notebook as it is asked for, so one still waiting
  for its machine is the one reopened.
- Only the scene in front writes the app's copy, and one that has only
  shown start tabs doesn't. A new scene may take the copy again once iPadOS
  has no session left for a notebook window (`openSessions`, which keeps
  windows disconnected to save memory and drops closed ones). A new window
  opened first in a new process, before the old one comes back, can still
  repeat its tabs.
- Late saved tabs don't replace a page with unsaved edits or one the person
  has run a command on; what is shown is saved instead.
- A launch request clears the iPhone's record; the notebook it opens is
  recorded again.
- A link parked at launch selects or opens a page tab on an iPad whose
  restored tab is a text file or the API reference.
- Mac: a page the person has run a command on while the window waits isn't
  loaded over with the start folder or the window's own value (#1238).

**Learned.**

- The Mac showed `@SceneStorage` empty at `onAppear` and filled some hundred
  milliseconds later. A scene that found none doesn't write its storage until
  its tabs change or it leaves the screen, and restores what arrives if
  nobody has changed its tabs. Whether an iPad does this isn't known.
- The iPhone's page reports no path while it loads or waits for a machine, so
  the record is written when a notebook is asked for, and otherwise only by a
  reported path, the list, or a connected page losing its file.
- Encoded tab sets can differ in key order, so tests encode once and compare
  with that. The app compares decoded sets.
- Run in simulators, not on a device. The tests drop the scene's tabs
  themselves in place of the swipe that closes the app.
