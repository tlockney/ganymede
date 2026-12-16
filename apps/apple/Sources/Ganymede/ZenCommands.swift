import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// The front window's Zen mode and toolbar, for the View menu items (#1173):
/// whether each is on, and how to toggle it. The Mac window and the iPad
/// scene each publish one as a focused scene value.
struct ZenToggles {
    var zen: Bool
    var toolbarShown: Bool
    var toggleZen: () -> Void
    var toggleToolbar: () -> Void
}

private struct ZenTogglesKey: FocusedValueKey {
    typealias Value = ZenToggles
}

extension FocusedValues {
    var zenToggles: ZenToggles? {
        get { self[ZenTogglesKey.self] }
        set { self[ZenTogglesKey.self] = newValue }
    }
}

/// View › Enter / Exit Zen Mode (⌃⌘Z).
struct ZenModeCommand: View {
    @FocusedValue(\.zenToggles) private var toggles

    var body: some View {
        #if os(macOS)
        Button(ZenMenu.zenTitle(inZen: toggles?.zen == true)) { toggles?.toggleZen() }
            .userMenuKey(ZenMenu.zenID, fixed: AppMenuShortcut.zen)
            .disabled(toggles == nil)
        #else
        // Never disabled on the iPad, and the key scene's toggles when the
        // focused value hasn't reached the menus (#1219): a menu built while
        // it was nil kept the item disabled, so ⌃⌘Z did nothing after a
        // fresh boot.
        Button(ZenMenu.zenTitle(inZen: (toggles ?? KeyScene.zenToggles)?.zen == true)) {
            (toggles ?? KeyScene.zenToggles)?.toggleZen()
        }
        .userMenuKey(ZenMenu.zenID, fixed: AppMenuShortcut.zen)
        .disabled(ZenMenu.unavailable(toggles))
        #endif
    }
}

#if os(macOS)
/// The key window's own toolbar, for View › Show / Hide Toolbar in windows
/// that publish no Zen toggles: whether it has one and shows it. AppKit
/// doesn't publish either, so this follows the key window and is refreshed
/// after the item runs.
@MainActor
@Observable
final class KeyWindowToolbar {
    static let shared = KeyWindowToolbar()

    private(set) var hasToolbar = false
    private(set) var isVisible = true
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
        }
    }

    func refresh() {
        let toolbar = NSApplication.shared.keyWindow?.toolbar
        hasToolbar = toolbar != nil
        isVisible = toolbar?.isVisible ?? true
    }

    /// Toggles the key window's toolbar, then reads it again once AppKit has.
    func toggle() {
        NSApplication.shared.keyWindow?.toggleToolbarShown(nil)
        refresh()
        DispatchQueue.main.async { [self] in refresh() }
    }
}
#endif

/// View › Show / Hide Toolbar (⌥⌘T). On the Mac it replaces the system's
/// own item, which the window's toolbar would otherwise add with the same
/// key. A window that isn't a notebook window (Terminal, an editor, the API
/// reference) publishes no toggles, so the item does what the system's did
/// there: toggles the key window's own toolbar, and is disabled with none.
struct ToolbarToggleCommand: View {
    @FocusedValue(\.zenToggles) private var toggles

    var body: some View {
        #if os(macOS)
        let keyWindow = KeyWindowToolbar.shared
        let shown = toggles?.toolbarShown ?? keyWindow.isVisible
        Button(ZenMenu.toolbarTitle(shown: shown)) {
            if let toggles {
                toggles.toggleToolbar()
            } else {
                keyWindow.toggle()
            }
        }
        .userMenuKey(ZenMenu.toolbarID, fixed: AppMenuShortcut.toolbar)
        .disabled(toggles == nil && !keyWindow.hasToolbar)
        #else
        // As Zen mode's item on the iPad (#1219): never disabled, and the key
        // scene's toggles when the focused value is nil.
        Button(ZenMenu.toolbarTitle(shown: (toggles ?? KeyScene.zenToggles)?.toolbarShown ?? true)) {
            (toggles ?? KeyScene.zenToggles)?.toggleToolbar()
        }
        .userMenuKey(ZenMenu.toolbarID, fixed: AppMenuShortcut.toolbar)
        .disabled(ZenMenu.unavailable(toggles))
        #endif
    }
}

#if os(iOS)
extension ZenMenu {
    /// Whether the View menu's Zen mode and toolbar items are disabled on
    /// iOS: on the iPhone, which has neither, while no scene offers them,
    /// so the items don't take ⌃⌘Z and ⌥⌘T from a hardware keyboard to do
    /// nothing. Never on the iPad, where a menu built before the scene's
    /// toggles arrived would keep the items disabled (#1219).
    @MainActor
    static func unavailable(_ toggles: ZenToggles?) -> Bool {
        UIDevice.current.userInterfaceIdiom != .pad && toggles == nil && KeyScene.zenToggles == nil
    }
}
#endif
