#if os(macOS)
import AppKit
import XCTest

/// `MenuBarIconRenderer` loads its SF Symbols once and reuses images (#1181):
/// a symbol lookup inside a drawing handler made CoreUI reopen the helper's
/// bundle catalog on every redraw, which failed after an update replaced the
/// bundle on disk.
@MainActor
final class MenuBarIconRendererTests: XCTestCase {
    private var loadedSymbols: [String] = []
    private let defaultLoader = MenuBarIconRenderer.symbolLoader

    override func setUp() {
        super.setUp()
        loadedSymbols = []
        MenuBarIconRenderer.resetCaches()
        MenuBarIconRenderer.symbolLoader = { [unowned self] name in
            self.loadedSymbols.append(name)
            return self.defaultLoader(name)
        }
    }

    override func tearDown() {
        MenuBarIconRenderer.symbolLoader = defaultLoader
        MenuBarIconRenderer.resetCaches()
        super.tearDown()
    }

    /// Draws `image` into a bitmap, which runs its drawing handler.
    private func render(_ image: NSImage) {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return XCTFail("Couldn't make a bitmap to draw into")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: MenuBarIconRenderer.iconSize))
        NSGraphicsContext.restoreGraphicsState()
    }

    func testDrawingNeverLooksUpSymbols() {
        let states: [MenuBarIconState] = [
            .runningIdle, .runningBusy, .needsApprovalOrError, .stoppedWithOtherServers, .stopped,
        ]
        let images = states.map { MenuBarIconRenderer.image(for: $0, differentiateWithoutColor: false) }
        XCTAssertEqual(loadedSymbols.sorted(), ["book.closed", "book.closed.fill"])
        for _ in 0..<3 {
            for image in images { render(image) }
        }
        // Redrawing, even of images asked for again, must not reach the loader.
        for state in states {
            render(MenuBarIconRenderer.image(for: state, differentiateWithoutColor: false))
        }
        XCTAssertEqual(loadedSymbols.sorted(), ["book.closed", "book.closed.fill"])
    }

    func testOneImagePerStateAndBusyVariant() {
        XCTAssertEqual(MenuBarIconRenderer.cachedImageCount, 0)
        _ = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: false)
        _ = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: true)
        XCTAssertEqual(MenuBarIconRenderer.cachedImageCount, 1)
        _ = MenuBarIconRenderer.image(for: .runningBusy, differentiateWithoutColor: false)
        _ = MenuBarIconRenderer.image(for: .runningBusy, differentiateWithoutColor: true)
        XCTAssertEqual(MenuBarIconRenderer.cachedImageCount, 3)
    }

    func testGlyphsAreLoadedOnceUpFront() {
        XCTAssertNotNil(MenuBarIconRenderer.glyphs["book.closed"])
        XCTAssertNotNil(MenuBarIconRenderer.glyphs["book.closed.fill"])
    }

    func testSameStateReturnsTheSameImage() {
        let first = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: false)
        let second = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: false)
        XCTAssertTrue(first === second)
    }

    func testOnlyTheBusyStateDependsOnDifferentiateWithoutColor() {
        let idleOff = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: false)
        let idleOn = MenuBarIconRenderer.image(for: .runningIdle, differentiateWithoutColor: true)
        XCTAssertTrue(idleOff === idleOn)
        let busyOff = MenuBarIconRenderer.image(for: .runningBusy, differentiateWithoutColor: false)
        let busyOn = MenuBarIconRenderer.image(for: .runningBusy, differentiateWithoutColor: true)
        XCTAssertFalse(busyOff === busyOn)
    }

    func testStoppedIsATemplateAndTheOthersAreNot() {
        XCTAssertTrue(MenuBarIconRenderer.image(for: .stopped, differentiateWithoutColor: false).isTemplate)
        XCTAssertFalse(MenuBarIconRenderer.image(for: .runningBusy, differentiateWithoutColor: false).isTemplate)
        XCTAssertEqual(MenuBarIconRenderer.image(for: .stopped).size, MenuBarIconRenderer.iconSize)
    }
}
#endif
