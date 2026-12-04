import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// An area of a notebook window or iPad workspace that can fill it (#250, #276).
enum WindowArea: String, CaseIterable, Codable {
    case notebook, panel, inspector
}

/// Which area, if any, fills the window (#250, #276). The others fold into thin
/// strips at its edges (or hide on iPad); restoring brings back the layout from
/// before, which this never changes: whether the sidebar, panel and inspector
/// show stays where the window keeps it.
struct WindowLayout: Equatable {
    private(set) var filled: WindowArea?

    /// The area's fill control, or ⇧⌘↩: fills the window with it, or
    /// restores the layout when it already fills it.
    mutating func toggle(_ area: WindowArea) {
        filled = filled == area ? nil : area
    }

    mutating func restore() {
        filled = nil
    }

    /// The panel or inspector was shown or hidden some other way (its
    /// menu item, shortcut or button): the layout comes back, so the
    /// change shows. Hiding the filled area itself also restores; showing
    /// it, as filling it does, keeps it filled.
    mutating func noteChange(of area: WindowArea, shown: Bool) {
        guard let filled else { return }
        if filled == area && shown { return }
        self.filled = nil
    }

    /// Whether `area` is drawn, given whether the window shows it outside
    /// a fill: the filled area always, the others only with none filled.
    func shows(_ area: WindowArea, normally shown: Bool) -> Bool {
        guard let filled else { return shown }
        return filled == area
    }

    /// Whether `area` is folded into a strip: another area fills the window.
    func folds(_ area: WindowArea) -> Bool {
        filled != nil && filled != area
    }
}

/// View › Fill Window and Restore Layout's titles (#250), which the Mac's
/// palette finds the item by (#1167).
enum FillWindowTitle {
    static let fill = "Fill Window"
    static let restore = "Restore Layout"
}

/// Keyboard shortcuts for Mac main-menu commands whose ownership must not
/// collide (#885).
enum MacCommandShortcuts {
    /// View › Fill Window / Restore Layout (#250).
    static let fillWindow = KeyboardShortcut(.return, modifiers: [.command, .shift])

    /// Cell › Run All Cells (#207, #885): `nil` on Mac so View › Fill Window
    /// keeps exclusive ownership of `⇧⌘↩`.
    static let runAllCells: KeyboardShortcut? = nil
}

#if os(macOS)
/// Tracks whether the Mac window's keyboard focus (`firstResponder`) sits
/// inside the right inspector (#249), so `⇧⌘↩` fills the window with the
/// inspector when it has focus, matching `terminalHasKeyboard(in:)`.
enum InspectorFocus {
    static let viewIdentifier = NSUserInterfaceItemIdentifier("ganymede.inspector")

    /// Invisible non-interactive marker view placed behind `Inspector` so
    /// AppKit responder checks can locate the inspector's live window rect
    /// without altering SwiftUI's view or accessibility hierarchy.
    struct RegionMarker: NSViewRepresentable {
        func makeNSView(context: Context) -> RegionView {
            RegionView()
        }

        func updateNSView(_ view: RegionView, context: Context) {}
    }

    final class RegionView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            identifier = InspectorFocus.viewIdentifier
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Whether `window.firstResponder` sits inside the inspector view:
    /// either as a descendant of a view tagged with `viewIdentifier`, or
    /// geometrically contained within the visible `RegionView` inside the
    /// window.
    @MainActor
    static func hasKeyboard(in window: NSWindow) -> Bool {
        guard let responderView = window.firstResponder as? NSView,
              !responderView.isHiddenOrHasHiddenAncestor
        else { return false }
        var current: NSView? = responderView
        while let view = current {
            if view.identifier == viewIdentifier { return true }
            current = view.superview
        }
        guard let contentView = window.contentView,
              responderView !== contentView,
              responderView.isDescendant(of: contentView),
              let region = visibleRegion(in: contentView)
        else { return false }
        // Since macOS 14 (`clipsToBounds == false` by default), `visibleRect`
        // can expand beyond `bounds` out to the nearest clipping ancestor (such
        // as the entire window frame). Intersect with `bounds` so non-clipping
        // controls keep their own rect while tall scrollable views still clamp
        // to their clip viewport; fall back to `bounds` when off-screen/empty.
        let visibleInBounds = responderView.visibleRect.intersection(responderView.bounds)
        let rect = (visibleInBounds.isNull || visibleInBounds.isEmpty) ? responderView.bounds : visibleInBounds
        guard !rect.isEmpty, !region.bounds.isEmpty else { return false }
        let responderInContent = responderView.convert(rect, to: contentView).standardized
        let regionInContent = region.convert(region.bounds, to: contentView).standardized
        return regionInContent.insetBy(dx: -1, dy: -1).contains(responderInContent)
    }

    @MainActor
    static func visibleRegion(in view: NSView?) -> RegionView? {
        guard let view, !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let region = view as? RegionView, !region.frame.isEmpty { return region }
        for child in view.subviews {
            if let region = visibleRegion(in: child) { return region }
        }
        return nil
    }
}

/// Whether the inspector has the keyboard in `window`: `⇧⌘↩` then fills the
/// window with the inspector rather than the notebook (#249, #250).
@MainActor
func inspectorHasKeyboard(in window: NSWindow) -> Bool {
    InspectorFocus.hasKeyboard(in: window)
}
#endif
