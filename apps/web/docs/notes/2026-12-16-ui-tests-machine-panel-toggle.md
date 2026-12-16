## 2026-12-16, UI tests: a machine window's panel toggles and dimmed New Terminal (#1199)

Two more of #1199's machine-terminal hand checks (#399, #858):

- `MacRemoteAndIntegrationUITests.testMachineWindowPanelTogglesWithControlBacktickAndTheMoreMenu`: in a machine's window with a notebook open, ⌃` shows the bottom panel with a shell on the machine, and a second ⌃` hides it after the shell has had keys typed into it. The toolbar's More menu then shows the panel with the same shell (no second terminal) and hides it.
- `testRemovedRemoteMachineTerminalPlusMenuDisablesNewTerminal` now also checks that File > New Terminal is dimmed in the window of a machine whose remote was removed, beside the panel's + menu.
- `PlaceTests.testAMachineSavedAgainWithSSHOnlyHasNoTerminal`: the same remote saved again with SSH only has no terminal target, so New Terminal is dimmed, and turning its SSH tunnel on gives it one again. The UI test covers the removed case; both go through the same `hasMachine` check.
