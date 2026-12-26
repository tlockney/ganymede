#if os(macOS)
import AppKit

/// Renders the 18×18 pt status-bar icon for `GanymedeMenuBar.app` (#1089, #1092).
///
/// Uses an `NSImage` drawing handler so AppKit automatically re-renders for
/// Dark/Light menu bars, wallpaper tinting, Retina scales, and the
/// Differentiate Without Color accessibility setting.
enum MenuBarIconRenderer {
    static let iconSize = NSSize(width: 18, height: 18)

    /// How symbols are looked up. A seam for tests, which swap in a counting
    /// loader; the default is `NSImage(systemSymbolName:accessibilityDescription:)`.
    @MainActor static var symbolLoader: (String) -> NSImage? = { name in
        NSImage(systemSymbolName: name, accessibilityDescription: "Ganymede")
    }

    /// The two SF Symbols the icon draws, loaded once per cache fill.
    /// The drawing handlers below run on every redraw, so a symbol lookup there
    /// ran on each redraw. The likely trigger for #1181 is that
    /// `NSImage(systemSymbolName:)` consults the running app's bundle catalog
    /// before the system's, so each redraw made CoreUI reopen
    /// `GanymedeMenuBar.app`'s catalog; after Sparkle replaced the bundle on
    /// disk that failed with "unable to find a bundle" about every 16 s. The
    /// fix removes the per-redraw lookups whatever the exact CoreUI path.
    /// `apps/apple/scripts/check-menubar-bundle-swap.sh` (apple-ui-tests.yml) proves it by
    /// swapping the bundle under a running helper. The cache is filled by the
    /// first `image(for:)` call, at launch, and the handlers only read it.
    @MainActor private static var glyphCache: [String: NSImage]?

    @MainActor static var glyphs: [String: NSImage] {
        if let glyphCache { return glyphCache }
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
        var loaded: [String: NSImage] = [:]
        for name in ["book.closed", "book.closed.fill"] {
            if let symbol = symbolLoader(name)?.withSymbolConfiguration(config) {
                loaded[name] = symbol
            }
        }
        glyphCache = loaded
        return loaded
    }

    /// Images already built, keyed by what they draw. The handlers read
    /// dynamic colors and redraw by themselves, so one image per key is enough.
    @MainActor private static var imageCache: [ImageKey: NSImage] = [:]

    private struct ImageKey: Hashable {
        let state: MenuBarIconState
        let differentiateWithoutColor: Bool
    }

    /// Number of images built so far (for tests).
    @MainActor static var cachedImageCount: Int { imageCache.count }

    /// Drops the symbol and image caches (for tests).
    @MainActor static func resetCaches() {
        glyphCache = nil
        imageCache = [:]
    }

    @MainActor static func image(
        for state: MenuBarIconState,
        differentiateWithoutColor: Bool = NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    ) -> NSImage {
        _ = glyphs
        let cacheKey = ImageKey(
            state: state,
            // Only the busy badge changes shape with the setting.
            differentiateWithoutColor: state == .runningBusy && differentiateWithoutColor
        )
        if let cached = imageCache[cacheKey] { return cached }
        let built = makeImage(for: state, differentiateWithoutColor: differentiateWithoutColor)
        imageCache[cacheKey] = built
        return built
    }

    /// Carries the cached symbols into the drawing handlers, which only read them.
    private struct Glyphs: @unchecked Sendable {
        let symbols: [String: NSImage]
    }

    @MainActor private static func makeImage(
        for state: MenuBarIconState,
        differentiateWithoutColor: Bool
    ) -> NSImage {
        let loaded = Glyphs(symbols: glyphs)
        if state == .stopped {
            let image = NSImage(size: iconSize, flipped: false) { rect in
                drawGlyph(loaded.symbols["book.closed"], in: rect, color: .black)
                return true
            }
            image.isTemplate = true
            return image
        }

        let image = NSImage(size: iconSize, flipped: false) { rect in
            let isMuted = (state == .stoppedWithOtherServers)
            let symbolName = isMuted ? "book.closed" : "book.closed.fill"
            let glyphColor = isMuted
                ? NSColor.labelColor.withAlphaComponent(0.65)
                : NSColor.labelColor
            drawGlyph(loaded.symbols[symbolName], in: rect, color: glyphColor)
            drawBadge(for: state, in: rect, differentiateWithoutColor: differentiateWithoutColor)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawGlyph(_ symbol: NSImage?, in rect: NSRect, color: NSColor) {
        guard let symbol else { return }

        let size = symbol.size
        // Shift slightly top-left when rendering inside 18×18 so the bottom-right
        // semantic badge sits comfortably within the menu bar bounds.
        let origin = NSPoint(
            x: floor((rect.width - size.width) / 2) - 0.5,
            y: floor((rect.height - size.height) / 2) + 0.5
        )
        let targetRect = NSRect(origin: origin, size: size)

        guard let tinted = symbol.copy() as? NSImage else {
            symbol.draw(in: targetRect)
            return
        }
        tinted.isTemplate = false
        tinted.lockFocus()
        color.set()
        NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.draw(in: targetRect)
    }

    private static func drawBadge(
        for state: MenuBarIconState,
        in rect: NSRect,
        differentiateWithoutColor: Bool
    ) {
        guard let cgContext = NSGraphicsContext.current?.cgContext else { return }

        let badgeRect = NSRect(x: rect.maxX - 6.5, y: 1.0, width: 5.5, height: 5.5)
        let haloRect = badgeRect.insetBy(dx: -1.1, dy: -1.1)

        // Punch a crisp clear halo behind the badge so it stays legible over the glyph.
        cgContext.saveGState()
        cgContext.setBlendMode(.clear)
        switch state {
        case .needsApprovalOrError:
            trianglePath(in: haloRect).fill()
        case .runningBusy where differentiateWithoutColor:
            diamondPath(in: haloRect).fill()
        default:
            NSBezierPath(ovalIn: haloRect).fill()
        }
        cgContext.restoreGState()

        switch state {
        case .runningIdle:
            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()

        case .runningBusy:
            NSColor.controlAccentColor.setFill()
            if differentiateWithoutColor {
                diamondPath(in: badgeRect).fill()
            } else {
                NSBezierPath(ovalIn: badgeRect).fill()
            }

        case .needsApprovalOrError:
            NSColor.systemOrange.setFill()
            trianglePath(in: badgeRect).fill()

        case .stoppedWithOtherServers:
            NSColor.labelColor.setStroke()
            let ring = NSBezierPath(ovalIn: badgeRect.insetBy(dx: 0.7, dy: 0.7))
            ring.lineWidth = 1.4
            ring.stroke()

        case .stopped:
            break
        }
    }

    private static func diamondPath(in rect: NSRect) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.midX, y: rect.maxY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
        path.line(to: NSPoint(x: rect.midX, y: rect.minY))
        path.line(to: NSPoint(x: rect.minX, y: rect.midY))
        path.close()
        return path
    }

    private static func trianglePath(in rect: NSRect) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.midX, y: rect.maxY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        path.line(to: NSPoint(x: rect.minX, y: rect.minY))
        path.close()
        return path
    }
}
#endif
