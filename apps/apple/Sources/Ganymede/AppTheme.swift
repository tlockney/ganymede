import Foundation
import Observation
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The user's appearance override (#856): follow the system, or force Light or Dark.
enum AppAppearance: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    #if os(macOS)
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
    #else
    var uiUserInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
    #endif
}

/// Persisted theme and appearance selection, matching `ThemeSetting` in
/// `src/lib/app-theme.ts` and bridged into web views via `window.ganymedeTheme`.
struct AppThemeSetting: Codable, Equatable, Sendable {
    var theme: String
    var appearance: AppAppearance

    init(theme: String = AppTheme.defaultID, appearance: AppAppearance = .system) {
        self.theme = theme
        self.appearance = appearance
    }

    private enum CodingKeys: String, CodingKey {
        case theme, appearance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? AppTheme.defaultID
        let raw = try c.decodeIfPresent(String.self, forKey: .appearance)
        appearance = raw.flatMap(AppAppearance.init(rawValue:)) ?? .system
    }
}

/// Preview swatch hex colors for one theme in light and dark appearance.
struct ThemeSwatches: Decodable, Equatable, Sendable {
    let light: [String]
    let dark: [String]

    func colors(for scheme: ColorScheme) -> [String] {
        scheme == .dark ? dark : light
    }
}

/// Page-level color tokens from `public/themes/catalog.json` shared with native chrome.
struct ThemePageTokens: Decodable, Equatable, Sendable {
    let accent: String
    let accentSoft: String
    let accentFill: String
    let onAccent: String
    let accentText: String
    let windowBg: String
    let sidebarSolid: String
    let text: String
    let heading: String
    let ready: String
    let orange: String
    let red: String
    let editorNumber: String
}

/// Native Apple chrome color tokens from `public/themes/catalog.json`.
struct ThemeChromeTokens: Decodable, Equatable, Sendable {
    let accentColor: String
    let sidebarTint: String
    let sidebarInk: String
    let sidebarBrand: String
    let sidebarCaption: String
    let statusBarText: String
    let titleText: String
    let tabTrough: String
    let tabInactiveText: String
    let tabPlus: String
    let tabMachineSurface: String
    let tabMachineBorder: String
    let tabMachineText: String
    let tabMachineInactiveText: String
    let tabMachineSecondaryText: String
    let tabTerminalSurface: String
    let tabTerminalBorder: String
    let tabTerminalText: String
    let tabTerminalChipBg: String
    let tabTerminalChipText: String
    let tabTerminalPrompt: String
    let ipadCurrentOutline: String
    let ipadOpenRowWash: String
    let phoneHeaderLeading: String
    let phoneHeaderTrailing: String
    let phoneHeaderTitle: String
    let phoneHeaderSubtitle: String
}

/// One light or dark appearance variant of a theme.
struct ThemeVariant: Decodable, Equatable, Sendable {
    let page: ThemePageTokens
    let chrome: ThemeChromeTokens

