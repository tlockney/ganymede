#if os(macOS)
import AppKit

/// What VoiceOver reads for Kernel › Change Kernel's items (ganymede-ui#1494).
/// SwiftUI drops `accessibilityLabel` on a menu bar item, so a kernel marked
/// "◆" was read as "black diamond". This sets the label on the `NSMenuItem`.
///
/// SwiftUI makes the items, and may add them or change their titles at any
/// time, so the labels are set as items are added and again when a menu opens.
@MainActor
final class KernelMenuLabels: NSObject {
    private let menuBar: @MainActor () -> NSMenu?

    init(menuBar: @escaping @MainActor () -> NSMenu? = { NSApp.mainMenu }) {
        self.menuBar = menuBar
        super.init()
        for name in [NSMenu.didAddItemNotification, NSMenu.didBeginTrackingNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuChanged), name: name, object: nil)
        }
    }

    @objc private func menuChanged(_ note: Notification) {
        guard let menu = note.object as? NSMenu, let bar = menuBar(),
            let kernels = Self.changeKernelMenu(in: bar)
        else { return }
        // An added item matters only in Change Kernel itself; tracking starts
        // on the menu bar, for every menu in it.
        guard menu === kernels || menu === bar else { return }
        Self.label(kernels)
    }

    private static func changeKernelMenu(in bar: NSMenu) -> NSMenu? {
        submenu("Kernel", of: bar).flatMap { submenu("Change Kernel", of: $0) }
    }

    private static func submenu(_ title: String, of menu: NSMenu) -> NSMenu? {
        menu.items.first { $0.title == title || $0.submenu?.title == title }?.submenu
    }

    /// Labels the marked items, and clears the label of an item whose title
    /// lost its mark.
    private static func label(_ menu: NSMenu) {
        for item in menu.items {
            if let label = PageState.Kernel.label(forPickerName: item.title) {
                item.setAccessibilityLabel(label)
            } else if item.accessibilityLabel()?.hasSuffix(PageState.Kernel.deviceLabel) == true {
                item.setAccessibilityLabel(nil)
            }
        }
    }
}
#endif
