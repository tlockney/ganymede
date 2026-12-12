#if os(macOS)
import AppKit
import SwiftUI

/// Hosts a SwiftUI popover view in an `NSPopover` anchored to a macOS toolbar
/// item so it stays open across toolbar status changes, ignores offscreen
/// toolbar copies (`window == nil`), anchors to and hit-tests the full toolbar
/// item pill when onscreen, and falls back to
/// `NSPopover.show(relativeTo: NSToolbarItem)` when the item is in toolbar
/// overflow (#892, #919, #1070).
@MainActor
final class KernelPopoverPresenter: NSObject, NSPopoverDelegate {
    enum PresentationTarget {
        case view(NSView, parent: NSWindow, hitTarget: NSView)
        case toolbarItem(NSToolbarItem, parent: NSWindow)

        var parentWindow: NSWindow {
            switch self {
            case .view(_, let parent, _), .toolbarItem(_, let parent):
                return parent
            }
        }
    }

    private struct WeakView {
        weak var view: NSView?
    }

    /// Owns the active local event monitor, window-close observer, and popover
    /// reference so they are always torn down even if the presenter is
    /// deallocated without an explicit `close()`.
    private final class ActivePresentation {
        var monitor: Any?
        var closeObserver: NSObjectProtocol?
        var frameObservers: [NSObjectProtocol] = []
        var popover: NSPopover?
        var onDeinit: (() -> Void)?

        func invalidate(closingPopover: Bool) {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
                self.closeObserver = nil
            }
            frameObservers.forEach { NotificationCenter.default.removeObserver($0) }
            frameObservers = []
            let current = popover
            popover = nil
            if closingPopover, let current {
                current.delegate = nil
                if current.isShown {
                    current.close()
                }
                current.contentViewController = nil
            }
        }

