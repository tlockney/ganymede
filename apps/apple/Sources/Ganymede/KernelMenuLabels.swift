#if os(macOS)
import AppKit

/// What VoiceOver reads for Kernel › Change Kernel's items (ganymede-ui#1494).
/// SwiftUI drops `accessibilityLabel` on a menu bar item, so a kernel marked
/// "◆" was read as "black diamond". This sets the label on the `NSMenuItem`.
///
/// SwiftUI makes the items, and may add them or change their titles at any
/// time, so the labels are set again whenever a menu gains or changes an
/// item, and when one opens. Any menu counts: Change Kernel may be filled
/// before it is attached to the Kernel menu.
@MainActor
final class KernelMenuLabels: NSObject {
    private let menuBar: @MainActor () -> NSMenu?

    init(menuBar: @escaping @MainActor () -> NSMenu? = { NSApp.mainMenu }) {
        self.menuBar = menuBar
        super.init()
        for name in [
            NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification,
            NSMenu.didBeginTrackingNotification,
        ] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuChanged), name: name, object: nil)
        }
    }

    @objc private func menuChanged(_ note: Notification) {
        guard let bar = menuBar(), let kernels = Self.changeKernelMenu(in: bar) else { return }
        Self.label(kernels)
    }

    private static func changeKernelMenu(in bar: NSMenu) -> NSMenu? {
        submenu("Kernel", of: bar).flatMap { submenu("Change Kernel", of: $0) }
    }

    private static func submenu(_ title: String, of menu: NSMenu) -> NSMenu? {
        menu.items.first { $0.title == title || $0.submenu?.title == title }?.submenu
    }

    /// Labels the marked items, and clears the label of an item whose title
    /// lost its mark. A label that is already right isn't set again, so
    /// setting one can't answer its own change notification for ever.
    private static func label(_ menu: NSMenu) {
        for item in menu.items {
            if let label = PageState.Kernel.label(forPickerName: item.title) {
                if item.accessibilityLabel() != label { item.setAccessibilityLabel(label) }
            } else if item.accessibilityLabel()?.hasSuffix(PageState.Kernel.deviceLabel) == true {
                item.setAccessibilityLabel(nil)
            }
        }
    }
}
#endif
