#if os(macOS)
import AppKit
import SwiftUI
import XCTest

/// Regression coverage for `KernelPopoverPresenter` (#892, #919, #1070):
/// macOS 26+ toolbars create offscreen `AnchorView` copies (`window == nil`)
/// that run `updateNSView` after the live onscreen view, so the presenter must
/// resolve the live attached view, avoid bricking toggle state when presentation
/// fails, anchor/hit-test against the full toolbar pill, guard overflow
/// presentation against hidden toolbars / non-visible windows / removed items,
/// handle local dismissal/keep-open events, and clean up on deinit.
@MainActor
final class KernelPopoverPresenterTests: XCTestCase {
    private final class SingleItemToolbarDelegate: NSObject, NSToolbarDelegate {
        let itemID = NSToolbarItem.Identifier("test-kernel-chip")
        let item: NSToolbarItem

        init(view: NSView) {
            let item = NSToolbarItem(itemIdentifier: itemID)
            item.view = view
            self.item = item
            super.init()
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [itemID]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [itemID]
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            itemIdentifier == itemID ? item : nil
        }
    }

    private func makeWindow(width: CGFloat = 600, height: CGFloat = 400) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeMouseEvent(
        type: NSEvent.EventType = .leftMouseDown,
        location: NSPoint,
        in window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        in window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testOffscreenAnchorCopiesRegisteredAfterLiveViewDoNotHijackResolution() {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let liveAnchor = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        content.addSubview(liveAnchor)
        window.contentView = content

        let offscreenCopy1 = NSView(frame: .zero)
        let offscreenCopy2 = NSView(frame: .zero)

        let presenter = KernelPopoverPresenter()
        presenter.registerAnchor(liveAnchor)
        // Mirror macOS 26/27 ToolbarItem update order where offscreen copies update last.
        presenter.registerAnchor(offscreenCopy1)
        presenter.registerAnchor(offscreenCopy2)

        XCTAssertTrue(presenter.resolvedAnchorView() === liveAnchor)
    }

    func testResolvedAnchorViewPrefersVisibleNonZeroWindowedAnchorOverHiddenZeroAndUnshown() {
        let visibleWindow = makeWindow()
        let visibleContent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let visibleAnchor = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        let hiddenInVisibleWindow = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        hiddenInVisibleWindow.isHidden = true
        let zeroBoundsInVisibleWindow = NSView(frame: .zero)
        visibleContent.addSubview(visibleAnchor)
        visibleContent.addSubview(hiddenInVisibleWindow)
        visibleContent.addSubview(zeroBoundsInVisibleWindow)
        visibleWindow.contentView = visibleContent
        visibleWindow.orderBack(nil)
        defer { visibleWindow.orderOut(nil) }

        let unshownWindow = makeWindow()
        let unshownContent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let unshownAnchor = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        unshownContent.addSubview(unshownAnchor)
        unshownWindow.contentView = unshownContent

        // Tier 1: visible window + non-hidden + non-zero beats later unshown, hidden, and zero-bounds views.
        let presenter = KernelPopoverPresenter()
        presenter.registerAnchor(visibleAnchor)
        presenter.registerAnchor(unshownAnchor)
        presenter.registerAnchor(hiddenInVisibleWindow)
        presenter.registerAnchor(zeroBoundsInVisibleWindow)
        XCTAssertTrue(presenter.resolvedAnchorView() === visibleAnchor)

        // Tier 2: unshown window + non-hidden + non-zero beats later hidden and zero-bounds views.
        let tier2Presenter = KernelPopoverPresenter()
        tier2Presenter.registerAnchor(unshownAnchor)
        tier2Presenter.registerAnchor(zeroBoundsInVisibleWindow)
        tier2Presenter.registerAnchor(hiddenInVisibleWindow)
        XCTAssertTrue(tier2Presenter.resolvedAnchorView() === unshownAnchor)

        // Tier 3: non-hidden zero-bounds view beats a later hidden view.
        let tier3Presenter = KernelPopoverPresenter()
        tier3Presenter.registerAnchor(zeroBoundsInVisibleWindow)
        tier3Presenter.registerAnchor(hiddenInVisibleWindow)
        XCTAssertTrue(tier3Presenter.resolvedAnchorView() === zeroBoundsInVisibleWindow)

        // Tier 4: hidden windowed view is still returned if it is the only windowed view.
        let tier4Presenter = KernelPopoverPresenter()
        tier4Presenter.registerAnchor(hiddenInVisibleWindow)
        XCTAssertTrue(tier4Presenter.resolvedAnchorView() === hiddenInVisibleWindow)
    }

    func testDetachingOldAnchorFallsBackToReplacementWindowedAnchor() {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let oldAnchor = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        let newAnchor = NSView(frame: NSRect(x: 20, y: 20, width: 184, height: 16))
        content.addSubview(oldAnchor)
        content.addSubview(newAnchor)
        window.contentView = content

        let presenter = KernelPopoverPresenter()
        presenter.registerAnchor(oldAnchor)
        presenter.registerAnchor(newAnchor)

        // Simulate AppKit detaching the replaced view and firing viewDidMoveToWindow() with window == nil.
        oldAnchor.removeFromSuperview()
        presenter.registerAnchor(oldAnchor)

        XCTAssertTrue(presenter.resolvedAnchorView() === newAnchor)
    }

    func testFailedToggleWithoutWindowedAnchorDoesNotBrickLaterClicks() {
        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }

        let offscreen = NSView(frame: .zero)
        presenter.registerAnchor(offscreen)

        // Clicking while no windowed anchor exists must fail cleanly without sticking open.
        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel") })
        XCTAssertFalse(presenter.isShown)
        XCTAssertFalse(presenter.hasActiveMonitor)
        XCTAssertFalse(presenter.hasCloseObserver)
        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel") })
        XCTAssertFalse(presenter.isShown)

        // Once a live anchor attaches to a window, toggling opens, closes, and re-opens.
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let liveAnchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(liveAnchor)
        window.contentView = content
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        presenter.registerAnchor(liveAnchor)
        presenter.registerAnchor(offscreen)

        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        XCTAssertTrue(presenter.hasActiveMonitor)
        XCTAssertTrue(presenter.hasCloseObserver)

        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)
        XCTAssertFalse(presenter.hasActiveMonitor)
        XCTAssertFalse(presenter.hasCloseObserver)

        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
    }

    func testFailedNSPopoverPresentationCleansUpAndDoesNotBrickLaterToggle() {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let liveAnchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(liveAnchor)
        window.contentView = content
        // Window is NOT ordered onscreen, so resolvePresentationTarget() returns `.view(...)`,
        // but NSPopover.show(relativeTo:of:preferredEdge:) fails with `popover.isShown == false`.

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(liveAnchor)

        XCTAssertNotNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)
        XCTAssertNil(presenter.activePopover)
        XCTAssertFalse(presenter.hasActiveMonitor)
        XCTAssertFalse(presenter.hasCloseObserver)

        // Ordering the window visible lets the next toggle succeed cleanly.
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        XCTAssertNotNil(presenter.activePopover)
        XCTAssertTrue(presenter.hasActiveMonitor)
        XCTAssertTrue(presenter.hasCloseObserver)
    }

    func testPrefersEnclosingVisibleToolbarItemViewAndHitTestsFullPillPadding() {
        let window = makeWindow()
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 36))
        let innerAnchor = NSView(frame: NSRect(x: 6, y: 10, width: 212, height: 16))
        itemView.addSubview(innerAnchor)

        let delegate = SingleItemToolbarDelegate(view: itemView)
        let toolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.Toolbar")
        toolbar.delegate = delegate
        window.toolbar = toolbar
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }

        let offscreen = NSView(frame: .zero)
        presenter.registerAnchor(innerAnchor)
        presenter.registerAnchor(offscreen)

        guard case .view(let targetView, let parent, let hitTarget) = presenter.resolvePresentationTarget() else {
            return XCTFail("Expected .view presentation target for visible toolbar item")
        }
        XCTAssertTrue(parent === window)
        XCTAssertTrue(targetView === itemView)
        XCTAssertTrue(hitTarget === itemView)

        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        XCTAssertTrue(presenter.hasActiveMonitor)

        // A click in the glass pill padding (inside itemView, outside innerAnchor) counts as the toggle target.
        let paddingPoint = itemView.convert(NSPoint(x: 2, y: 2), to: nil)
        XCTAssertTrue(presenter.isPointOnToggleTarget(paddingPoint, in: window))

        let outsidePoint = itemView.convert(NSPoint(x: -20, y: -20), to: nil)
        XCTAssertFalse(presenter.isPointOnToggleTarget(outsidePoint, in: window))
    }

    func testLocalEventHandlerKeepsPopoverOpenForPillPopoverChildAndSheetAndClosesOutsideOrOnEscape() throws {
        let window = makeWindow()
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 36))
        let innerAnchor = NSView(frame: NSRect(x: 6, y: 10, width: 212, height: 16))
        itemView.addSubview(innerAnchor)

        let delegate = SingleItemToolbarDelegate(view: itemView)
        let toolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.Events")
        toolbar.delegate = delegate
        window.toolbar = toolbar
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(innerAnchor)

        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        XCTAssertTrue(presenter.hasActiveMonitor)

        let popWindow = try XCTUnwrap(presenter.activePopover?.contentViewController?.view.window)

        // 1. Click in toolbar pill padding passes through and keeps popover open.
        let paddingPoint = itemView.convert(NSPoint(x: 2, y: 2), to: nil)
        let pillClick = try makeMouseEvent(location: paddingPoint, in: window)
        XCTAssertTrue(pillClick.window === window)
        XCTAssertNotNil(presenter.handleLocalEvent(pillClick))
        XCTAssertTrue(presenter.isShown)

        // 2. Click inside the popover window passes through and keeps popover open.
        let insidePopoverClick = try makeMouseEvent(location: NSPoint(x: 10, y: 10), in: popWindow)
        XCTAssertTrue(insidePopoverClick.window === popWindow)
        XCTAssertNotNil(presenter.handleLocalEvent(insidePopoverClick))
        XCTAssertTrue(presenter.isShown)

        // 3. Click inside a child window attached to the popover stays open.
        let childWindow = makeWindow(width: 120, height: 80)
        popWindow.addChildWindow(childWindow, ordered: .above)
        defer {
            popWindow.removeChildWindow(childWindow)
            childWindow.orderOut(nil)
        }
        let childClick = try makeMouseEvent(location: NSPoint(x: 10, y: 10), in: childWindow)
        XCTAssertTrue(childClick.window === childWindow)
        XCTAssertNotNil(presenter.handleLocalEvent(childClick))
        XCTAssertTrue(presenter.isShown)

        // 4. Click inside a sheet attached to the popover stays open.
        let sheetWindow = makeWindow(width: 140, height: 90)
        popWindow.beginSheet(sheetWindow)
        defer {
            popWindow.endSheet(sheetWindow)
            sheetWindow.orderOut(nil)
        }
        XCTAssertTrue(sheetWindow.sheetParent === popWindow)
        let sheetClick = try makeMouseEvent(location: NSPoint(x: 10, y: 10), in: sheetWindow)
        XCTAssertTrue(sheetClick.window === sheetWindow)
        XCTAssertNotNil(presenter.handleLocalEvent(sheetClick))
        XCTAssertTrue(presenter.isShown)
        popWindow.endSheet(sheetWindow)
        sheetWindow.orderOut(nil)

        // 5. Non-Escape keyDown passes through and keeps popover open.
        let letterKey = try makeKeyEvent(keyCode: 0, characters: "a", in: window)
        XCTAssertNotNil(presenter.handleLocalEvent(letterKey))
        XCTAssertTrue(presenter.isShown)

        // 6. Escape keyDown closes popover and consumes the event (returns nil).
        let escapeKey = try makeKeyEvent(keyCode: 53, characters: "\u{1B}", in: window)
        XCTAssertNil(presenter.handleLocalEvent(escapeKey))
        XCTAssertFalse(presenter.isShown)
        XCTAssertFalse(presenter.hasActiveMonitor)

        // 7. Re-open and verify outside leftMouseDown closes popover.
        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        let outsideClick = try makeMouseEvent(location: NSPoint(x: 10, y: 10), in: window)
        XCTAssertNotNil(presenter.handleLocalEvent(outsideClick))
        XCTAssertFalse(presenter.isShown)

        // 8. Re-open and verify outside rightMouseDown closes popover.
        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        let outsideRightClick = try makeMouseEvent(type: .rightMouseDown, location: NSPoint(x: 10, y: 10), in: window)
        XCTAssertNotNil(presenter.handleLocalEvent(outsideRightClick))
        XCTAssertFalse(presenter.isShown)
    }

    func testOverflowFallbackShowsPopoverWhenAnchorDetaches() {
        let window = makeWindow()
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 36))
        let innerAnchor = NSView(frame: NSRect(x: 6, y: 10, width: 212, height: 16))
        itemView.addSubview(innerAnchor)

        let delegate = SingleItemToolbarDelegate(view: itemView)
        let toolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.Overflow")
        toolbar.delegate = delegate
        window.toolbar = toolbar
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(innerAnchor)

        // Simulate toolbar overflow detaching the onscreen item view while keeping the item in toolbar.items.
        innerAnchor.removeFromSuperview()
        presenter.registerAnchor(innerAnchor)

        XCTAssertNil(presenter.resolvedAnchorView())
        guard case .toolbarItem(let item, let parent) = presenter.resolvePresentationTarget() else {
            return XCTFail("Expected .toolbarItem overflow fallback when anchor detaches")
        }
        XCTAssertTrue(item === delegate.item)
        XCTAssertTrue(parent === window)

        // Actually present and dismiss via `NSPopover.show(relativeTo: NSToolbarItem)`.
        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
        XCTAssertTrue(presenter.hasActiveMonitor)
        XCTAssertTrue(presenter.hasCloseObserver)

        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)
    }

    func testOverflowFallbackRefusesHiddenToolbarUnshownWindowAndRemovedOrSwappedItem() {
        let window = makeWindow()
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 36))
        let innerAnchor = NSView(frame: NSRect(x: 6, y: 10, width: 212, height: 16))
        itemView.addSubview(innerAnchor)

        let delegate = SingleItemToolbarDelegate(view: itemView)
        let toolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.OverflowGuards")
        toolbar.delegate = delegate
        window.toolbar = toolbar
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(innerAnchor)

        // Detach anchor so presentation goes through the overflow fallback path.
        innerAnchor.removeFromSuperview()
        presenter.registerAnchor(innerAnchor)
        XCTAssertNil(presenter.resolvedAnchorView())

        // 1. Hidden toolbar (`View > Hide Toolbar`) must return nil / false and NOT crash NSPopover.show(relativeTo:).
        toolbar.isVisible = false
        XCTAssertNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)
        toolbar.isVisible = true

        // 2. Non-visible window must return nil / false.
        window.orderOut(nil)
        XCTAssertNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        window.orderBack(nil)

        // 3. Swapping the window's toolbar invalidates the old item (`item.toolbar !== toolbar`).
        let otherToolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.OtherToolbar")
        window.toolbar = otherToolbar
        XCTAssertNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        window.toolbar = toolbar

        // 4. Removing the item from `toolbar.items` must return nil / false.
        toolbar.removeItem(at: 0)
        XCTAssertNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.show(animates: false) { _ in Text("Kernel").padding() })
    }

    func testHiddenOrZeroBoundsAnchorInOverflowedToolbarItemFallsBackToToolbarItem() {
        let window = makeWindow(width: 600, height: 400)
        let kernelItemView = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 36))
        let innerAnchor = NSView(frame: NSRect(x: 6, y: 10, width: 212, height: 16))
        kernelItemView.addSubview(innerAnchor)

        let delegate = SingleItemToolbarDelegate(view: kernelItemView)
        let toolbar = NSToolbar(identifier: "KernelPopoverPresenterTests.HiddenInToolbar")
        toolbar.delegate = delegate
        window.toolbar = toolbar
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(innerAnchor)
        XCTAssertTrue(innerAnchor.window === window)

        // Hidden toolbar item view (still attached to `window`) must fall back to `.toolbarItem`, not `.view`.
        kernelItemView.isHidden = true
        XCTAssertTrue(presenter.resolvedAnchorView() === innerAnchor)
        guard case .toolbarItem(let hiddenResolvedItem, let hiddenParent) = presenter.resolvePresentationTarget() else {
            return XCTFail("Expected .toolbarItem fallback when toolbar item's view is hidden")
        }
        XCTAssertTrue(hiddenResolvedItem === delegate.item)
        XCTAssertTrue(hiddenParent === window)

        // Zero-bounds toolbar item view (still attached to `window`) must also fall back to `.toolbarItem`.
        kernelItemView.isHidden = false
        kernelItemView.frame = .zero
        innerAnchor.frame = .zero
        XCTAssertTrue(presenter.resolvedAnchorView() === innerAnchor)
        guard case .toolbarItem(let zeroResolvedItem, let zeroParent) = presenter.resolvePresentationTarget() else {
            return XCTFail("Expected .toolbarItem fallback when toolbar item's view has zero bounds")
        }
        XCTAssertTrue(zeroResolvedItem === delegate.item)
        XCTAssertTrue(zeroParent === window)

        // When the toolbar itself is hidden, even a still-attached toolbar item returns nil.
        toolbar.isVisible = false
        XCTAssertNil(presenter.resolvePresentationTarget())
    }

    func testStalePopoverDidCloseDoesNotTearDownNewlyShownPopoverAndWindowCloseCleansUp() {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let liveAnchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(liveAnchor)
        window.contentView = content
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(liveAnchor)

        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)

        // A delayed popoverDidClose from a different/prior NSPopover must not clear the active one.
        let stalePopover = NSPopover()
        presenter.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: stalePopover))
        XCTAssertTrue(presenter.isShown)

        // Closing the parent window triggers NSWindow.willCloseNotification and tears down the popover.
        window.close()
        XCTAssertFalse(presenter.isShown)
        XCTAssertFalse(presenter.hasActiveMonitor)
        XCTAssertFalse(presenter.hasCloseObserver)
    }

    func testDeinitWhileShownClosesPopoverAndCleansUpRegistrations() {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let liveAnchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(liveAnchor)
        window.contentView = content
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        var deinitCalled = false
        weak var weakPopover: NSPopover?

        do {
            let presenter = KernelPopoverPresenter()
            presenter.onActivePresentationDeinit = { deinitCalled = true }
            presenter.registerAnchor(liveAnchor)

            XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
            XCTAssertTrue(presenter.isShown)
            weakPopover = presenter.activePopover
            XCTAssertNotNil(weakPopover)
        }

        XCTAssertTrue(deinitCalled)
        XCTAssertFalse(weakPopover?.isShown == true)
    }

    func testSwiftUIToolbarItemStaysResponsiveAcrossTitleLabelOverflowAndHideToolbar() {
        let state = KernelPopoverToolbarHarnessState()
        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }

        let window = makeWindow(width: 900, height: 500)
        window.contentView = NSHostingView(rootView: KernelPopoverToolbarHarnessView(state: state, presenter: presenter))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        state.title = "Fremont Bridge"
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        state.chipText = "TypeScript · M5 Air · Running"
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        XCTAssertNotNil(presenter.resolvedAnchorView()?.window)
        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)

        // Updating the chip while open must keep the popover visible.
        state.chipText = "TypeScript · M5 Air · Idle"
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(presenter.isShown)

        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)

        // Narrow window to force real SwiftUI toolbar overflow (`>>`) and present via `.toolbarItem`.
        window.setContentSize(NSSize(width: 220, height: 400))
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        if case .toolbarItem = presenter.resolvePresentationTarget() {
            XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
            XCTAssertTrue(presenter.isShown)
            XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
            XCTAssertFalse(presenter.isShown)
        } else {
            XCTFail("Expected narrowed SwiftUI toolbar to fall back to .toolbarItem")
        }

        // Hiding the toolbar (`View > Hide Toolbar`) must fail cleanly instead of throwing NSInvalidArgumentException.
        window.toolbar?.isVisible = false
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(presenter.resolvePresentationTarget())
        XCTAssertFalse(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertFalse(presenter.isShown)

        // Showing the toolbar again and widening restores normal presentation.
        window.toolbar?.isVisible = true
        window.setContentSize(NSSize(width: 900, height: 500))
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(presenter.toggle(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.isShown)
    }

    func testPositionsAgainstTheWindowFrameViewAtTheAnchorsRect() throws {
        // #1229: on macOS 26 a popover shown against a toolbar item's view is
        // left out of the accessibility tree, so it's shown against the frame
        // view (which is in the tree) at the same rect.
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let anchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(anchor)
        window.contentView = content
        let frameView = try XCTUnwrap(content.superview)

        let positioning = KernelPopoverPresenter.positioning(for: anchor, in: window)
        XCTAssertTrue(positioning.view === frameView)
        XCTAssertEqual(positioning.rect, frameView.convert(anchor.bounds, from: anchor))
        XCTAssertEqual(positioning.rect.size, anchor.bounds.size)

        // An anchor outside the window's frame view keeps itself.
        let stray = NSView(frame: NSRect(x: 0, y: 0, width: 50, height: 10))
        let strayPositioning = KernelPopoverPresenter.positioning(for: stray, in: window)
        XCTAssertTrue(strayPositioning.view === stray)
        XCTAssertEqual(strayPositioning.rect, stray.bounds)
    }

    func testPopoverRectFollowsThePillWhenItMovesOrResizesWhileOpen() throws {
        let window = makeWindow()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let anchor = NSView(frame: NSRect(x: 40, y: 300, width: 184, height: 16))
        content.addSubview(anchor)
        window.contentView = content
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let frameView = try XCTUnwrap(content.superview)

        let presenter = KernelPopoverPresenter()
        defer { presenter.close() }
        presenter.registerAnchor(anchor)
        XCTAssertTrue(presenter.show(animates: false) { _ in Text("Kernel").padding() })
        XCTAssertTrue(presenter.hasFrameObservers)
        let popover = try XCTUnwrap(presenter.activePopover)
        XCTAssertEqual(popover.positioningRect, frameView.convert(anchor.bounds, from: anchor))

        // The pill's text follows the kernel's status, so it can resize and
        // move while the popover is open.
        anchor.frame = NSRect(x: 60, y: 300, width: 240, height: 16)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(popover.positioningRect, frameView.convert(anchor.bounds, from: anchor))

        presenter.close()
        XCTAssertFalse(presenter.hasFrameObservers)
    }
}

@MainActor
@Observable
private final class KernelPopoverToolbarHarnessState {
    var title: String?
    var chipText = "TypeScript · M5 Air · Idle"
}

private struct KernelPopoverToolbarHarnessView: View {
    @State var state: KernelPopoverToolbarHarnessState
    let presenter: KernelPopoverPresenter

    var body: some View {
        NavigationSplitView {
            Text("Sidebar")
        } detail: {
            Text("Detail")
        }
        .toolbar {
            if let title = state.title {
                ToolbarItem(placement: .navigation) {
                    Text(title).font(.headline)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .navigation) {
                Button {} label: {
                    HStack(spacing: 5) {
                        Circle().fill(.blue).frame(width: 7, height: 7)
                        Text(state.chipText)
                        Image(systemName: "chevron.down")
                    }
                    .background(KernelPopoverAnchorReader { presenter.registerAnchor($0) })
                }
            }
        }
        .toolbar(removing: state.title != nil ? .title : nil)
    }
}
#endif
