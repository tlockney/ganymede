## 2026-12-15, test that the iPhone keeps ⌥⌘/ for the page (#1350)

Why: #1349 (#1345) gave the iPad a Help › Keyboard Shortcuts item that owns
⌥⌘/, and left it out for the iPhone with `phone: isPhone` (the notebook's
list, `ContentView`) and the idiom check (Settings › Shortcuts,
`ShortcutsPane`). Removing either left every test green.

- Neither call site ran on an iPhone, which is why no test could fail:
  `iPhoneRoot` never calls `sendAppCommands` (only `iPadRoot` does), and the
  Settings pane registers its `appCommand` handler off the phone, so the page
  never asks. The arguments are the guard for a day the iPhone does send or
  answer a list.
- `--uitest-phone-app-commands` (under `-UITesting`, DEBUG) runs both on the
  iPhone: `iPhoneRoot` records what its list would be, and the Settings pane
  registers its handler. `--uitest-hardware-keyboard` shows Settings'
  Keyboard Shortcuts row, which the simulator's `GCKeyboard` never offers.
  `sendAppCommands` writes the list it sends to `sent-app-commands.json` in
  the test root (the iPad's, as the check that the file is the sent list).
- `IOSPhoneShortcutsKeyUITests`: Settings › Shortcuts offers "Add a shortcut
  to Keyboard Shortcuts" as shipped and with the list answered (a "+" on
  another app row shows the list arrived); the phone's sent list has no
  `menu:keyboard-shortcuts` and the iPad's has it.
- Guard proof: on a scratch branch each call-site argument was removed and
  the tests dispatched; they failed (run URLs in the PR).
