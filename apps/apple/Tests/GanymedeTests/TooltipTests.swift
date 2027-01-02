#if os(macOS)
import AppKit
import SwiftUI
import XCTest

/// The keys the Mac's tooltips name (#1682), read from the hosted views.
/// The person's menu keys are the fixed ones: no test here changes them.
@MainActor
final class TooltipTests: XCTestCase {
    func testEachTabNamesTheKeyThatSelectsIt() {
        let tabs = (1...10).map {
            WorkspaceTabDescriptor(id: UUID(), kind: .notebook, title: "\($0)", toolTip: "tab-\($0)")
        }
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let strip = VStack(spacing: 0) {
            WorkspaceTabStrip(
                tabs: tabs,
                selectedID: tabs.first?.id,
                newMenu: TabNewMenuItems(
                    machines: [], onNewNotebook: {}, onNewConsole: {}, onNewTerminal: {},
                    onOpenMachine: { _ in }),
                controller: WorkspaceTabController(target: .folder(root), root: root),
                onSelect: { _ in },
                onClose: { _ in },
                onCloseOthers: { _ in }
            )
            Spacer(minLength: 0)
        }
        let expected: Set<String> = [
            "tab-1 (⌘1)", "tab-8 (⌘8)", "tab-9", "tab-10 (⌘9)", "New tab (⌘T)",
        ]
        // Wide enough that every tab is drawn.
        let shown = helps(of: strip, width: 2400) { expected.isSubset(of: $0) }
        XCTAssertTrue(expected.isSubset(of: shown), "\(shown)")
    }

    /// Close's key closes the active tab, so only its × names it. Read from
    /// the whole tab: a tooltip on the tab itself would replace the ×'s.
    func testOnlyTheActiveTabsCloseNamesItsKey() {
        for (isSelected, help) in [(true, "Close tab (⌘W)"), (false, "Close tab")] {
            let expected: Set<String> = ["a.ipynb", help]
            let chip = TabChipView(
                tab: WorkspaceTabDescriptor(id: UUID(), kind: .notebook, title: "A", toolTip: "a.ipynb"),
                isSelected: isSelected,
                canClose: true,
                canMoveToNewWindow: false,
                isDragging: false,
                allocatedWidth: 200,
                palette: TabStripPalette(colorScheme: .dark),
                metrics: TabStripLayout.Metrics(),
                onSelect: {},
                onClose: {},
                onCloseOthers: {},
                onMoveToNewWindow: {},
                onDragChanged: {},
                onDragEnded: {},
                hovering: true
            )
            let shown = helps(of: chip, width: 300) { expected.isSubset(of: $0) }
            XCTAssertTrue(expected.isSubset(of: shown), "\(shown)")
        }
    }

    func testAFoldedStripNamesAnItemsKeyWhenItHasOne() {
        let strip = FoldedStrip(
            items: [
                .init(title: "Sidebar", systemImage: "sidebar.left", key: "⌃⌘S") {},
                .init(title: "Variables", systemImage: "list.bullet") {},
            ],
            axis: .vertical)
        let expected: Set<String> = ["Show Sidebar (⌃⌘S)", "Show Variables"]
        let shown = helps(of: strip, width: 300) { expected.isSubset(of: $0) }
        XCTAssertTrue(expected.isSubset(of: shown), "\(shown)")
    }

    func testTheFillButtonNamesRestoresKeyOnly() {
        for (fills, help) in [(true, "Restore the layout (⇧⌘↩)"), (false, "Fill the window with the panel")] {
            let shown = helps(of: FillButton(fills: fills, area: "panel", action: {}), width: 300) {
                $0.contains(help)
            }
            XCTAssertTrue(shown.contains(help), "\(shown)")
        }
    }

    func testAgentSettingsNamesItsKey() {
        let page = PageModel()
        var state = PageState()
        state.path = "New.ipynb"
        page.update(state)
        page.updateAgent(
            AgentSnapshot(
                enabled: true, messages: [], pendingApproval: nil, pendingEdits: [],
                sessionScopes: [], kernelLanguage: "typescript", modelLabel: "Test"))
        let help = "Agent Settings (⌥⌘,)"
        let shown = helps(of: AgentInspectorView(page: page, agent: page.agent), width: 340) {
            $0.contains(help)
        }
        XCTAssertTrue(shown.contains(help), "\(shown)")
    }

    /// The button on screen names the page's key, and takes a new one (#1684).
    func testTheAgentsNewFollowsThePagesKey() {
        let before = PageKeyStore.shared.keys
        // Every id, so that one with no key before gets none again.
        defer {
            PageKeyStore.shared.apply(
                Dictionary(uniqueKeysWithValues: PageKeyStore.ids.map { ($0, before[$0] ?? "") }))
        }
        PageKeyStore.shared.apply(["palette:agent-reset": ""])
        let words = "Start a new agent conversation"
        let help = "\(words) (F6)"
        var sawNoKey = false
        let shown = helps(of: AgentNewButton {}, width: 300) { found in
            if !sawNoKey, found.contains(words) {
                sawNoKey = true
                PageKeyStore.shared.apply(["palette:agent-reset": "F6"])
            }
            return found.contains(help)
        }
        XCTAssertTrue(sawNoKey, "no key at first: \(shown)")
        XCTAssertTrue(shown.contains(help), "\(shown)")
    }

    /// The accessibility help of what `view` shows, which `.help` sets, once
    /// `done` or after five seconds (as `SidebarSizeTests` reads it).
    private func helps(
        of view: some View, width: CGFloat, until done: (Set<String>) -> Bool
    ) -> Set<String> {
        // Borderless, so it may be wider than the screen.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.setContentSize(NSSize(width: width, height: 300))
        window.orderFront(nil)
        // SwiftUI makes most accessibility elements only for a client.
        let setValue = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        NSApplication.shared.perform(setValue, with: true, with: "AXEnhancedUserInterface")
        defer {
            NSApplication.shared.perform(setValue, with: false, with: "AXEnhancedUserInterface")
            TabDragCoordinator.shared.unregisterStrip(windowNumber: window.windowNumber)
            window.close()
        }
        var found: Set<String> = []
        let limit = Date().addingTimeInterval(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            found = []
            for host in descendants(of: window.contentView)
            where String(describing: type(of: host)).contains("HostingView") {
                visit(host, into: &found)
            }
        } while !done(found) && Date() < limit
        return found
    }

    private func visit(_ element: NSObject, into found: inout Set<String>) {
        if let help = value("accessibilityHelp", of: element) as? String { found.insert(help) }
        for child in value("accessibilityChildren", of: element) as? [NSObject] ?? [] {
            visit(child, into: &found)
        }
    }

    private func value(_ key: String, of element: NSObject) -> Any? {
        element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
    }

    private func descendants(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
#endif
