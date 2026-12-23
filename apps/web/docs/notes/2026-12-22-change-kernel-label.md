## 2026-12-22, VoiceOver reads what ◆ marks in Change Kernel (ganymede-ui#1494)

On the Mac, a kernel that offers the device API shows "◆" in Kernel ›
Change Kernel. VoiceOver read the mark as "black diamond", though the
SwiftUI button had an `accessibilityLabel`.

A probe on macOS 26 showed that SwiftUI drops the label on a menu bar item in
every form tried: on the button, on its `Text`, and on a toggle's or picker's
`Text`. `NSMenuItem.setAccessibilityLabel` does reach the accessibility tree.
`KernelMenuLabels` uses it on Change Kernel's items, as SwiftUI adds them and
again when the menu bar opens, since SwiftUI may reuse an item for another
kernel. The kernel popover's picker isn't in the menu bar, and its SwiftUI
label works.

The `XCTExpectFailure` in `MacAccessibilityAndLayoutUITests` is gone.