    func rawColor(for role: ThemeRole) -> String {
        switch role {
        case .accent: page.accent
        case .accentSoft: page.accentSoft
        case .accentColor: chrome.accentColor
        case .accentFill: page.accentFill
        case .onAccent: page.onAccent
        case .accentText: page.accentText
        case .editorNumber: page.editorNumber
        case .red: page.red
        case .ready: page.ready
        case .windowBackground: page.windowBg
        case .titleText: chrome.titleText
        case .statusBarText: chrome.statusBarText
        case .sidebarTint: chrome.sidebarTint
        case .sidebarInk: chrome.sidebarInk
        case .sidebarBrand: chrome.sidebarBrand
        case .sidebarCaption: chrome.sidebarCaption
        case .tabTrough: chrome.tabTrough
        case .tabInactiveText: chrome.tabInactiveText
        case .tabPlus: chrome.tabPlus
        case .tabMachineSurface: chrome.tabMachineSurface
        case .tabMachineBorder: chrome.tabMachineBorder
        case .tabMachineText: chrome.tabMachineText
        case .tabMachineInactiveText: chrome.tabMachineInactiveText
        case .tabMachineSecondaryText: chrome.tabMachineSecondaryText
        case .tabTerminalSurface: chrome.tabTerminalSurface
        case .tabTerminalBorder: chrome.tabTerminalBorder
        case .tabTerminalText: chrome.tabTerminalText
        case .tabTerminalChipBg: chrome.tabTerminalChipBg
        case .tabTerminalChipText: chrome.tabTerminalChipText
        case .tabTerminalPrompt: chrome.tabTerminalPrompt
        case .ipadCurrentOutline: chrome.ipadCurrentOutline
        case .ipadOpenRowWash: chrome.ipadOpenRowWash
        case .phoneHeaderLeading: chrome.phoneHeaderLeading
        case .phoneHeaderTrailing: chrome.phoneHeaderTrailing
        case .phoneHeaderTitle: chrome.phoneHeaderTitle
        case .phoneHeaderSubtitle: chrome.phoneHeaderSubtitle
        }
    }

    func rgb(_ role: ThemeRole) -> SidebarRGB {
        if let parsed = SidebarRGB.parse(rawColor(for: role)) {
            return parsed
        }
        return SidebarRGB(red: 0.5, green: 0.5, blue: 0.5)
    }

    func color(_ role: ThemeRole) -> Color {
        rgb(role).color
    }
}

/// One curated theme entry in `public/themes/catalog.json`.
struct CatalogTheme: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let description: String
    let swatches: ThemeSwatches
    let light: ThemeVariant
    let dark: ThemeVariant

    func variant(isDark: Bool) -> ThemeVariant {
        isDark ? dark : light
    }

    func variant(for scheme: ColorScheme) -> ThemeVariant {
        variant(isDark: scheme == .dark)
    }

    func rgb(_ role: ThemeRole, isDark: Bool) -> SidebarRGB {
        variant(isDark: isDark).rgb(role)
    }

    func color(_ role: ThemeRole, for scheme: ColorScheme) -> Color {
        variant(for: scheme).color(role)
    }
}

/// Top-level `public/themes/catalog.json` document.
struct ThemeCatalogDocument: Decodable, Equatable, Sendable {
    let version: Int
    let defaultTheme: String
    let themes: [CatalogTheme]
}

/// Semantic color roles driven dynamically by `ThemeStore` / `EnvironmentValues.appTheme`.
enum ThemeRole: Hashable, CaseIterable, Sendable {
    case accent
    case accentSoft
    case accentColor
    case accentFill
    case onAccent
    case accentText
    case editorNumber
    case red
    case ready
    case windowBackground
    case titleText
    case statusBarText
    case sidebarTint
    case sidebarInk
    case sidebarBrand
    case sidebarCaption
    case tabTrough
    case tabInactiveText
    case tabPlus
    case tabMachineSurface
    case tabMachineBorder
    case tabMachineText
    case tabMachineInactiveText
    case tabMachineSecondaryText
    case tabTerminalSurface
    case tabTerminalBorder
    case tabTerminalText
    case tabTerminalChipBg
    case tabTerminalChipText
    case tabTerminalPrompt
    case ipadCurrentOutline
    case ipadOpenRowWash
    case phoneHeaderLeading
    case phoneHeaderTrailing
    case phoneHeaderTitle
    case phoneHeaderSubtitle
}

