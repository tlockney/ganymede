#if os(macOS) && DEBUG
import AppKit
import SwiftUI

/// What `-UITesting` shows a UI test of the real menu's keys (#1169): the
/// page's palette can't prove the menu call sites, since the page's own
/// storage is seeded with the same keys and its rows show that copy.
enum MenuKeysReadout {
    /// The accessibility identifier of the element holding the readout.
    static let identifier = "uitest-menu-keys"

    /// View › Show/Hide Inspector and View › Show/Hide Toolbar (#1237): they
    /// take the person's key through `.userMenuKey` like the table's entries
    /// but aren't `menu:` rows, so the readout lists them besides the table.
    static let viewEntries: [MenuCommandEntry] = [
        MenuCommandEntry(
            id: "toggle-inspector", menu: "View", titles: ["Show Inspector", "Hide Inspector"],
            group: "View", shortcut: AppMenuShortcut.inspector),
        MenuCommandEntry(
            id: ZenMenu.toolbarID, menu: "View",
            titles: [ZenMenu.showToolbarTitle, ZenMenu.hideToolbarTitle],
            group: "View", shortcut: AppMenuShortcut.toolbar),
    ]

    /// What the readout lists: the table's entries, then `viewEntries`.
    static let entries = MenuCommandTable.entries + viewEntries

    /// One `id=glyphs;` for each rebindable entry, read from `menu` by the
    /// code the palette uses (`MenuCommands.find`, `keys(for:)`): `glyphs` is
    /// the item's key as the menu writes it (`⌃⌥⌘A`), `none` for an item with
    /// no key, `hidden` for a hidden item, and `absent` when the menu has no
    /// such item (or there is no menu), which is not the same as a wrong key.
    @MainActor
    static func text(menu: NSMenu?, entries: [MenuCommandEntry] = MenuKeysReadout.entries) -> String {
        entries.filter(\.rebindable).map { entry -> String in
            guard let menu, let found = MenuCommands.find(entry, in: menu) else {
                return "\(entry.id)=absent;"
            }
            if found.item.isHidden { return "\(entry.id)=hidden;" }
            let keys = MenuCommands.keys(for: found.item)
            return "\(entry.id)=\(keys.isEmpty ? "none" : keys);"
        }.joined()
    }
}

/// A one-point element, in the window under `-UITesting` only, whose
/// accessibility value is `MenuKeysReadout.text` for the app's real menu bar,
/// read again every half second so it follows the menu as SwiftUI builds it.
private struct MenuKeysReadoutOverlay: ViewModifier {
    @State private var readout = ""

    func body(content: Content) -> some View {
        if UITestHarness.isActive {
            content.overlay(alignment: .bottomTrailing) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    // The label, not the value: XCUITest reads a plain
                    // element's label but not always its value.
                    .accessibilityLabel(readout.isEmpty ? "Menu keys" : readout)
                    .accessibilityValue(readout)
                    .accessibilityIdentifier(MenuKeysReadout.identifier)
                    .task {
                        while !Task.isCancelled {
                            let text = MenuKeysReadout.text(menu: NSApp.mainMenu)
                            if text != readout { readout = text }
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                    }
            }
        } else {
            content
        }
    }
}

extension View {
    /// Adds the menu-keys readout under `-UITesting`.
    func menuKeysReadout() -> some View {
        modifier(MenuKeysReadoutOverlay())
    }
}
#else
import SwiftUI

extension View {
    func menuKeysReadout() -> some View { self }
}
#endif
