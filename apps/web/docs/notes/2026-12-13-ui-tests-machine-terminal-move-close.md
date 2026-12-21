## 2026-12-13, UI tests: moving and closing a machine's terminal (#1199)

`MacRemoteAndIntegrationUITests.testMachineTerminalMovesToATabAndBackAndClosingEndsItsShell` does three more of #1199's terminal hand checks (#399, #248) on the Mac:

- In a machine window, the kernel popover's Kernel Log button is dimmed.
- A machine terminal's Move to Tab gives it a workspace tab, and the tab's Move to Panel brings it back; a variable exported before the move is still set after it, so it's the same shell.
- Closing the terminal's panel tab ends its shell on the machine: the server's `GET /api/terminals` list gets shorter.

It reads the shell's state the way the first terminal test does, by having it write a file and reading the file through the contents API.
