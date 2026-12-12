## 2026-12-12, Mac kernel popover missing from the accessibility tree (#1229)

On the macOS 26 runner the kernel popover showed on screen but its window
wasn't in the app's accessibility tree, so XCUITest couldn't find
`kernel-popover` and VoiceOver likely couldn't reach it. The popover was
shown against the toolbar pill's view, and on macOS 26 that view isn't an
element the toolbar exposes, so the popover hung off nothing.

`KernelPopoverPresenter.positioning(for:in:)` now shows it against the
window's frame view, at the pill's rect, so it still points at the pill.
A UI Tests run on this change passed
`testToolbarLayoutStabilityInterruptKernelPopoverAndMemory` on macOS 26,
which failed on every run before. Clicks on the pill and outside the
popover are still judged against the pill itself, as before. When the pill
isn't inside the window's frame view, the popover is shown against the pill
as it was.

The rect is in the frame view's coordinates, so AppKit no longer moves the
popover with the pill. The pill's text follows the kernel's status and can
change while the popover is open, so the presenter watches the pill's and
its container's frame changes and moves the popover's rect with them.
Whether VoiceOver reaches the popover still needs a person on a Mac.
