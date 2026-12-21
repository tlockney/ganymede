## 2026-12-13, UI tests: a machine window's terminals (#1199)

`MacRemoteAndIntegrationUITests.testMachineWindowTerminalsRunOnTheMachineInTheRightFolder` now does part of #1199's terminal hand checks (#399, #858) on the Mac, against the `ganymede serve` that CI starts:

- In a machine window with no notebook, View > Show Terminal Panel starts a shell titled "Terminal on Lab Server" at the machine's root, and the panel has no Kernel Log tab.
- With `sub/term.ipynb` open, File > New Terminal On lists "Lab Server (Server)", and File > New Terminal is enabled and starts a shell whose `pwd` is the notebook's folder on the machine.
- The panel's + menu offers New Terminal and "Lab Server (Server)".
- A shell keeps its state after the panel is hidden and shown again.

SwiftTerm gives XCUITest no text to read, so the test can't see a shell's output. It types a command that writes a file (`pwd > pwd-check.txt`) and reads the file back through the server's contents API, typing again after a click into the terminal if the shell wasn't ready. The files are deleted in teardown with the other fixtures.

The panel's + is a menu with a primary action once a terminal can start, so a plain click starts a shell instead of opening the menu; the test opens it by its arrow, as the connected-machine test does.

Still by hand: the ⌃` shortcut and toolbar button, This Mac's window, Move to Tab/Move to Panel, closing a tab, restored terminals and the kernel popover.
