#if os(macOS)
import AppKit

/// Renders the 18×18 pt status-bar icon for `GanymedeMenuBar.app` (#1089, #1092).
///
/// Uses an `NSImage` drawing handler so AppKit automatically re-renders for
/// Dark/Light menu bars, wallpaper tinting, Retina scales, and the
/// Differentiate Without Color accessibility setting.
enum MenuBarIconRenderer {
    static let iconSize = NSSize(width: 18, height: 18)

    static func image(
        for state: MenuBarIconState,
        differentiateWithoutColor: Bool = NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    ) -> NSImage {
        if state == .stopped {
            let image = NSImage(size: iconSize, flipped: false) { rect in
                drawGlyph(symbolName: "book.closed", in: rect, color: .black)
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
            drawGlyph(symbolName: symbolName, in: rect, color: glyphColor)
            drawBadge(for: state, in: rect, differentiateWithoutColor: differentiateWithoutColor)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawGlyph(symbolName: String, in rect: NSRect, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Ganymede")?
            .withSymbolConfiguration(config)
        else { return }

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
