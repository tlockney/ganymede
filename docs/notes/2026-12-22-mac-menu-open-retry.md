## 2026-12-22, Mac UI tests open a menu again when the click opened nothing

`MacMachineDeviceAndTerminalUITests.testAnSSHOnlyMachineDimsNewTerminalAndOffersItsSSHTerminal`
failed in the 2026-12-22 nightly on macOS (6030031): View › Show Terminal
Panel never appeared. The log shows the File menu closing with two Escapes,
the click on View, then XCTest's "Unable to monitor event loop", then five
seconds of looking for the item. The click landed while the app was busy
and opened no menu; the previous night's run passed the same test.

`MacMachineUITestCase.openMenu(_:showing:)` opens a menu and waits for an
item, and opens the menu again (up to three times) when the item isn't
there. The SSH-only test uses it for File and View; other tests keep
`openMenu(_:)` until they show the same failure.

On 2026-12-25 the nightly (614671b) failed the same way in
`MacAccessibilityAndLayoutUITests.testZenModeInFullScreen`: the click on View
came right after "Unable to monitor event loop", and its Enter Full Screen
item, found by its `toggleFullScreen:` identifier, never showed.
`openMenu(_:showing:named:)` takes an item found that way, and the Zen test
now opens View with it, going into full screen and coming out.

On 2026-12-26 the nightly (824cf5d) failed
`MacWorkspaceUITests.testQuitInZenModeReopensTheLayout` the same way: View
opened nothing after the relaunch, so Enter Zen Mode never showed and the test
read it as Zen mode still on. That class isn't a `MacMachineUITestCase`, so
the menu helpers (`ensureForeground`, `menuItem`, `openMenu`, `closeMenus`)
move to an extension of `GanymedeUITestCase`, for every macOS UI test, and
the test opens View with `openMenu(_:showing:)`.
