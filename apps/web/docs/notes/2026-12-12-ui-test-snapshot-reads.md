## 2026-12-12, UI Tests: read an element once, so a vanishing one can't fail the test (#1322)

Two failures in the nightly UI Tests run at 170e70b (run 48747658245) came
from how the tests read an element, not from the app.

- **iPhone, kernel busy and interrupt.** The interrupt worked. The helper
  `waitForDisappearOrDisabledInterrupt` read `interrupt.exists`, got true,
  then read `interrupt.isEnabled` after the button had gone. XCUITest
  fails the test on that second read ("Failed to get matching snapshot")
  rather than returning false.
- **iPad, Zen mode.** After ⌃⌘Z left Zen mode, `waitUntil { sidebar.isHittable }`
  read `isHittable` while the sidebar column was still off screen. XCUITest
  fails the test there too ("Failed to determine hittability … Activation
  point invalid") rather than returning false.

`GanymedeUITestCase` now has two helpers that read one `snapshot()`, which
throws when the element is gone, and the throw reads as false:

- `isEnabledNow(_:)`: there and enabled.
- `isHittableNow(_:)`: asks `isHittable` only once the snapshot's frame
  centre is inside the app's frame, so an off-screen or sliding column
  reads as not hittable.

The Zen tests, the inspector checks and the interrupt helper in
`IOSWorkspaceUITests`, the sidebar check in `IOSNavigationUITests`, and the
two `exists && isEnabled` checks in `MacRemoteAndIntegrationUITests` and
`ScreenshotUITests` use them. Other `isHittable` reads, such as the scroll
loops in `IOSReferenceTabUITests`, read elements that are already there and
stay put, so they keep the plain property.

Not covered: the iPad ⌥⌘/ shortcuts overlay (#1248) and the Mac kernel
popover (#1229), which fail for other reasons.

Round 2: a run on ef0ab83 failed the iPad Zen test's last step (⌃⌘Z after
rotating, line 39) with no message. A lost press and a sidebar that came back
but didn't count as hittable look the same there, so the step's failure now
says where the sidebar and toolbar were (`whereIs`: the element's frame and
the app's).

Round 3: the iPad run with the new message said the sidebar was "not in the tree" after the ⌃⌘Z that follows the rotation. The test log shows Zen mode takes the sidebar out of the tree (it isn't found from the first ⌃⌘Z on), so that message can't tell a lost press from a sidebar that never came back. The same symptom failed the Dec 11 nightly. The test now types that ⌃⌘Z with `typeShortcut`, retrying while neither the toolbar nor the sidebar is back, since rotating can cost the app its key commands the way a launch does (#1218). The toolbar doesn't depend on the split view, so once it's back the press worked, and a sidebar that stays away fails with its own message.
