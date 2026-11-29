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
    }

    #if DEBUG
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
}