extension SidebarRGB {
    /// Parses `#rgb`, `#rrggbb`, `#rrggbbaa`, `rgb(...)`, and `rgba(...)` strings
    /// from `public/themes/catalog.json`.
    static func parse(_ raw: String) -> SidebarRGB? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            if hex.count == 3 {
                let chars = Array(hex)
                guard let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                      let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                      let b = UInt8(String([chars[2], chars[2]]), radix: 16)
                else { return nil }
                return SidebarRGB(red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0)
            }
            if hex.count == 6 || hex.count == 8 {
                guard let value = UInt64(hex, radix: 16) else { return nil }
                if hex.count == 6 {
                    let r = Double((value >> 16) & 0xff) / 255.0
                    let g = Double((value >> 8) & 0xff) / 255.0
                    let b = Double(value & 0xff) / 255.0
                    return SidebarRGB(red: r, green: g, blue: b)
                } else {
                    let r = Double((value >> 24) & 0xff) / 255.0
                    let g = Double((value >> 16) & 0xff) / 255.0
                    let b = Double((value >> 8) & 0xff) / 255.0
                    let a = Double(value & 0xff) / 255.0
                    return SidebarRGB(red: r, green: g, blue: b, alpha: a)
                }
            }
            return nil
        }

        let lower = s.lowercased()
        let body: String
        if lower.hasPrefix("rgba("), lower.hasSuffix(")") {
            body = String(s.dropFirst(5).dropLast())
        } else if lower.hasPrefix("rgb("), lower.hasSuffix(")") {
            body = String(s.dropFirst(4).dropLast())
        } else {
            return nil
        }

        let parts = body
            .components(separatedBy: CharacterSet(charactersIn: ",/ \t"))
            .filter { !$0.isEmpty }
        guard parts.count == 3 || parts.count == 4,
              let r = Double(parts[0]),
              let g = Double(parts[1]),
              let b = Double(parts[2])
        else { return nil }
        let a: Double
        if parts.count == 4 {
            guard let parsedAlpha = Double(parts[3]) else { return nil }
            a = min(1, max(0, parsedAlpha))
        } else {
            a = 1
        }
        return SidebarRGB(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
    }

    #if os(macOS)
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }
    #else
    var uiColor: UIColor {
        UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }
    #endif
}

/// Catalog loader, JSON bridge helpers, and thread-safe active-theme snapshot (#856).
enum AppTheme {
    static let defaultID = "ganymede"
    static let defaultsKey = "appTheme"

    /// The web build's themes folder in the app bundle (`web/themes/catalog.json`).
    static var folder: URL? {
        Bundle.main.url(forResource: "web", withExtension: nil)?.appendingPathComponent("themes")
    }

