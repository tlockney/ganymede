import CoreGraphics
import Foundation
import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Shared helpers for loading `public/themes/catalog.json` inside unit tests
/// (both `GanymedeTests` on macOS and `GanymedeTests-iOS` on iOS, #856).
enum ThemeTestSupport {
    static let themesDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../../../web/public/themes")
        .standardizedFileURL

    static func loadCatalogData() throws -> Data {
        try Data(contentsOf: themesDirectory.appendingPathComponent("catalog.json"))
    }

    static func loadCatalog() throws -> [CatalogTheme] {
        let themes = AppTheme.load(try loadCatalogData())
        XCTAssertFalse(themes.isEmpty, "public/themes/catalog.json should decode at least one theme")
        return themes
    }
}

/// Theme catalog decoding, persistence, JS bridge escaping, asset parity, and
/// live AppKit chrome updates (#856).
final class AppThemeTests: XCTestCase {
    func testCatalogDecodesCuratedThemesAndMatchesFallbackGanymede() throws {
        let doc = try JSONDecoder().decode(ThemeCatalogDocument.self, from: try ThemeTestSupport.loadCatalogData())
        XCTAssertEqual(doc.version, 1)
        XCTAssertEqual(doc.defaultTheme, "ganymede")
        XCTAssertEqual(doc.themes.map(\.id), ["ganymede", "tahoe", "solarized", "nord"])

        let ganymede = try XCTUnwrap(doc.themes.first { $0.id == "ganymede" })
        XCTAssertEqual(
            ganymede,
            AppTheme.fallbackGanymede,
            "AppTheme.fallbackGanymede must stay identical to public/themes/catalog.json[\"ganymede\"]"
        )

        for theme in doc.themes {
            XCTAssertEqual(theme.swatches.light.count, 4, "\(theme.id) light swatches")
            XCTAssertEqual(theme.swatches.dark.count, 4, "\(theme.id) dark swatches")
            for hex in theme.swatches.light + theme.swatches.dark {
                XCTAssertNotNil(SidebarRGB.parse(hex), "\(theme.id) invalid swatch \(hex)")
            }
            for isDark in [false, true] {
                let variant = theme.variant(isDark: isDark)
                for role in ThemeRole.allCases {
                    let raw = variant.rawColor(for: role)
                    XCTAssertNotNil(
                        SidebarRGB.parse(raw),
                        "\(theme.id) \(isDark ? "dark" : "light") role \(role) unparseable: \(raw)"
                    )
                }
            }
        }
    }

