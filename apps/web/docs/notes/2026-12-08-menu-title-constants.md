## 2026-12-08, Shared menu titles for palette commands (#1197)

Follow-up from the review of #1194. `MenuCommandTable` still wrote literal
titles that the Mac menus wrote as their own literals, so renaming a menu item
dropped its palette row and no test failed.

What moved where (all in `apple/Sources/Ganymede/`):

- `AppCommands.swift`, next to `IPadMenuTitle`: `MacMenuTitle` (New Window,
  Close, Open…, Open Folder…, New Terminal, Show All Tabs, Hide All Tabs,
  Move Tab to New Window, Merge All Windows, Agent Settings…). New Tab, Select
  Next Tab and Select Previous Tab are the same items on the iPad, so
  `MacMenuTitle` reuses `IPadMenuTitle`'s strings. Close is not the iPad's
  Close Tab and stays its own constant. `AppCommands.swift` is already in the
  `GanymedeTests` sources, so the test reads the constants.
- The menu sites now use them: `NativeChrome.swift` (File › New Tab, New
  Window, Close), `GanymedeApp.swift` (Open…, Open Folder…, Agent Settings…),
  `Terminal/TerminalWindow.swift` (File › New Terminal) and
  `Tabs/WorkspaceTabCommands.swift` (the Window menu's tab items).
  Other controls keep their literals: the bottom panel's, the toolbar's
  terminal menu's and the iPad's New Terminal and Close buttons, and the tab
  strip's context-menu Move Tab to New Window. `MenuCommands.find` searches
  only the menu bar.
- API Reference uses `APIReferenceResources.title`, which the Help menu
  already used.

Window menu finding: the app writes Select Previous Tab, Select Next Tab, Move
Tab to New Window, Merge All Windows and Show All Tabs / Hide All Tabs itself
(`WindowTabCommands`), so those share constants with the menu. Only Show Next
Tab and Show Previous Tab (the system's names for windows with native tabs)
and the app menu's Settings… (the `Settings` scene's item; `MenuBarTree`'s
Settings… is the separate menu bar helper) are not the app's. They are in
`SystemMenuTitle`, documented as supplied by macOS, so the table has no bare
literal titles.

No visible title changed, and no key or id. `Button(_ title: String)` is the
`StringProtocol` initializer, which doesn't look the title up in
localizations, where a literal does; the app has no localizations, so the shown
text is the same.

Tests (`MenuCommandsTests`; Swift can't build in the container, so not run
here):

- `testTheTableKeepsTheTitlesTheMenusUse` asserts each entry's titles equal
  the shared constants, and that the Mac and iPad titles that are one item
  stay one string.
- `testRunDoesNotFireAHiddenItem`: the fixture's hidden Open… now has an
  action and is enabled, so only the `isHidden` guard stops
  `run(id: "menu:open")`; the same item runs once shown, so the negative
  can't pass for another reason.