    /// Compiled-in fallback matching `public/themes/catalog.json["ganymede"]` so
    /// unit tests and cold launch never crash if the bundle resource is absent.
    static let fallbackGanymede = CatalogTheme(
        id: "ganymede",
        name: "Ganymede",
        description: "Warm paper and moon-navy skies with Orbit Orange accents.",
        swatches: ThemeSwatches(
            light: ["#fbf9f5", "#ece6da", "#ffffff", "#f9a03f"],
            dark: ["#181c2f", "#141a33", "#232842", "#f9a03f"]
        ),
        light: ThemeVariant(
            page: ThemePageTokens(
                accent: "#b86a00",
                accentSoft: "rgba(249, 160, 63, 0.16)",
                accentFill: "#f9a03f",
                onAccent: "#2a1600",
                accentText: "#924900",
                windowBg: "#fbf9f5",
                sidebarSolid: "#ece6da",
                text: "#1d1d1f",
                heading: "#1d1d1f",
                ready: "#3d6fd6",
                orange: "#ff9500",
                red: "#ff3b30",
                editorNumber: "#1c00cf"
            ),
            chrome: ThemeChromeTokens(
                accentColor: "#a85f00",
                sidebarTint: "rgba(243, 239, 230, 0.75)",
                sidebarInk: "#1b2036",
                sidebarBrand: "#1b2036",
                sidebarCaption: "#3e4663",
                statusBarText: "rgba(60, 60, 67, 0.78)",
                titleText: "#1d1d1f",
                tabTrough: "#ece7dc",
                tabInactiveText: "#474e69",
                tabPlus: "#474e69",
                tabMachineSurface: "#eaf0fc",
                tabMachineBorder: "rgba(61, 111, 214, 0.45)",
                tabMachineText: "#1b294d",
                tabMachineInactiveText: "#28478f",
                tabMachineSecondaryText: "#41527a",
                tabTerminalSurface: "#ffffff",
                tabTerminalBorder: "rgba(29, 29, 31, 0.14)",
                tabTerminalText: "#1d1d1f",
                tabTerminalChipBg: "#0d1020",
                tabTerminalChipText: "#c9cbd6",
                tabTerminalPrompt: "#8fb3ff",
                ipadCurrentOutline: "#945000",
                ipadOpenRowWash: "rgba(27, 32, 54, 0.08)",
                phoneHeaderLeading: "#edeae2",
                phoneHeaderTrailing: "#f5eae0",
                phoneHeaderTitle: "#1b2036",
                phoneHeaderSubtitle: "#3e4663"
            )
        ),
        dark: ThemeVariant(
            page: ThemePageTokens(
                accent: "#f9a03f",
                accentSoft: "rgba(249, 160, 63, 0.18)",
                accentFill: "#f9a03f",
                onAccent: "#2a1600",
                accentText: "#fbb064",
                windowBg: "#181c2f",
                sidebarSolid: "#141a33",
                text: "#f5f5f7",
                heading: "#f4e9d8",
                ready: "#8fb3ff",
                orange: "#ff9f0a",
                red: "#ff453a",
                editorNumber: "#d9c97c"
            ),
            chrome: ThemeChromeTokens(
                accentColor: "#a85f00",
                sidebarTint: "rgba(43, 58, 103, 0.55)",
                sidebarInk: "#f5f5f7",
                sidebarBrand: "#f4e9d8",
                sidebarCaption: "#b8bdd1",
                statusBarText: "#a7adc6",
                titleText: "#f4e9d8",
                tabTrough: "#13172a",
                tabInactiveText: "#9aa0b8",
                tabPlus: "#a8a8b0",
                tabMachineSurface: "#1a2442",
                tabMachineBorder: "rgba(143, 179, 255, 0.35)",
                tabMachineText: "#dbe5ff",
                tabMachineInactiveText: "#b9c8f2",
                tabMachineSecondaryText: "#a7b4d8",
                tabTerminalSurface: "#0d1020",
                tabTerminalBorder: "rgba(255, 255, 255, 0.14)",
                tabTerminalText: "#e6e8f0",
                tabTerminalChipBg: "#0d1020",
                tabTerminalChipText: "#c9cbd6",
                tabTerminalPrompt: "#8fb3ff",
                ipadCurrentOutline: "#f9a03f",
                ipadOpenRowWash: "rgba(255, 255, 255, 0.11)",
                phoneHeaderLeading: "#2b3a67",
                phoneHeaderTrailing: "#3d2f3a",
                phoneHeaderTitle: "#f4e9d8",
                phoneHeaderSubtitle: "#b8bdd1"
            )
        )
    )

    /// Bundled themes loaded from `web/themes/catalog.json`, falling back to `fallbackGanymede`.
    static let catalog: [CatalogTheme] = {
        guard let url = folder?.appendingPathComponent("catalog.json"),
              let data = try? Data(contentsOf: url)
        else { return [fallbackGanymede] }
        let loaded = load(data)
        return loaded.isEmpty ? [fallbackGanymede] : loaded
    }()

    static func load(_ data: Data) -> [CatalogTheme] {
        (try? JSONDecoder().decode(ThemeCatalogDocument.self, from: data))?.themes ?? []
    }

    static func entry(_ id: String, in catalog: [CatalogTheme] = catalog) -> CatalogTheme? {
        catalog.first { $0.id == id }
    }

    static func resolvedTheme(_ id: String, in catalog: [CatalogTheme] = catalog) -> CatalogTheme {
        entry(id, in: catalog) ?? entry(defaultID, in: catalog) ?? catalog.first ?? fallbackGanymede
    }

    static func normalized(_ value: AppThemeSetting, catalog: [CatalogTheme] = catalog) -> AppThemeSetting {
        var result = value
        if entry(result.theme, in: catalog) == nil {
            result.theme = entry(defaultID, in: catalog)?.id ?? catalog.first?.id ?? defaultID
        }
        return result
    }

