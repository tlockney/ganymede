import XCTest

final class UITestHarnessTests: XCTestCase {
    func testParseReturnsNilWithoutUITestingFlag() {
        XCTAssertNil(UITestHarness.parse(arguments: ["/Applications/Ganymede.app", "--uitest-root", "/tmp/x"]))
    }

    func testParseFlagsAndDefaults() {
        let tmp = URL(fileURLWithPath: "/tmp/uitest-base", isDirectory: true)
        let config = UITestHarness.parse(
            arguments: [
                "/Applications/Ganymede.app",
                "-UITesting",
                "--uitest-root", "/tmp/nb-root",
                "--uitest-remote", "http://127.0.0.1:41234",
                "--uitest-token", "secret-tok",
                "--uitest-remote-name", "Lab Mac",
                "--uitest-remote-allow-device",
                "--uitest-appearance", "dark",
                "--uitest-open", "fremont/bridge.ipynb",
                "--uitest-window-size", "1280x820",
                "--uitest-keep-state",
                "--uitest-examples",
                "--uitest-max-live-webviews", "1",
                "--uitest-mute-this-device", "Lab",
            ],
            temporaryDirectory: tmp,
            processIdentifier: 42
        )

        let parsed = try? XCTUnwrap(config)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.root, URL(fileURLWithPath: "/tmp/nb-root", isDirectory: true).standardizedFileURL)
        XCTAssertEqual(parsed?.remoteURL, "http://127.0.0.1:41234")
        XCTAssertEqual(parsed?.remoteToken, "secret-tok")
        XCTAssertEqual(parsed?.remoteName, "Lab Mac")
        XCTAssertEqual(parsed?.remoteAllowDevice, true)
        XCTAssertEqual(parsed?.appearance, .dark)
        XCTAssertEqual(parsed?.openPath, "fremont/bridge.ipynb")
        XCTAssertEqual(parsed?.windowSize, CGSize(width: 1280, height: 820))
        XCTAssertEqual(parsed?.keepState, true)
        XCTAssertEqual(parsed?.includeExamples, true)
        XCTAssertEqual(parsed?.maxLiveWebViews, 1)
        XCTAssertEqual(parsed?.muteThisDevice, "Lab")
        XCTAssertTrue(parsed?.suiteName.hasPrefix("com.ganymede-server.Ganymede.uitesting.") ?? false)
        XCTAssertTrue(parsed?.stateDirectory.path.hasPrefix(tmp.path) ?? false)
    }

    func testParseFallsBackToProcessRootAndIgnoresMalformedAppearance() {
        let tmp = URL(fileURLWithPath: "/tmp/uitest-fallback", isDirectory: true)
        let config = UITestHarness.parse(
            arguments: [
                "Ganymede",
                "-UITesting",
                "--uitest-appearance", "sepia",
                "--uitest-window-size", "bad",
            ],
            temporaryDirectory: tmp,
            processIdentifier: 9001
        )

        XCTAssertEqual(config?.root, tmp.appendingPathComponent("ganymede-uitest-9001", isDirectory: true).standardizedFileURL)
        XCTAssertEqual(config?.remoteName, "Test Machine")
        XCTAssertEqual(config?.remoteAllowDevice, false)
        XCTAssertNil(config?.appearance)
        XCTAssertNil(config?.windowSize)
        XCTAssertEqual(config?.keepState, false)
        XCTAssertEqual(config?.includeExamples, false)
        XCTAssertNil(config?.maxLiveWebViews)
        XCTAssertNil(config?.muteThisDevice)
        XCTAssertEqual(config?.userMenuKeys, [:])
        XCTAssertEqual(config?.withholdsFocusedMenuValues, false)
    }

    /// `--uitest-no-focused-menu-values` withholds the iPad's focused menu
    /// values (page, Zen toggles, tab commands), as after a first launch
    /// (#1348, #1456).
    func testParseWithholdsFocusedMenuValues() {
        let config = UITestHarness.parse(arguments: ["-UITesting", "--uitest-no-focused-menu-values"])
        XCTAssertEqual(config?.withholdsFocusedMenuValues, true)
    }

    /// `--uitest-menu-keys` seeds the keys of the app's commands (#1169).
    func testParseMenuKeys() {
        let config = UITestHarness.parse(
            arguments: ["-UITesting", "--uitest-menu-keys", #"{"toggle-zen":"Accel Alt Y"}"#])
        XCTAssertEqual(config?.userMenuKeys, ["toggle-zen": "Accel Alt Y"])
        // Unreadable is no keys.
        XCTAssertEqual(
            UITestHarness.parse(arguments: ["-UITesting", "--uitest-menu-keys", "nope"])?.userMenuKeys, [:])
    }

    #if DEBUG
    /// The seed lands in the page's storage in the shape `load()` reads in
    /// `src/lib/shortcuts.ts`; `shortcuts.test.ts` reads the same literal.
    func testMenuKeysScriptSource() throws {
        let source = try XCTUnwrap(UITestHarness.menuKeysScriptSource(["toggle-zen": "Accel Alt Y"]))
        XCTAssertTrue(source.contains(#""ganymede-ui:shortcuts""#))
        XCTAssertTrue(source.contains(#"{"app:toggle-zen":[["Accel Alt Y"]]}"#))
        XCTAssertNil(UITestHarness.menuKeysScriptSource([:]))
    }

    /// The iPad menu's Keyboard Shortcuts key lives under the page's palette
    /// row (#1345), not an `app:` row, which the page ignores for it.
    func testMenuKeysScriptSourceSeedsTheKeyboardShortcutsRow() throws {
        let source = try XCTUnwrap(
            UITestHarness.menuKeysScriptSource(["menu:keyboard-shortcuts": "Accel Alt K"]))
        XCTAssertTrue(source.contains(#"{"palette:show-shortcuts":[["Accel Alt K"]]}"#))
        XCTAssertFalse(source.contains("app:menu:keyboard-shortcuts"))
    }

    func testFileSecretStoreRoundTripAndDelete() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-secrets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FileSecretStore(fileURL: dir.appendingPathComponent("secrets.json"))
        XCTAssertNil(store.get("remote.abc"))

        try store.set("remote.abc", "tok-123")
        XCTAssertEqual(store.get("remote.abc"), "tok-123")

        try store.set("remote.abc", "")
        XCTAssertNil(store.get("remote.abc"))
    }
    #endif

    #if DEBUG && os(macOS)
    func testClearMacWindowStateRemovesTransientSplitAndWindowKeys() {
        let suite = "com.ganymede-server.Ganymede.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Expected isolated suite defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["0, 0, 240, 600, YES"], forKey: "NSSplitView Subview Frames workspace-AppWindow-1, SidebarNavigationSplitView")
        defaults.set(240, forKey: "NSSplitView.Collapsed.0.Width")
        defaults.set("12 31 1000 677 0 0 1024 768 ", forKey: "NSWindow Frame workspace-AppWindow-1")
        defaults.set("restored", forKey: "NSWindow.AutosavedFrame")
        defaults.set("autosaved", forKey: "NSWindowAutosaveFrame")
        defaults.set(false, forKey: "NSWindowRestorableState")
        defaults.set(true, forKey: "NSWindowTabbingEnabled")
        defaults.set(true, forKey: "SwiftUI.SidebarSplitView.collapsed")
        defaults.set(true, forKey: "NSQuitAlwaysKeepsWindows")
        defaults.set(true, forKey: "ApplePersistenceIgnoreState")
        defaults.set("keep-me", forKey: "custom.preference")

        UITestHarness.clearMacWindowState(standard: defaults, domainName: suite)

        let remaining = defaults.persistentDomain(forName: suite) ?? [:]
        XCTAssertNil(remaining["NSSplitView Subview Frames workspace-AppWindow-1, SidebarNavigationSplitView"])
        XCTAssertNil(remaining["NSSplitView.Collapsed.0.Width"])
        XCTAssertNil(remaining["NSWindow Frame workspace-AppWindow-1"])
        XCTAssertNil(remaining["NSWindow.AutosavedFrame"])
        XCTAssertNil(remaining["NSWindowAutosaveFrame"])
        XCTAssertNil(remaining["NSWindowRestorableState"])
        XCTAssertNil(remaining["SwiftUI.SidebarSplitView.collapsed"])
        XCTAssertNil(remaining["NSQuitAlwaysKeepsWindows"])
        XCTAssertNil(remaining["ApplePersistenceIgnoreState"])
        XCTAssertEqual(remaining["NSWindowTabbingEnabled"] as? Bool, true)
        XCTAssertEqual(remaining["custom.preference"] as? String, "keep-me")
    }

    func testPrepareDoesNotPersistApplePersistenceIgnoreState() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-prepare-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let standardSuite = "com.ganymede-server.Ganymede.tests.standard.\(UUID().uuidString)"
        guard let standard = UserDefaults(suiteName: standardSuite) else {
            return XCTFail("Expected isolated standard suite defaults")
        }
        defer { standard.removePersistentDomain(forName: standardSuite) }

        standard.set(true, forKey: "NSWindowTabbingEnabled")
        standard.set(true, forKey: "ApplePersistenceIgnoreState")

        let root = tempDir.appendingPathComponent("nb-root", isDirectory: true)
        let freshConfig = try XCTUnwrap(UITestHarness.parse(
            arguments: ["Ganymede", "-UITesting", "--uitest-root", root.path],
            temporaryDirectory: tempDir
        ))
        guard let testDefaults = UserDefaults(suiteName: freshConfig.suiteName) else {
            return XCTFail("Expected isolated test suite defaults")
        }
        defer { testDefaults.removePersistentDomain(forName: freshConfig.suiteName) }

        let secrets = FileSecretStore(fileURL: freshConfig.secretsFile)
        UITestHarness.prepare(
            config: freshConfig,
            defaults: testDefaults,
            secrets: secrets,
            standard: standard,
            standardDomainName: standardSuite
        )

        let afterFresh = standard.persistentDomain(forName: standardSuite) ?? [:]
        XCTAssertNil(afterFresh["ApplePersistenceIgnoreState"])
        XCTAssertNil(afterFresh["NSQuitAlwaysKeepsWindows"])
        XCTAssertEqual(afterFresh["NSWindowTabbingEnabled"] as? Bool, true)
        XCTAssertNil(testDefaults.persistentDomain(forName: freshConfig.suiteName)?["ApplePersistenceIgnoreState"])

        let keepStateConfig = try XCTUnwrap(UITestHarness.parse(
            arguments: ["Ganymede", "-UITesting", "--uitest-root", root.path, "--uitest-keep-state"],
            temporaryDirectory: tempDir
        ))
        UITestHarness.prepare(
            config: keepStateConfig,
            defaults: testDefaults,
            secrets: secrets,
            standard: standard,
            standardDomainName: standardSuite
        )

        let afterKeepState = standard.persistentDomain(forName: standardSuite) ?? [:]
        XCTAssertNil(afterKeepState["ApplePersistenceIgnoreState"])
        XCTAssertNil(afterKeepState["NSQuitAlwaysKeepsWindows"])
        XCTAssertEqual(afterKeepState["NSWindowTabbingEnabled"] as? Bool, true)
        XCTAssertNil(testDefaults.persistentDomain(forName: keepStateConfig.suiteName)?["ApplePersistenceIgnoreState"])
    }
    #endif
}
