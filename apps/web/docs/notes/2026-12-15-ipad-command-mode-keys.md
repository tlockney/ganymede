## 2026-12-15, iPad hardware keys in command mode and after a notebook opens (#1347)

On the iPad, the notebook's command-mode keys (A, B, J, K, M, X, `?`, H,
Shift+Enter) never reached the page, and right after a notebook opened no
key reached it until something was tapped. Closes #1347 and #1217.

- **Evidence.** A CI probe (`--uitest-key-log`, KeyTrace.swift: every
  `UIPressesEvent` the app gets, with its modifiers and the first
  responder, and every `keydown` the page gets) on the iPad simulator, with
  hardware key events from XCUITest's `typeKey`:
  - Right after the notebook opened the key window had no first responder
    (`fr=nil`). Menu keys (⌥⌘T) still ran, but `?` and `a` reached nothing:
    the presses came to the app and went nowhere. That is #1217.
  - After a tap on a cell the web view was first responder and the page in
    command mode with a cell focused, yet `?`, `b` and `j` came to the app
    and the page got no `keydown`. It got `keydown` for ⌘ and ⌥ alone
    (WebKit's synthetic flags-changed events), never for a letter. WebKit
    gives the page a hardware key only through a text input session, which
    a focused cell doesn't have. That is #1347.
  - A typed Esc never reached the app at all, with or without a focused
    field (`typeKey` with `.escape`, `"\u{1B}"`, on the app or the web view).
    ⌘., the iPad's Esc, did: UIKit gives it as `UIKeyInputEscape`.
  - Once the web view had taken the keyboard, WebKit passed the first press
    (`b`) to the page as well, 220 to 660 ms after the app's (and in one
    run a later `x` too, 2 s after): WebKit asks for an
    input session after the first hardware key in a non-editable element
    (`_seenHardwareKeyDownInNonEditableElement`).
  - The first ⌥⌘T of the second launch arrived as a bare `t`, as #1218
    found: the modifier loss after a launch is the system's, not this.
  - In the first seconds after a launch Shift went too: `?` arrived as a
    bare `/` (#1218), so the tests type `?` again until the overlay shows.
    And a `typeKey` can take over a second on CI, longer than Lumino waits
    for a chord's second key, so the tests use X, not D D.
- **Fix, app.** The page's iOS web view is `PageWebView`, a `WKWebView`
  whose `pressesBegan` hands each press (not a modifier alone) to the page's
  `window.__ganymedeHardwareKey` as a `keydown` description (`HardwareKey`:
  `key`, `code`, `keyCode`, modifiers). A press reaches it after UIKit has
  matched the menus' key commands, so ⌥⌘/ and ⌃⌘Z never do, and WebKit's
  content view passes on what it doesn't use. On the iPad the web view also
  takes first responder when its notebook opens, when it moves into a
  window or is shown again, if the key window has none or has an off-screen
  one (another tab's page). It never takes it from a view on screen.
- **Tabs.** Hidden iPad tabs stay in the window at opacity 0, so the
  web view of a tab that was left could keep the keyboard, and with this
  change its notebook would have taken keys typed for the tab on screen.
  The page's `PageModel.tabSelected`, which `IPadTabHost` sets, is passed
  to its web view (`PageWebView.isSelectedTab`), also when the web view is
  made after the tab was left (while the server starts, the tab has no web
  view yet): a page gives the keyboard up when its tab is left, takes it
  back when the tab returns and nothing else has it, and hands no press to
  its page while its tab is hidden.
- **iPhone.** The iPhone's page web view is a `PageWebView` too, but it
  neither hands presses to the page nor takes the keyboard: nothing
  documents or tests that there yet (#1457).
- **Fix, page.** `startHardwareKeys` (src/lib/hardware-keys.ts), started in
  the apps, waits 60 ms and dispatches the press as a `keydown` on the
  focused element, with `keyCode` set (Lumino matches by it). With nothing
  focused it focuses the active cell of the notebook in command mode
  first. Each press runs once: an app press drops when WebKit's `keydown`
  of the same key came up to 1 s before, and WebKit's `keydown` up to
  5 s after a dispatched app press is stopped at the window before the
  page's listeners (not in a field, where it is typing), paired one for
  one. A later run showed the duplicate 660 ms after the page's dispatch,
  1.5 s after the press, so a 750 ms window missed it; another (on the
  fourth press, X, not the first) came 2 s after the dispatch, 2.2 s after
  the press, past a 2 s window, and X cut two cells. As the pairing is one
  for one, a longer window can't lose a press: a `keydown` taken as an
  earlier press's duplicate leaves its own app press unpaired, and that
  one runs. WebKit's late duplicate can land in a field the press itself
  focused: `?` opens the overlay, which focuses its filter, and Enter opens
  a cell's editor, so the duplicate would type `?` or a newline (review of
  #1449). So the page also stops WebKit's `keydown` in a field when it is
  the key of the last press it dispatched outside a field, up to 2.5 s
  after, and nothing (but a modifier alone) was typed in a field since.
  The window is shorter there, as a `keydown` in a field that isn't the
  duplicate is typing: an Enter typed in the editor within 2.5 s of the
  Enter that opened it, with no duplicate in between, is lost. A press while a field or editor
  has the focus is WebKit's, but for Esc: ⌘. goes to the page as Esc
  (`HardwareKey`), so it closes the overlay from its filter and leaves an
  editor.
- **Tests.** `IOSShortcutsOverlayUITests` now closes the overlay with Esc
  (⌘.) and opens it again (#1248). `IOSKeyDeliveryUITests`: right after a notebook opens, with no
  tap, `B` inserts a cell and `?` opens the overlay; in command mode after a
  tap, B and A insert cells, K and X cut the Markdown cell, J and X cut
  delete the next, and `?` and H open the overlay; `?` as the first key
  after a notebook opens isn't typed in the filter it focused (Enter is
  covered by the unit tests only: on CI a `typeKey` Return, like Esc,
  never reached the app, not even its `sendEvent`); and keys typed on a new tab don't reach the notebook whose tab
  was left, and reach it again with no tap when its tab is back. Unit tests:
  `HardwareKeysTests` (the HID usage to `keydown` table) and
  hardware-keys.test.ts (dispatch, focus, dropping, Lumino bindings).
- **Left.** Held keys don't repeat (`pressesBegan` comes once). The hidden
  ⌃⌘Z / ⌥⌘T / ⌘4 buttons in `iPadRoot` stay: menu keys already ran with no
  first responder, so this fix doesn't make them unnecessary.

Review round 2: a test now covers the field branch's `pair` term (a
duplicate already paired outside a field leaves the next same key typed in
the field alone), and the `intoField` comment says what clears it.
