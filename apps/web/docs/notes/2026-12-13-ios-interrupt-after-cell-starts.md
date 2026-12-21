## 2026-12-13, iOS UI test: tap Interrupt once the cell runs (#1230)

`IOSWorkspaceUITests.testKernelBusyInterruptAndSettingsRemotesCRUD` failed in the Dec 12 nightly on iPhone: Interrupt was tapped about a second after it enabled, and stayed enabled for the 30 s the test waits.

The app enables Interrupt whenever the kernel reports busy (`PageState.isBusy`), and cdp-kernel reports busy around every request, comms and control requests included, not only cells. In cdp-kernel 0.19.0 (`src/kernel-core.ts`), an interrupt stops only what runs at that moment. It returns at once when no target exists or nothing is running, and an `execute_request` still on the shell queue isn't touched. A cell that starts after the interrupt runs to its end. An interrupt while the runtime is starting for a cell does end that cell. The browser target (`src/browser/target.ts`) abandons only the requests in flight when the interrupt starts. So a tap that lands while busy comes from something ahead of the cell is lost, and the 300 s cell keeps the button enabled.

A Jupyter interrupt is meant to stop running code, so the kernel isn't wrong here, and the fix is in the test: the cell prints a marker first (`'ios-' + 'started'`, so the source doesn't match it), and the test waits for that output before it taps Interrupt.

Open question for the app, not the test: someone who taps Interrupt while a cell is queued sees nothing happen. Whether the button should wait for the cell, or Interrupt should also clear the queue, is a product choice.