    func testSidebarRGBParsesHexAndRgba() {
        let shortHex = SidebarRGB.parse("#f90")
        XCTAssertNotNil(shortHex)
        XCTAssertEqual(shortHex?.red ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(shortHex?.green ?? -1, 0x99 / 255.0, accuracy: 0.001)
        XCTAssertEqual(shortHex?.blue ?? -1, 0.0, accuracy: 0.001)

        let hex6 = SidebarRGB.parse("#181c2f")
        XCTAssertNotNil(hex6)
        XCTAssertEqual(hex6?.red ?? -1, 0x18 / 255.0, accuracy: 0.001)
        XCTAssertEqual(hex6?.green ?? -1, 0x1c / 255.0, accuracy: 0.001)
        XCTAssertEqual(hex6?.blue ?? -1, 0x2f / 255.0, accuracy: 0.001)
        XCTAssertEqual(hex6?.alpha ?? -1, 1.0, accuracy: 0.001)

        let hex8 = SidebarRGB.parse("#2b3a6780")
        XCTAssertNotNil(hex8)
        XCTAssertEqual(hex8?.alpha ?? -1, 0x80 / 255.0, accuracy: 0.001)

        let rgba = SidebarRGB.parse("rgba(243, 239, 230, 0.75)")
        XCTAssertNotNil(rgba)
        XCTAssertEqual(rgba?.red ?? -1, 243.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(rgba?.green ?? -1, 239.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(rgba?.blue ?? -1, 230.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(rgba?.alpha ?? -1, 0.75, accuracy: 0.001)

        XCTAssertNil(SidebarRGB.parse("not-a-color"))
        XCTAssertNil(SidebarRGB.parse("#12345"))
    }

    func testNormalizedAndSettingDecodingFallbackCleanly() throws {
        let themes = try ThemeTestSupport.loadCatalog()

        let unknown = AppThemeSetting(theme: "not-a-theme", appearance: .dark)
        XCTAssertEqual(
            AppTheme.normalized(unknown, catalog: themes),
            AppThemeSetting(theme: "ganymede", appearance: .dark)
        )

        let valid = AppThemeSetting(theme: "nord", appearance: .light)
        XCTAssertEqual(AppTheme.normalized(valid, catalog: themes), valid)

        let badAppearance = try JSONDecoder().decode(
            AppThemeSetting.self,
            from: Data(#"{"theme":"tahoe","appearance":"sepia"}"#.utf8)
        )
        XCTAssertEqual(badAppearance, AppThemeSetting(theme: "tahoe", appearance: .system))

        let empty = try JSONDecoder().decode(AppThemeSetting.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, AppThemeSetting(theme: "ganymede", appearance: .system))
    }

    func testPageJSONEscapesHTMLAndRoundTrips() throws {
        let setting = AppThemeSetting(theme: "solarized", appearance: .dark)
        let json = AppTheme.json(setting)
        let data = try XCTUnwrap(json.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode(AppThemeSetting.self, from: data), setting)

        let tricky = AppThemeSetting(theme: "</script>&>", appearance: .light)
        let escaped = AppTheme.json(tricky)
        XCTAssertFalse(escaped.contains("<"))
        XCTAssertFalse(escaped.contains(">"))
        XCTAssertFalse(escaped.contains("&"))
        XCTAssertTrue(escaped.contains(#"\u003c"#))
        XCTAssertTrue(escaped.contains(#"\u003e"#))
        XCTAssertTrue(escaped.contains(#"\u0026"#))

        let pageScript = AppTheme.pageScript(for: setting)
        XCTAssertTrue(pageScript.source.contains("window.ganymedeTheme ="))
        let update = AppTheme.updateScript(for: setting)
        XCTAssertTrue(update.contains("window.ganymedeTheme ="))
        XCTAssertTrue(update.contains("window.ganymedeSetTheme?.("))
    }

    @MainActor
    func testThemeStorePersistsAndNormalizes() throws {
        let themes = try ThemeTestSupport.loadCatalog()
        let suite = "AppThemeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ThemeStore(defaults: defaults, catalog: themes, updatesGlobalSnapshot: false)
        XCTAssertEqual(store.setting, AppThemeSetting(theme: "ganymede", appearance: .system))
        XCTAssertEqual(store.currentTheme.id, "ganymede")

        store.setting = AppThemeSetting(theme: "nord", appearance: .dark)
        XCTAssertEqual(store.setting, AppThemeSetting(theme: "nord", appearance: .dark))
        XCTAssertEqual(store.currentTheme.id, "nord")

        let reloaded = ThemeStore(defaults: defaults, catalog: themes, updatesGlobalSnapshot: false)
        XCTAssertEqual(reloaded.setting, AppThemeSetting(theme: "nord", appearance: .dark))
        XCTAssertEqual(reloaded.currentTheme.id, "nord")

        reloaded.setting.theme = "nonexistent"
        XCTAssertEqual(reloaded.setting.theme, "ganymede")
        XCTAssertEqual(reloaded.currentTheme.id, "ganymede")
    }

    @MainActor
    private func renderCenterSRGB<V: View>(_ view: V) throws -> SidebarRGB {
        let renderer = ImageRenderer(content: view.frame(width: 8, height: 8))
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.cgImage, "ImageRenderer should produce a CGImage")
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.draw(cgImage, in: CGRect(x: -4, y: -4, width: 8, height: 8))
        return SidebarRGB(
            red: Double(pixel[0]) / 255.0,
            green: Double(pixel[1]) / 255.0,
            blue: Double(pixel[2]) / 255.0,
            alpha: Double(pixel[3]) / 255.0
        )
    }

    /// Regression test (#856): on macOS, `.appTheme()` must inject `appTheme`
    /// without applying an ancestor `.tint(...)` (which turns every standard
    /// bordered `Button` and pop-up `Picker` bezel/label into low-contrast
    /// tinted text), while iOS/iPadOS keeps dynamic root `.tint(...)`.
    @MainActor
    func testAppThemeRootTintPolicyAndEnvironmentInjection() throws {
        let themes = try ThemeTestSupport.loadCatalog()
        let ganymede = try XCTUnwrap(themes.first { $0.id == "ganymede" })
        let nord = try XCTUnwrap(themes.first { $0.id == "nord" })
        let suite = "AppThemeTests.RootTint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ThemeStore(defaults: defaults, catalog: themes, updatesGlobalSnapshot: false)

        // Verify `.appTheme(store:)` injects the active `CatalogTheme` into the
        // SwiftUI environment on both platforms. (`ImageRenderer` has no host
        // window to honor `.preferredColorScheme`, so pass `.colorScheme` directly.)
        store.setting = AppThemeSetting(theme: "ganymede", appearance: .dark)
        let ganymedeFill = try renderCenterSRGB(
            Rectangle()
                .fill(ThemeColor(.accentFill))
                .appTheme(store: store)
                .environment(\.colorScheme, .dark)
        )
        let expectedGanymedeFill = ganymede.rgb(.accentFill, isDark: true)
        XCTAssertEqual(ganymedeFill.red, expectedGanymedeFill.red, accuracy: 0.03)
        XCTAssertEqual(ganymedeFill.green, expectedGanymedeFill.green, accuracy: 0.03)
        XCTAssertEqual(ganymedeFill.blue, expectedGanymedeFill.blue, accuracy: 0.03)

        store.setting = AppThemeSetting(theme: "nord", appearance: .dark)
        let nordFill = try renderCenterSRGB(
            Rectangle()
                .fill(ThemeColor(.accentFill))
                .appTheme(store: store)
                .environment(\.colorScheme, .dark)
        )
        let expectedNordFill = nord.rgb(.accentFill, isDark: true)
        XCTAssertEqual(nordFill.red, expectedNordFill.red, accuracy: 0.03)
        XCTAssertEqual(nordFill.green, expectedNordFill.green, accuracy: 0.03)
        XCTAssertEqual(nordFill.blue, expectedNordFill.blue, accuracy: 0.03)

        // Verify the platform root `.tint(...)` policy via `Rectangle().fill(.tint)`.
        let baselineTint = try renderCenterSRGB(
            Rectangle().fill(.tint).environment(\.colorScheme, .dark)
        )
        let explicitGanymedeTint = try renderCenterSRGB(
            Rectangle()
                .fill(.tint)
                .tint(ganymede.color(.accentColor, for: .dark))
                .environment(\.colorScheme, .dark)
        )
        let explicitNordTint = try renderCenterSRGB(
            Rectangle()
                .fill(.tint)
                .tint(nord.color(.accentColor, for: .dark))
                .environment(\.colorScheme, .dark)
        )
        XCTAssertGreaterThan(
            abs(explicitGanymedeTint.red - explicitNordTint.red)
                + abs(explicitGanymedeTint.blue - explicitNordTint.blue),
            0.3,
            "Sanity check: explicit `.tint(...)` must visibly change `.fill(.tint)`"
        )

        store.setting = AppThemeSetting(theme: "ganymede", appearance: .dark)
        let appThemeGanymedeTint = try renderCenterSRGB(
            Rectangle()
                .fill(.tint)
                .appTheme(store: store)
                .environment(\.colorScheme, .dark)
        )
        store.setting = AppThemeSetting(theme: "nord", appearance: .dark)
        let appThemeNordTint = try renderCenterSRGB(
            Rectangle()
                .fill(.tint)
                .appTheme(store: store)
                .environment(\.colorScheme, .dark)
        )

        #if os(macOS)
        // On macOS, `.appTheme()` must not set a root `.tint(...)`, leaving
        // `.fill(.tint)` at the untinted baseline regardless of active theme.
        XCTAssertEqual(appThemeGanymedeTint.red, baselineTint.red, accuracy: 0.02)
        XCTAssertEqual(appThemeGanymedeTint.green, baselineTint.green, accuracy: 0.02)
        XCTAssertEqual(appThemeGanymedeTint.blue, baselineTint.blue, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.red, baselineTint.red, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.green, baselineTint.green, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.blue, baselineTint.blue, accuracy: 0.02)
        #else
        // On iOS/iPadOS, `.appTheme()` continues to apply each theme's accent tint.
        XCTAssertEqual(appThemeGanymedeTint.red, explicitGanymedeTint.red, accuracy: 0.02)
        XCTAssertEqual(appThemeGanymedeTint.green, explicitGanymedeTint.green, accuracy: 0.02)
        XCTAssertEqual(appThemeGanymedeTint.blue, explicitGanymedeTint.blue, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.red, explicitNordTint.red, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.green, explicitNordTint.green, accuracy: 0.02)
        XCTAssertEqual(appThemeNordTint.blue, explicitNordTint.blue, accuracy: 0.02)
        #endif
    }

    #if os(macOS)
    private struct AssetColorSet: Decodable {
        struct Entry: Decodable {
            struct Appearance: Decodable {
                let appearance: String
                let value: String
            }
            struct ColorValue: Decodable {
                struct Components: Decodable {
                    let red: String
                    let green: String
                    let blue: String
                    let alpha: String
                }
                let components: Components
            }
            let appearances: [Appearance]?
            let color: ColorValue
        }
        let colors: [Entry]
    }

    private func decodeColorSet(_ url: URL) throws -> (light: SidebarRGB, dark: SidebarRGB) {
        let decoded = try JSONDecoder().decode(AssetColorSet.self, from: Data(contentsOf: url))
        func rgb(_ entry: AssetColorSet.Entry) throws -> SidebarRGB {
            SidebarRGB(
                red: try XCTUnwrap(Double(entry.color.components.red)),
                green: try XCTUnwrap(Double(entry.color.components.green)),
                blue: try XCTUnwrap(Double(entry.color.components.blue)),
                alpha: try XCTUnwrap(Double(entry.color.components.alpha))
            )
        }
        let light = try XCTUnwrap(decoded.colors.first { $0.appearances == nil })
        let dark = try XCTUnwrap(decoded.colors.first {
            $0.appearances?.contains { $0.value == "dark" } == true
        })
        return (try rgb(light), try rgb(dark))
    }

    func testAssetsCatalogMatchesGanymedeTheme() throws {
        let themes = try ThemeTestSupport.loadCatalog()
        let ganymede = try XCTUnwrap(themes.first { $0.id == "ganymede" })
        let appleRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple

        let sharedPairs: [(String, ThemeRole)] = [
            ("AccentColor", .accentColor),
            ("AccentFill", .accentFill),
            ("OnAccent", .onAccent),
            ("Ready", .ready),
            ("SidebarTint", .sidebarTint),
            ("TitleText", .titleText),
            ("WindowBackground", .windowBackground),
        ]

        let catalogs: [(String, [(String, ThemeRole)])] = [
            ("Resources/macOS/Assets.xcassets", sharedPairs + [("StatusBarText", .statusBarText)]),
            ("Resources/iOS/Assets.xcassets", sharedPairs),
        ]

        for (relativePath, entries) in catalogs {
            let dir = appleRoot.appendingPathComponent(relativePath)
            for (name, role) in entries {
                let asset = try decodeColorSet(
                    dir.appendingPathComponent("\(name).colorset/Contents.json")
                )
                let expectedLight = ganymede.rgb(role, isDark: false)
                let expectedDark = ganymede.rgb(role, isDark: true)

                XCTAssertEqual(asset.light.red, expectedLight.red, accuracy: 0.002, "\(relativePath)/\(name) light R")
                XCTAssertEqual(asset.light.green, expectedLight.green, accuracy: 0.002, "\(relativePath)/\(name) light G")
                XCTAssertEqual(asset.light.blue, expectedLight.blue, accuracy: 0.002, "\(relativePath)/\(name) light B")
                XCTAssertEqual(asset.light.alpha, expectedLight.alpha, accuracy: 0.002, "\(relativePath)/\(name) light A")

                XCTAssertEqual(asset.dark.red, expectedDark.red, accuracy: 0.002, "\(relativePath)/\(name) dark R")
                XCTAssertEqual(asset.dark.green, expectedDark.green, accuracy: 0.002, "\(relativePath)/\(name) dark G")
                XCTAssertEqual(asset.dark.blue, expectedDark.blue, accuracy: 0.002, "\(relativePath)/\(name) dark B")
                XCTAssertEqual(asset.dark.alpha, expectedDark.alpha, accuracy: 0.002, "\(relativePath)/\(name) dark A")
            }
        }
    }

    @MainActor
    func testNotebookSurfaceTrackerDedupesAndUpdatesOnThemeSwitch() throws {
        let themes = try ThemeTestSupport.loadCatalog()
        let ganymede = try XCTUnwrap(themes.first { $0.id == "ganymede" })
        let nord = try XCTUnwrap(themes.first { $0.id == "nord" })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let tracker = NotebookSurfaceTracker()

        XCTAssertTrue(tracker.apply(to: window, usesPageSurface: true, theme: ganymede))
        XCTAssertEqual(tracker.appliedKey(for: window), "ganymede")
        // Same window, mode, and theme must not re-assign backgroundColor.
        XCTAssertFalse(tracker.apply(to: window, usesPageSurface: true, theme: ganymede))

        // Switching themes must update window.backgroundColor once.
        XCTAssertTrue(tracker.apply(to: window, usesPageSurface: true, theme: nord))
        XCTAssertEqual(tracker.appliedKey(for: window), "nord")
        XCTAssertFalse(tracker.apply(to: window, usesPageSurface: true, theme: nord))

        // Leaving page surface resets to system windowBackgroundColor.
        XCTAssertTrue(tracker.apply(to: window, usesPageSurface: false, theme: nord))
        XCTAssertEqual(tracker.appliedKey(for: window), "system")
        XCTAssertFalse(tracker.apply(to: window, usesPageSurface: false, theme: ganymede))
    }

    @MainActor
    func testSidebarGlassTintUpdatesWhenThemeChanges() throws {
        let themes = try ThemeTestSupport.loadCatalog()
        let nord = try XCTUnwrap(themes.first { $0.id == "nord" })

        let glass = NSGlassEffectView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        let content = NSView(frame: glass.bounds)
        let host = SidebarGlassTint.TintHostView()
        glass.contentView = content
        glass.appearance = NSAppearance(named: .darkAqua)
        content.addSubview(host)

        host.applyTintIfNeeded(theme: nord)
        let expectedDark = SidebarPalette.tint(isDark: true, theme: nord)
        let actualDark = try XCTUnwrap(glass.tintColor?.usingColorSpace(.sRGB))
        XCTAssertEqual(actualDark.redComponent, expectedDark.red, accuracy: 0.002)
        XCTAssertEqual(actualDark.greenComponent, expectedDark.green, accuracy: 0.002)
        XCTAssertEqual(actualDark.blueComponent, expectedDark.blue, accuracy: 0.002)
        XCTAssertEqual(actualDark.alphaComponent, expectedDark.alpha, accuracy: 0.002)

        glass.appearance = NSAppearance(named: .aqua)
        host.viewDidChangeEffectiveAppearance()
        let expectedLight = SidebarPalette.tint(isDark: false, theme: nord)
        let actualLight = try XCTUnwrap(glass.tintColor?.usingColorSpace(.sRGB))
        XCTAssertEqual(actualLight.redComponent, expectedLight.red, accuracy: 0.002)
        XCTAssertEqual(actualLight.greenComponent, expectedLight.green, accuracy: 0.002)
        XCTAssertEqual(actualLight.blueComponent, expectedLight.blue, accuracy: 0.002)
        XCTAssertEqual(actualLight.alphaComponent, expectedLight.alpha, accuracy: 0.002)
    }

    @MainActor
    func testAppearanceOverrideResetsToSystemWithoutPinningWindowAppearance() throws {
        XCTAssertNil(AppAppearance.system.nsAppearance)
        XCTAssertEqual(AppAppearance.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(AppAppearance.dark.nsAppearance?.name, .darkAqua)

        let themes = try ThemeTestSupport.loadCatalog()
        let suite = "AppThemeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let app = NSApplication.shared
        let previousAppAppearance = app.appearance
        let previousSnapshot = AppTheme.currentThemeSnapshot
        defer {
            defaults.removePersistentDomain(forName: suite)
            app.appearance = previousAppAppearance
            AppTheme.setThemeSnapshot(previousSnapshot)
        }

        let store = ThemeStore(defaults: defaults, catalog: themes, updatesGlobalSnapshot: true)
        app.appearance = nil

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: Text("Settings").appTheme(store: store))
        hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let systemEffectiveName = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        XCTAssertNil(app.appearance)
        XCTAssertNil(window.appearance)

        // System -> Light updates NSApp.appearance without pinning window.appearance.
        store.setting.appearance = .light
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(app.appearance?.name, .aqua)
        XCTAssertNil(window.appearance)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), .aqua)

        // Light -> System clears NSApp.appearance so the window returns to the system appearance.
        store.setting.appearance = .system
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(app.appearance)
        XCTAssertNil(window.appearance)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), systemEffectiveName)

        // System -> Dark -> System behaves identically.
        store.setting.appearance = .dark
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(app.appearance?.name, .darkAqua)
        XCTAssertNil(window.appearance)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), .darkAqua)

        store.setting.appearance = .system
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(app.appearance)
        XCTAssertNil(window.appearance)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]), systemEffectiveName)
    }
    #else
    @MainActor
    func testAppearanceOverrideResetsWindowAndChildHostingControllerToSystem() throws {
        XCTAssertEqual(AppAppearance.system.uiUserInterfaceStyle, .unspecified)
        XCTAssertEqual(AppAppearance.light.uiUserInterfaceStyle, .light)
        XCTAssertEqual(AppAppearance.dark.uiUserInterfaceStyle, .dark)

        let themes = try ThemeTestSupport.loadCatalog()
        let suite = "AppThemeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ThemeStore(defaults: defaults, catalog: themes, updatesGlobalSnapshot: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 768, height: 1024))
        // GanymedeTests-iOS is a hostless test bundle with no UIApplication or
        // UIWindowScene, so UIViewController.present(_:animated:) leaves the
        // presented view detached (`view.window == nil`). Host both the main
        // `.appTheme(store:)` controller and a second Settings hosting
        // controller in a common container under the live UIWindow to verify
        // trait propagation across System -> Light -> System and System ->
        // Dark -> System; live `.sheet` presentation on iPad/iPhone is covered
        // by the by-hand verification item on #273.
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        window.layoutIfNeeded()

        let hosting = UIHostingController(rootView: Text("Main").appTheme(store: store))
        let child = UIHostingController(rootView: Text("Settings"))
        for controller in [hosting, child] {
            container.addChild(controller)
            controller.view.frame = container.view.bounds
            container.view.addSubview(controller.view)
            controller.didMove(toParent: container)
        }
        defer {
            for controller in [child, hosting] {
                controller.willMove(toParent: nil)
                controller.view.removeFromSuperview()
                controller.removeFromParent()
            }
            window.isHidden = true
            window.rootViewController = nil
        }

        window.updateTraitsIfNeeded()
        container.updateTraitsIfNeeded()
        hosting.updateTraitsIfNeeded()
        child.updateTraitsIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(hosting.view.window === window)
        XCTAssertTrue(child.view.window === window)
        let systemStyle = window.traitCollection.userInterfaceStyle
        XCTAssertEqual(hosting.traitCollection.userInterfaceStyle, systemStyle)
        XCTAssertEqual(child.traitCollection.userInterfaceStyle, systemStyle)

        func applyAndVerify(
            _ appearance: AppAppearance,
            expectedOverride: UIUserInterfaceStyle,
            expectedTrait: UIUserInterfaceStyle
        ) {
            store.setting.appearance = appearance
            store.applyAppearance(to: [window])
            window.updateTraitsIfNeeded()
            container.updateTraitsIfNeeded()
            hosting.updateTraitsIfNeeded()
            child.updateTraitsIfNeeded()
            window.layoutIfNeeded()
            hosting.view.layoutIfNeeded()
            child.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.updateTraitsIfNeeded()
            container.updateTraitsIfNeeded()
            hosting.updateTraitsIfNeeded()
            child.updateTraitsIfNeeded()
            XCTAssertEqual(window.overrideUserInterfaceStyle, expectedOverride)
            XCTAssertEqual(hosting.overrideUserInterfaceStyle, .unspecified)
            XCTAssertEqual(child.overrideUserInterfaceStyle, .unspecified)
            XCTAssertEqual(window.traitCollection.userInterfaceStyle, expectedTrait)
            XCTAssertEqual(hosting.traitCollection.userInterfaceStyle, expectedTrait)
            XCTAssertEqual(child.traitCollection.userInterfaceStyle, expectedTrait)
        }

        // System -> Light -> System
        applyAndVerify(.light, expectedOverride: .light, expectedTrait: .light)
        applyAndVerify(.system, expectedOverride: .unspecified, expectedTrait: systemStyle)

        // System -> Dark -> System (covers the opposite polarity on a Light simulator)
        applyAndVerify(.dark, expectedOverride: .dark, expectedTrait: .dark)
        applyAndVerify(.system, expectedOverride: .unspecified, expectedTrait: systemStyle)
    }
    #endif
}
