#if os(macOS)
import AppKit
import XCTest

/// Kernel › Change Kernel's items say in words what "◆" marks
/// (ganymede-ui#1494).
@MainActor
final class KernelMenuLabelsTests: XCTestCase {
    private let bar = NSMenu(title: "")
    private let kernels = NSMenu(title: "Change Kernel")
    private let open = NSMenu(title: "Open Recent")
    private var labels: KernelMenuLabels?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let kernel = NSMenu(title: "Kernel")
        add(kernels, to: kernel)
        add(kernel, to: bar)
        let file = NSMenu(title: "File")
        add(open, to: file)
        add(file, to: bar)
        labels = KernelMenuLabels(menuBar: { [bar] in bar })
    }

    private func add(_ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    private func item(_ title: String) -> NSMenuItem {
        NSMenuItem(title: title, action: nil, keyEquivalent: "")
    }

    private func openMenuBar() {
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: bar)
    }

    func testLabelsAMarkedKernelAsItIsAdded() {
        let marked = item("TypeScript (in app) ◆")
        let plain = item("Python 3")
        kernels.addItem(marked)
        kernels.addItem(plain)
        XCTAssertEqual(marked.accessibilityLabel(), "TypeScript (in app), offers the device API")
        XCTAssertEqual(marked.title, "TypeScript (in app) ◆", "The title still shows ◆")
        XCTAssertNotEqual(plain.accessibilityLabel(), "Python 3, offers the device API")
    }

    /// SwiftUI may reuse an item for another kernel by changing its title,
    /// with the menu already open.
    func testAReusedItemsLabelFollowsItsTitle() {
        let first = item("TypeScript ◆")
        let second = item("Python 3")
        kernels.addItem(first)
        kernels.addItem(second)
        first.title = "JavaScript"
        second.title = "TypeScript · workmbp ◆"
        XCTAssertFalse(first.accessibilityLabel()?.contains("device API") ?? false, "The old label is gone")
        XCTAssertEqual(second.accessibilityLabel(), "TypeScript · workmbp, offers the device API")
    }

    func testLabelsASubmenuFilledBeforeItIsAttached() {
        let kernel = NSMenu(title: "Kernel")
        let filled = NSMenu(title: "Change Kernel")
        let marked = item("TypeScript ◆")
        filled.addItem(marked)
        bar.items.first { $0.title == "Kernel" }?.submenu = kernel
        add(filled, to: kernel)
        XCTAssertEqual(marked.accessibilityLabel(), "TypeScript, offers the device API")
    }

    func testLabelsItemsThatWereThereBeforeItWhenAMenuOpens() {
        labels = nil
        let marked = item("TypeScript ◆")
        kernels.addItem(marked)
        XCTAssertNotEqual(marked.accessibilityLabel(), "TypeScript, offers the device API")
        labels = KernelMenuLabels(menuBar: { [bar] in bar })
        openMenuBar()
        XCTAssertEqual(marked.accessibilityLabel(), "TypeScript, offers the device API")
    }

    func testLeavesOtherMenusAlone() {
        let recent = item("Moons ◆")
        open.addItem(recent)
        openMenuBar()
        XCTAssertFalse(recent.accessibilityLabel()?.contains("device API") ?? false)
    }
}
#endif
