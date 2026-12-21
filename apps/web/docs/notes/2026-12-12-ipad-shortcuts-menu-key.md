## 2026-12-12, iPad: ⌥⌘/ opens the shortcuts overlay from the Help menu (#1345)

On a real iPad with a hardware keyboard, ⌥⌘/ and `?` did nothing, while
⋯ More › Keyboard Shortcuts opened the overlay. WebKit gives the page a
hardware key only while a text input session is active, so a key in command
mode never reached the page's handler (the simulator showed the same, which
is why `IOSShortcutsOverlayUITests` failed every night, #1248). Native key
commands such as ⌃⌘Z (Zen) did work, so the key had to be a menu key.

- **Menu item.** `IPadCommands` has Help › Keyboard Shortcuts
  (`IPadKeyboardShortcutsButton`, IPadChrome.swift) on ⌥⌘/
  (`AppMenuShortcut.keyboardShortcuts`). Its action makes the page's web
  view first responder when it is in a window and not hidden, as the Mac's
  `KeyboardShortcutsCommand` does, then runs the page's `show-shortcuts`. It
  is disabled until the page is `ready`. `show-shortcuts` already toggles
  (App.tsx closes the overlay when it is up), so the same key closes it; no
  new page command was needed. The Mac keeps the page-owned ⌥⌘/.
- **Rebinding.** The key a person gives Keyboard Shortcuts is the palette
  row `palette:show-shortcuts`, which has no app row. The iPad's
  `app-commands` list now carries an item `menu:keyboard-shortcuts`
  (`IPadMenuCommands.keyboardShortcutsItem`, in the sent list and in
  Settings' list, not in `items`, which is the palette's own table). When
  the page sees it, `registerAppCommands` marks the row app-owned
  (`APP_OWNED_PALETTE`, shortcuts.ts): the item gets no Settings row and no
  palette row of its own, `syncAppKeys` sends the row's key under that id
  (`null` while the person has no key and the default stands, `''` for none),
  `problemWith` holds the row to a
  menu key (one keystroke, no `F` key, no Shift with a symbol), and the page
  stops acting on the key (the keyed palette command in App.tsx and the
  overlay's own close key). A browser and the Mac list no such item, so the
  page keeps owning the key there. `?` and `H` stay the page's.
- **iPhone.** It has no menu bar, and its page never gets the app-owned
  list, so the Help button, the sent list and Settings' list leave the item
  out (`phone`) and the page keeps the key.
- **Tests.** The UI test opens with ⌥⌘/ in command mode and in a cell, closes
  with it and reopens, with the warm-up retries (#1218). A second one seeds a
  key for `menu:keyboard-shortcuts` (the harness stores it under the page's
  `palette:show-shortcuts` row) and checks the new key opens the overlay and
  ⌥⌘/ doesn't. No Esc check: on the simulator a typed Esc doesn't reach the
  overlay's filter (no text input session), so Esc is a by-hand line on #1206.

The menu never takes a key from a command that has it. When the row's key is
none, or another command holds ⌥⌘/ (the late-default rule, `keysFor` is
empty), or a key stored before this isn't a menu key (`Alt F6`, or a
two-keystroke binding, whose first keystroke would otherwise be sent), the
page sends `''` and the item has no key, instead of falling back to ⌥⌘/. A
valid first binding is sent as it is. Rebinding the row fixes the item.

`?` and `H` still don't reach the page in command mode on the iPad, for the
same reason; follow-up ganymede-ui#1347. Not checked on a device: whether
UIKit matches ⌥⌘/ from `/` with ⌥ (the simulator reported ÷).

On the Mac mini's iPad simulator the first launch after install left the
menus' focused `pageModel` nil for the whole test, so the item fell back
to `PageModel.keyWindowPage` (the page in the key window). The item is
never disabled: on CI the first UI test still timed out with every press
dropped, the likely cause being a disabled state taken before the page
loaded, since SwiftUI doesn't rebuild the iPad menu on every focused-value
change. The action checks `ready` when pressed instead. The same gap for the other page menu
commands is #1348. The first presses after a launch can also arrive without
their modifiers for 15 to 20 s (#1218), so the UI test retries up to 12
times. With both, `IOSShortcutsOverlayUITests` passed 3 of 3 runs on the
iPad simulator, and skips on iPhone.
