import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// An sRGB colour used to check sidebar foreground contrast against its
/// translucent tint (#878, #896) without launching a window.
struct SidebarRGB: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// This translucent foreground composited over an opaque `backdrop`.
    func composited(over backdrop: SidebarRGB) -> SidebarRGB {
        SidebarRGB(
            red: red * alpha + backdrop.red * (1 - alpha),
            green: green * alpha + backdrop.green * (1 - alpha),
            blue: blue * alpha + backdrop.blue * (1 - alpha)
        )
    }

    /// Relative luminance in sRGB per WCAG 2.1.
    var relativeLuminance: Double {
        0.2126 * Self.linearize(red)
            + 0.7152 * Self.linearize(green)
            + 0.0722 * Self.linearize(blue)
    }

    /// Contrast ratio (>= 1) against `background`.
    func contrastRatio(against background: SidebarRGB) -> Double {
        let l1 = relativeLuminance
        let l2 = background.relativeLuminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func linearize(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }
}

/// The Mac sidebar's tint, brand ink and caption colours (#896, #878, #856),
/// matching `SidebarTint.colorset` for the default Ganymede theme and reading
/// every other theme from `public/themes/catalog.json` so tests verify WCAG AA
/// contrast (>= 4.5:1) across all themes and appearances.
enum SidebarPalette {
    /// Warm cream tint in light mode (#F3EFE6 at 75%), replacing the grey
    /// 14% navy wash while keeping glass refraction behind the panel.
    static let lightTint = SidebarRGB(red: 0.952941, green: 0.937255, blue: 0.901961, alpha: 0.750)
    /// Navy tint in dark mode (#2B3A67 at 55%), matching `SidebarTint`.
    static let darkTint = SidebarRGB(red: 0.168627, green: 0.227451, blue: 0.403922, alpha: 0.550)

    /// Navy ink (#1B2036) for light-mode sidebar headings, tabs and labels.
    static let lightInk = SidebarRGB(red: 0.105882, green: 0.125490, blue: 0.211765)
    /// Moon cream (#F4E9D8) for the wordmark on the dark navy glass.
    static let darkBrand = SidebarRGB(red: 0.956863, green: 0.913725, blue: 0.847059)

    /// Navy-slate (#3E4663) for light-mode captions, clearing >= 4.5:1 even
    /// over dark desktop content behind the translucent light glass.
    static let lightCaption = SidebarRGB(red: 0.243137, green: 0.274510, blue: 0.388235)
    /// Cool slate (#B8BDD1) for dark-mode captions on navy glass and Inspector.
    static let darkCaption = SidebarRGB(red: 0.721569, green: 0.741176, blue: 0.819608)

    static func tint(isDark: Bool, theme: CatalogTheme = AppTheme.currentThemeSnapshot) -> SidebarRGB {
        theme.rgb(.sidebarTint, isDark: isDark)
    }

    static func ink(isDark: Bool, theme: CatalogTheme = AppTheme.currentThemeSnapshot) -> SidebarRGB {
        theme.rgb(.sidebarInk, isDark: isDark)
    }

    static func brand(isDark: Bool, theme: CatalogTheme = AppTheme.currentThemeSnapshot) -> SidebarRGB {
        theme.rgb(.sidebarBrand, isDark: isDark)
    }

    static func caption(isDark: Bool, theme: CatalogTheme = AppTheme.currentThemeSnapshot) -> SidebarRGB {
        theme.rgb(.sidebarCaption, isDark: isDark)
    }
}

/// Shared secondary-caption style across the sidebar's lists, empty states,
/// tab capsule and project foot (#878, #856), resolving dynamically from the
/// active theme so every theme stays >= 4.5:1 in both appearances.
struct SidebarCaption: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.appTheme.color(.sidebarCaption, for: environment.colorScheme)
    }
}

/// Brand wordmark ink ("Ganymede") in the sidebar header (#896, #856).
struct SidebarBrand: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.appTheme.color(.sidebarBrand, for: environment.colorScheme)
    }
}

/// Primary ink for non-selected sidebar chrome outside `List` selection
/// highlights (#896, #856).
struct SidebarInk: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.appTheme.color(.sidebarInk, for: environment.colorScheme)
    }
}

#if os(macOS)
/// Tints the enclosing `NSGlassEffectView` created by `NavigationSplitView`
/// (#896, #856) rather than painting an unclipped SwiftUI `.background(...)` over
/// `contentView`, so macOS 26 keeps its floating rounded inset corners and
/// macOS 27 keeps its top scroll pocket unobstructed.
struct SidebarGlassTint: NSViewRepresentable {
    @Environment(\.appTheme) private var appTheme

    func makeNSView(context: Context) -> TintHostView {
        TintHostView()
    }

    func updateNSView(_ view: TintHostView, context: Context) {
        view.applyTintIfNeeded(theme: appTheme)
    }

    final class TintHostView: NSView {
        private weak var tintedGlass: NSGlassEffectView?
        private var lastAppearance: NSAppearance.Name?
        private var lastThemeID: String?
        private var explicitTheme: CatalogTheme?
        private var themeObserver: ThemeObserver?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            themeObserver = observeAppTheme { [weak self] in
                guard let self else { return }
                self.explicitTheme = nil
                self.applyTint(force: false)
            }
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            themeObserver = observeAppTheme { [weak self] in
                guard let self else { return }
                self.explicitTheme = nil
                self.applyTint(force: false)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            applyTintSoon()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyTintSoon()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyTint(force: true)
        }

        override func layout() {
            super.layout()
            applyTint(force: false)
        }

        override func viewWillDraw() {
            super.viewWillDraw()
            applyTint(force: false)
        }

        func applyTintIfNeeded(theme: CatalogTheme? = nil) {
            if let theme {
                explicitTheme = theme
            }
            applyTint(force: false)
        }

        private func applyTintSoon() {
            applyTint(force: false)
            DispatchQueue.main.async { [weak self] in
                self?.applyTint(force: false)
            }
        }

        private func applyTint(force: Bool) {
            guard let glass = enclosingGlassEffectView() else { return }
            let match = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            let theme = explicitTheme ?? AppTheme.currentThemeSnapshot
            guard force || glass !== tintedGlass || match != lastAppearance || theme.id != lastThemeID else {
                return
            }
            glass.tintColor = resolvedTint(for: match, theme: theme)
            tintedGlass = glass
            lastAppearance = match
            lastThemeID = theme.id
        }

        private func resolvedTint(for match: NSAppearance.Name?, theme: CatalogTheme) -> NSColor {
            SidebarPalette.tint(isDark: match == .darkAqua, theme: theme).nsColor
        }

        private func enclosingGlassEffectView() -> NSGlassEffectView? {
            var current = superview
            while let view = current {
                if let glass = view as? NSGlassEffectView { return glass }
                current = view.superview
            }
            return nil
        }
    }
}
#endif