    // MARK: Thread-safe snapshot for nonisolated ShapeStyle / AppKit / UIKit providers

    private static let snapshotLock = NSLock()
    private nonisolated(unsafe) static var _snapshot: CatalogTheme = fallbackGanymede

    static var currentThemeSnapshot: CatalogTheme {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _snapshot
    }

    static func setThemeSnapshot(_ theme: CatalogTheme) {
        snapshotLock.lock()
        _snapshot = theme
        snapshotLock.unlock()
    }

    // MARK: AppKit / UIKit dynamic color helpers

    #if os(macOS)
    static func nsColor(_ role: ThemeRole, theme: CatalogTheme? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let current = theme ?? currentThemeSnapshot
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return current.rgb(role, isDark: isDark).nsColor
        }
    }
    #else
    static func uiColor(_ role: ThemeRole, theme: CatalogTheme? = nil) -> UIColor {
        UIColor { traits in
            let current = theme ?? currentThemeSnapshot
            return current.rgb(role, isDark: traits.userInterfaceStyle == .dark).uiColor
        }
    }
    #endif

    // MARK: WebView JS bridge

    /// The setting encoded as JS-safe JSON (`src/lib/app-theme.ts`'s `normalizeThemeSetting`).
    static func json(_ setting: AppThemeSetting) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(setting),
              var text = String(data: data, encoding: .utf8)
        else {
            return #"{"appearance":"system","theme":"ganymede"}"#
        }
        // Escape characters that can terminate script contexts or break JS parsers.
        text = text
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return text
    }

    static func pageScript(for setting: AppThemeSetting) -> WKUserScript {
        WKUserScript(
            source: "window.ganymedeTheme = \(json(setting));",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    static func updateScript(for setting: AppThemeSetting) -> String {
        let value = json(setting)
        return "window.ganymedeTheme = \(value); window.ganymedeSetTheme?.(\(value));"
    }
}

/// Live observable theme store driving native SwiftUI chrome, AppKit/UIKit
/// appearance overrides, and the `WKWebView` JS bridge (#856).
@Observable
@MainActor
final class ThemeStore {
    static let shared = ThemeStore()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let updatesGlobalSnapshot: Bool
    let catalog: [CatalogTheme]
    private var storedSetting: AppThemeSetting

    var setting: AppThemeSetting {
        get { storedSetting }
        set {
            let normalized = AppTheme.normalized(newValue, catalog: catalog)
            guard normalized != storedSetting else { return }
            storedSetting = normalized
            if let data = try? JSONEncoder().encode(normalized) {
                defaults.set(data, forKey: AppTheme.defaultsKey)
            }
            if updatesGlobalSnapshot {
                AppTheme.setThemeSnapshot(currentTheme)
                applyAppearance()
                NotificationCenter.default.post(name: .appThemeChanged, object: nil)
            }
        }
    }

    init(
        defaults: UserDefaults = UITestHarness.defaults,
        catalog: [CatalogTheme] = AppTheme.catalog,
        updatesGlobalSnapshot: Bool = true
    ) {
        self.defaults = defaults
        let resolvedCatalog = catalog.isEmpty ? [AppTheme.fallbackGanymede] : catalog
        self.catalog = resolvedCatalog
        self.updatesGlobalSnapshot = updatesGlobalSnapshot
        let loaded: AppThemeSetting
        if let data = defaults.data(forKey: AppTheme.defaultsKey),
           let decoded = try? JSONDecoder().decode(AppThemeSetting.self, from: data) {
            loaded = AppTheme.normalized(decoded, catalog: resolvedCatalog)
        } else {
            loaded = AppTheme.normalized(AppThemeSetting(), catalog: resolvedCatalog)
        }
        self.storedSetting = loaded
        if updatesGlobalSnapshot {
            AppTheme.setThemeSnapshot(AppTheme.resolvedTheme(loaded.theme, in: resolvedCatalog))
        }
    }

    var currentTheme: CatalogTheme {
        AppTheme.resolvedTheme(setting.theme, in: catalog)
    }

    var pageScript: WKUserScript {
        AppTheme.pageScript(for: setting)
    }

    var updateScript: String {
        AppTheme.updateScript(for: setting)
    }

    /// Applies the saved Light/Dark/System appearance to `NSApp` (macOS) or
    /// connected `UIWindow`s (iOS), yielding to `-UITesting --uitest-appearance`.
    func applyAppearance() {
        guard updatesGlobalSnapshot else { return }
        if UITestHarness.preferredColorScheme != nil {
            UITestHarness.applyAppearance()
            return
        }
        #if os(macOS)
        let target = setting.appearance.nsAppearance
        if let app = NSApp, app.appearance?.name != target?.name {
            app.appearance = target
        }
        #else
        let style = setting.appearance.uiUserInterfaceStyle
        UIWindow.appearance().overrideUserInterfaceStyle = style
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            applyAppearance(to: windowScene.windows)
        }
        #endif
    }

    #if !os(macOS)
    /// Applies the effective appearance override to the given `UIWindow`s
    /// (shared by `applyAppearance()` and unit tests).
    func applyAppearance(to windows: [UIWindow]) {
        let style = UITestHarness.preferredColorScheme.map {
            $0 == .dark ? UIUserInterfaceStyle.dark : .light
        } ?? setting.appearance.uiUserInterfaceStyle
        for window in windows where window.overrideUserInterfaceStyle != style {
            window.overrideUserInterfaceStyle = style
        }
    }
    #endif
}

