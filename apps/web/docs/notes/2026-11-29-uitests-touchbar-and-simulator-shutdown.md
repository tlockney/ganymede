## 2026-11-29, macOS Touch Bar alert click and simulator shutdown in XCUITests (#920)

Post-#1013 `UI Tests` run (`46365375718`) passed 6/7 macOS tests and 100% of
iPad tests, exposing two remaining runner bugs:

- `MacRemoteAndIntegrationUITests.testConnectedMachineNotebookAccessLinksAndDevicePrompts`
  queried `app.buttons` for `"Don't Allow"`, which matched the macOS Touch Bar
  representation of the alert button and threw
  `cannot be called with Touch Bar elements`. Scoped the lookup to
  `app.sheets.buttons` with an `app.dialogs.buttons` fallback.
- `apple/scripts/run-uitests.sh` and `apple/scripts/capture-screenshots.sh` left
  the iPad Simulator booted while booting the iPhone Simulator next, stalling
  `CoreSimulatorService` enumeration on CI (`xcodebuild` exit 70). Both scripts
  now pass `platform=iOS Simulator,id=<udid>` with `-destination-timeout 180`
  and shut down simulators they booted after each run completes.