        deinit {
            if Thread.isMainThread {
                invalidate(closingPopover: true)
            } else {
                if let monitor {
                    NSEvent.removeMonitor(monitor)
                }
                if let closeObserver {
                    NotificationCenter.default.removeObserver(closeObserver)
                }
                frameObservers.forEach { NotificationCenter.default.removeObserver($0) }
            }
            onDeinit?()
        }
    }

    private var anchorViews: [WeakView] = []
    private weak var lastToolbarItem: NSToolbarItem?
    private weak var lastWindow: NSWindow?
    private weak var activeHitTarget: NSView?
    private var activePresentation: ActivePresentation?

    var isShown: Bool { activePresentation?.popover?.isShown == true }
    var activePopover: NSPopover? { activePresentation?.popover }
    var hasActiveMonitor: Bool { activePresentation?.monitor != nil }
    var hasCloseObserver: Bool { activePresentation?.closeObserver != nil }
    var hasFrameObservers: Bool { activePresentation?.frameObservers.isEmpty == false }

    /// Optional test hook invoked when an active presentation tears down on `deinit`.
    var onActivePresentationDeinit: (() -> Void)?

    /// Records an `AnchorView` instance created by `KernelPopoverAnchorReader`.
    /// On macOS 26+, SwiftUI/AppKit toolbars maintain offscreen copies of a
    /// toolbar button's label (`window == nil`) alongside the live onscreen
    /// view and update those offscreen copies after the live view. Tracking
    /// weak references to all candidates lets `resolvedAnchorView()` pick the
    /// live attached view instead of letting an offscreen copy overwrite a
    /// single anchor pointer.
    func registerAnchor(_ view: NSView) {
        anchorViews.removeAll { $0.view == nil || $0.view === view }
        if view.window != nil {
            anchorViews.append(WeakView(view: view))
            rememberToolbarContext(for: view)
        } else {
            anchorViews.insert(WeakView(view: view), at: 0)
        }
    }

    /// Picks the best currently attached `AnchorView`, ignoring offscreen or
    /// detached copies whose `window` is `nil`.
    func resolvedAnchorView() -> NSView? {
        anchorViews.removeAll { $0.view == nil }
        let windowed = anchorViews.compactMap(\.view).filter { $0.window != nil }
        return windowed.last(where: {
            $0.window?.isVisible == true && !$0.isHiddenOrHasHiddenAncestor
                && $0.bounds.width > 0 && $0.bounds.height > 0
        })
            ?? windowed.last(where: {
                !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 && $0.bounds.height > 0
            })
            ?? windowed.last(where: { !$0.isHiddenOrHasHiddenAncestor })
            ?? windowed.last
    }

    /// Resolves the onscreen anchor (preferring the enclosing visible
    /// `NSToolbarItem.view` so the popover aligns with and hit-tests the full
    /// toolbar pill) or falls back to the item itself when overflowed. Returns
    /// `nil` when the toolbar is hidden (`toolbar.isVisible == false`), the
    /// window isn't visible for an overflowed item, or the item is no longer in
    /// the toolbar.
    func resolvePresentationTarget() -> PresentationTarget? {
        if let anchor = resolvedAnchorView(), let parent = anchor.window {
            if let toolbar = parent.toolbar, let item = toolbarItem(containing: anchor, in: parent) {
                lastToolbarItem = item
                lastWindow = parent
                guard toolbar.isVisible else { return nil }

                if visibleToolbarItem(containing: anchor, in: parent) === item,
                   let itemView = item.view,
                   itemView.window === parent,
                   !itemView.isHiddenOrHasHiddenAncestor,
                   itemView.bounds.width > 0,
                   itemView.bounds.height > 0 {
                    return .view(itemView, parent: parent, hitTarget: itemView)
                }

                // If the item is overflowed (not in visibleItems) or its view is
                // hidden/zero-sized while still attached to the window, fall back
                // to `NSPopover.show(relativeTo: NSToolbarItem)` when valid.
                if canPresentRelativeToToolbarItem(item, in: parent) {
                    return .toolbarItem(item, parent: parent)
                }
                if !anchor.isHiddenOrHasHiddenAncestor,
                   anchor.bounds.width > 0,
                   anchor.bounds.height > 0 {
                    return .view(anchor, parent: parent, hitTarget: anchor)
                }
                return nil
            }
            rememberToolbarContext(for: anchor)
            return .view(anchor, parent: parent, hitTarget: anchor)
        }

        if let item = lastToolbarItem,
           let parent = lastWindow,
           canPresentRelativeToToolbarItem(item, in: parent) {
            return .toolbarItem(item, parent: parent)
        }
        return nil
    }

    @discardableResult
    func toggle<Content: View>(
        animates: Bool = !UITestHarness.isActive,
        @ViewBuilder content: (@escaping () -> Void) -> Content
    ) -> Bool {
        if isShown {
            close()
            return false
        }
        return show(animates: animates, content: content)
    }

    @discardableResult
    func show<Content: View>(
        animates: Bool = !UITestHarness.isActive,
        @ViewBuilder content: (@escaping () -> Void) -> Content
    ) -> Bool {
        close()
        guard let target = resolvePresentationTarget() else { return false }

        let root = content { [weak self] in
            self?.close()
        }
        let hostingController = NSHostingController(rootView: root)
        hostingController.sizingOptions = .preferredContentSize

        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = animates
        popover.delegate = self
        popover.contentViewController = hostingController

        let presentation = ActivePresentation()
        presentation.popover = popover
        presentation.onDeinit = onActivePresentationDeinit
        activePresentation = presentation

        switch target {
        case .view(let anchor, let parent, let hitTarget):
            activeHitTarget = hitTarget
            let positioning = Self.positioning(for: anchor, in: parent)
            let edge: NSRectEdge = positioning.view.isFlipped ? .maxY : .minY
            popover.show(relativeTo: positioning.rect, of: positioning.view, preferredEdge: edge)
            if positioning.view !== anchor {
                presentation.frameObservers = followFrameChanges(
                    of: anchor, in: parent, popover: popover
                )
            }
        case .toolbarItem(let item, _):
            activeHitTarget = item.view
            popover.show(relativeTo: item)
        }

        guard popover.isShown else {
            cleanup(closingPopover: true)
            return false
        }

        let parent = target.parentWindow
        presentation.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parent,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }

        presentation.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleLocalEvent(event) ?? event
            }
        }
        return true
    }

    /// The view and rect to show the popover against for a toolbar anchor: the
    /// window's frame view, at the anchor's rect. On macOS 26 a toolbar item's
    /// view isn't in the app's accessibility tree, and a popover shown against
    /// it was left out too, so XCUITest and VoiceOver couldn't reach it (#1229).
    /// The frame view is in the tree, and the popover still points at the pill.
    /// Falls back to the anchor itself when the window has no frame view.
    static func positioning(for anchor: NSView, in parent: NSWindow) -> (view: NSView, rect: NSRect) {
        guard let frameView = parent.contentView?.superview, anchor.isDescendant(of: frameView) else {
            return (anchor, anchor.bounds)
        }
        return (frameView, frameView.convert(anchor.bounds, from: anchor))
    }

    /// The rect is fixed in the frame view's coordinates, so when the pill
    /// moves or resizes while the popover is open (its text follows the
    /// kernel's status), move the popover's rect with it, as AppKit did when
    /// the pill was the positioning view.
    private func followFrameChanges(
        of anchor: NSView,
        in parent: NSWindow,
        popover: NSPopover
    ) -> [NSObjectProtocol] {
        let views = [anchor, anchor.superview].compactMap { $0 }
        return views.map { view in
            view.postsFrameChangedNotifications = true
            return NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: view,
                queue: .main
            ) { [weak anchor, weak parent, weak popover] _ in
                MainActor.assumeIsolated {
                    guard let anchor, let parent, let popover, popover.isShown else { return }
                    let positioning = Self.positioning(for: anchor, in: parent)
                    // Shown against the frame view, so only a frame-view rect fits.
                    guard positioning.view !== anchor else { return }
                    if popover.positioningRect != positioning.rect {
                        popover.positioningRect = positioning.rect
                    }
                }
            }
        }
    }

    /// Processes local mouse-down and Escape key events while the popover is
    /// shown: Escape dismisses and consumes the event; clicks inside the
    /// popover (or its child/sheet windows) or on the toolbar pill pass through;
    /// clicks anywhere else dismiss the popover.
    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        guard let popover = activePresentation?.popover, popover.isShown else { return event }
        if event.type == .keyDown, event.keyCode == 53 {
            close()
            return nil
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            if isEventInsidePopover(event, popover: popover) {
                return event
            }
            if isEventOnToggleTarget(event) {
                return event
            }
            close()
        }
        return event
    }

    func isEventInsidePopover(_ event: NSEvent, popover: NSPopover) -> Bool {
        guard let popWindow = popover.contentViewController?.view.window,
              let eventWindow = event.window else { return false }
        return eventWindow === popWindow
            || popWindow.childWindows?.contains(eventWindow) == true
            || eventWindow.sheetParent === popWindow
    }

    func isEventOnToggleTarget(_ event: NSEvent) -> Bool {
        guard let eventWindow = event.window else { return false }
        return isPointOnToggleTarget(event.locationInWindow, in: eventWindow)
    }

    func isPointOnToggleTarget(_ windowPoint: NSPoint, in window: NSWindow) -> Bool {
        let hitTarget: NSView? = if let active = activeHitTarget, active.window != nil {
            active
        } else {
            resolvedAnchorView()
        }
        guard let hitTarget,
              let targetWindow = hitTarget.window,
              window === targetWindow else { return false }
        let pt = hitTarget.convert(windowPoint, from: nil)
        return hitTarget.bounds.contains(pt)
    }

    func close() {
        cleanup(closingPopover: true)
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let closed = notification.object as? NSPopover,
                  closed === self.activePresentation?.popover else { return }
            cleanup(closingPopover: false)
        }
    }

    private func cleanup(closingPopover: Bool) {
        activeHitTarget = nil
        let presentation = activePresentation
        activePresentation = nil
        presentation?.invalidate(closingPopover: closingPopover)
    }

    private func canPresentRelativeToToolbarItem(_ item: NSToolbarItem, in window: NSWindow) -> Bool {
        guard window.isVisible,
              let toolbar = window.toolbar,
              toolbar.isVisible,
              item.toolbar === toolbar,
              toolbar.items.contains(where: { $0 === item }) else {
            return false
        }
        return true
    }

    private func rememberToolbarContext(for view: NSView) {
        guard let window = view.window else { return }
        lastWindow = window
        if let item = toolbarItem(containing: view, in: window) {
            lastToolbarItem = item
        }
    }

    private func visibleToolbarItem(containing view: NSView, in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.visibleItems?.first { item in
            guard let itemView = item.view else { return false }
            return view.isDescendant(of: itemView)
        }
    }

    private func toolbarItem(containing view: NSView, in window: NSWindow) -> NSToolbarItem? {
        visibleToolbarItem(containing: view, in: window)
            ?? window.toolbar?.items.first { item in
                guard let itemView = item.view else { return false }
                return view.isDescendant(of: itemView)
            }
    }
}

/// Captures each underlying `NSView` created for a SwiftUI toolbar button's
/// label (both the live onscreen view and any offscreen copies SwiftUI/AppKit
/// maintains) and forwards them to `KernelPopoverPresenter.registerAnchor(_:)`.
struct KernelPopoverAnchorReader: NSViewRepresentable {
    let onView: (NSView) -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onView = onView
        onView(view)
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.onView = onView
        onView(nsView)
    }

    final class AnchorView: NSView {
        var onView: ((NSView) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onView?(self)
        }
    }
}
#endif