extension Notification.Name {
    /// The app theme or appearance setting changed (`ThemeStore.shared.setting`).
    static let appThemeChanged = Notification.Name("GanymedeAppThemeChanged")
}

/// Calls `changed` on the main actor when the app theme changes, until released.
@MainActor
func observeAppTheme(_ changed: @escaping @MainActor () -> Void) -> ThemeObserver {
    ThemeObserver(NotificationCenter.default.addObserver(forName: .appThemeChanged, object: nil, queue: .main) { _ in
        Task { @MainActor in changed() }
    })
}

/// Self-unregistering `.appThemeChanged` observer token.
final class ThemeObserver {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

private struct AppThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue: CatalogTheme? = nil
}

extension EnvironmentValues {
    var appTheme: CatalogTheme {
        get { self[AppThemeEnvironmentKey.self] ?? AppTheme.currentThemeSnapshot }
        set { self[AppThemeEnvironmentKey.self] = newValue }
    }
}

/// Semantic `ShapeStyle` resolving dynamically from the active `CatalogTheme`
/// and `EnvironmentValues.colorScheme` (#856).
struct ThemeColor: ShapeStyle {
    let role: ThemeRole

    init(_ role: ThemeRole) {
        self.role = role
    }

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.appTheme.color(role, for: environment.colorScheme)
    }
}

extension View {
    /// Injects the live `CatalogTheme` into a root scene (#856).
    ///
    /// Appearance overrides are applied at the AppKit/UIKit layer via
    /// `ThemeStore.applyAppearance()` rather than `.preferredColorScheme(_:)`:
    /// passing `nil` back to `.preferredColorScheme(_:)` after `.light`/`.dark`
    /// fails to reset macOS `Settings` windows and iOS sheets to the system
    /// appearance.
    ///
    /// On iOS/iPadOS this also applies `.tint(...)` with the theme's accent
    /// color. On macOS, root `.tint(...)` is intentionally omitted because
    /// SwiftUI applies an ancestor `.tint` to every standard bordered `Button`
    /// and pop-up `Picker` bezel and label (dropping dark-mode controls — and
    /// disabled buttons in particular — far below legible contrast under dark
    /// accents like Ganymede's `#a85f00`), instead of leaving them in native
    /// neutral control styling.
    func appTheme(store: ThemeStore? = nil) -> some View {
        modifier(AppThemeModifier(store: store))
    }
}

