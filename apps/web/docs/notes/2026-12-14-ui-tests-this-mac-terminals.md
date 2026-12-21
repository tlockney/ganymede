## 2026-12-14, UI tests: This Mac's terminals beside a machine (#1199)

`MacRemoteAndIntegrationUITests.testThisMacWindowTerminalsStartInTheNotebooksFolderAndKeepKernelLog` does three of #1199's terminal hand checks (#399, #858) in This Mac's own window, with a machine set up:

- The kernel popover's Kernel Log button is live once the kernel runs, and opens the panel's Kernel Log tab.
- File > New Terminal starts a shell on this Mac (not the machine's), in the open notebook's folder, and the panel keeps its Kernel Log tab.
- After a relaunch with the panel showing, the restored panel's new shell also starts in the open notebook's folder.

The shell writes `pwd` to a file in the notebook's folder and the test reads it from the test's own folder. `runInTerminal` takes `onThisMac: true` for that.
