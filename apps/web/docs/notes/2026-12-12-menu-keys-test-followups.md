## 2026-12-12, menu keys test follow-ups (#1237)

- **Inspector and toolbar keys are tested.** `MenuKeysReadout.viewEntries` lists View › Show/Hide Inspector (`toggle-inspector`, ⌥⌘0) and View › Show/Hide Toolbar (`toggle-toolbar`, ⌥⌘T) after `MenuCommandTable`'s entries. Both take the person's key through `.userMenuKey` but aren't `menu:` rows, so they stay out of the table. `testEveryMenuCommandShowsItsKeyFromSettings` seeds ⌃⌥⌘Y and ⌃⌥⌘Z for them, and the unit tests expect both in the readout and in the seeded list.
- **Dev log fixed.** The round 1 and round 2 bullets of `2026-12-05-app-command-keys.md` now describe the readout test, not the palette read and the by-hand glyph check it replaced.
- **Left for the issues.** The #1200 iPad line still needs rewording to read the scene's real key commands, and #1205's test note needs correcting. Both are issue text, not code.