private struct AppThemeModifier: ViewModifier {
    #if !os(macOS)
    @Environment(\.colorScheme) private var colorScheme
    #endif
    var store: ThemeStore?

    func body(content: Content) -> some View {
        let activeStore = store ?? .shared
        let theme = activeStore.currentTheme
        #if os(macOS)
        content
            .environment(\.appTheme, theme)
            .onAppear {
                activeStore.applyAppearance()
            }
        #else
        let resolvedScheme = UITestHarness.preferredColorScheme
            ?? activeStore.setting.appearance.preferredColorScheme
            ?? colorScheme
        content
            .tint(theme.color(.accentColor, for: resolvedScheme))
            .environment(\.appTheme, theme)
            .onAppear {
                activeStore.applyAppearance()
            }
        #endif
    }
}

#if os(macOS)
/// Tracks the last surface key (`themeID` or `"system"`) per `NSWindow` so
/// `window.backgroundColor` is assigned only when a window enters/leaves page
/// surface mode or switches themes, preventing AppKit redraw loops (#892, #856).
@MainActor
final class NotebookSurfaceTracker {
    static let shared = NotebookSurfaceTracker()

    private let applied = NSMapTable<NSWindow, NSString>.weakToStrongObjects()

    @discardableResult
    func apply(to window: NSWindow, usesPageSurface: Bool, theme: CatalogTheme) -> Bool {
        let key = (usesPageSurface ? theme.id : "system") as NSString
        if applied.object(forKey: window) == key {
            return false
        }
        applied.setObject(key, forKey: window)
        window.backgroundColor = usesPageSurface
            ? AppTheme.nsColor(.windowBackground, theme: theme)
            : .windowBackgroundColor
        return true
    }

    func appliedKey(for window: NSWindow) -> String? {
        applied.object(forKey: window) as String?
    }
}
#endif

/// Theme and appearance picker for Mac `Settings › Appearance` and iPad/iPhone
/// `Settings › Appearance`, displayed above `CodeFontSettings` (#856).
struct ThemeSettings: View {
    @Environment(\.colorScheme) private var colorScheme

    private var store: ThemeStore { ThemeStore.shared }

    private var previewScheme: ColorScheme {
        UITestHarness.preferredColorScheme
            ?? store.setting.appearance.preferredColorScheme
            ?? colorScheme
    }

    private var appearanceBinding: Binding<AppAppearance> {
        Binding(
            get: { store.setting.appearance },
            set: { store.setting.appearance = $0 }
        )
    }

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Section {
            Picker("Appearance", selection: appearanceBinding) {
                ForEach(AppAppearance.allCases) { appearance in
                    Text(appearance.title).tag(appearance)
                }
            }
            .pickerStyle(.segmented)

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(store.catalog) { theme in
                    ThemeSwatchCard(
                        theme: theme,
                        scheme: previewScheme,
                        selected: store.setting.theme == theme.id,
                        onSelect: { store.setting.theme = theme.id }
                    )
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Theme")
        } footer: {
            Text("Applies to notebook pages and app chrome. Saved on this device.")
        }
    }
}

private struct ThemeSwatchCard: View {
    let theme: CatalogTheme
    let scheme: ColorScheme
    let selected: Bool
    let onSelect: () -> Void

    var body: some View {
        let variant = theme.variant(for: scheme)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(Array(theme.swatches.colors(for: scheme).enumerated()), id: \.offset) { _, hex in
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(SidebarRGB.parse(hex)?.color ?? Color.secondary)
                            .frame(height: 16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                            )
                    }
                }
                HStack(spacing: 4) {
                    Text(theme.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(variant.color(.accent))
                    }
                }
                Text(theme.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? variant.color(.accentSoft) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? variant.color(.accent) : Color.primary.opacity(0.12),
                        lineWidth: selected ? 2 : 0.5
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel("\(theme.name) theme")
        .accessibilityValue(selected ? "Selected" : "")
        .accessibilityIdentifier("theme-card-\(theme.id)")
    }
}
