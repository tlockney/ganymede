import Foundation
import WebKit
import XCTest

final class PyodideSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PyodideSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testAllowPackageInstallsDefaultsToTrueAndPersistsChanges() {
        XCTAssertTrue(PyodideSettings.allowPackageInstalls(defaults: defaults))

        PyodideSettings.setAllowPackageInstalls(false, defaults: defaults)
        XCTAssertFalse(PyodideSettings.allowPackageInstalls(defaults: defaults))

        PyodideSettings.setAllowPackageInstalls(true, defaults: defaults)
        XCTAssertTrue(PyodideSettings.allowPackageInstalls(defaults: defaults))
    }

    @MainActor
    func testPageScriptInjectsBooleanSettingBeforeLoad() {
        XCTAssertEqual(
            PyodideSettings.pageScriptSource(allowPackageInstalls: true),
            "window.ganymedePyodideInstallPackages = true;"
        )
        XCTAssertEqual(
            PyodideSettings.pageScriptSource(allowPackageInstalls: false),
            "window.ganymedePyodideInstallPackages = false;"
        )

        PyodideSettings.setAllowPackageInstalls(false, defaults: defaults)
        let script = PyodideSettings.pageScript(defaults: defaults)
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertEqual(script.source, "window.ganymedePyodideInstallPackages = false;")
    }

    @MainActor
    func testPageScriptsInstallsPyodideFlagOnWebViewAndObserverSyncsChanges() async throws {
        let store = try XCTUnwrap(defaults)
        PyodideSettings.setAllowPackageInstalls(false, defaults: store)

        let config = WKWebViewConfiguration()
        config.preferences.inactiveSchedulingPolicy = .none
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 200), configuration: config)
        let settings = PlaceSettings(sharesName: false, usesDevice: false)

        PageScripts.install(
            on: view,
            loaded: nil,
            place: .thisDevice,
            settings: settings,
            pyodideDefaults: store
        )

        let sources = view.configuration.userContentController.userScripts.map(\.source)
        XCTAssertTrue(
            sources.contains("window.ganymedePyodideInstallPackages = false;"),
            "PageScripts.install must register PyodideSettings.pageScript"
        )

        #if os(macOS)
        view.loadHTMLString("<!doctype html><title>py-flag</title><body>ok</body>", baseURL: nil)
        try await waitFor(view, "document.title === 'py-flag' && document.readyState === 'complete'")
        let initial = try await view.evaluateJavaScript("window.ganymedePyodideInstallPackages") as? Bool
        XCTAssertEqual(initial, false)
        #endif

        // Wire the same observer pattern as WebViewCoordinator.makeWebView and toggle the setting live.
        let observerFired = expectation(description: "pyodideSettingsChanged observer fired")
        let observer = observePyodideSettings { [weak view] in
            guard let view else { return }
            PageScripts.install(
                on: view,
                loaded: nil,
                place: .thisDevice,
                settings: settings,
                pyodideDefaults: store
            )
            #if os(macOS)
            view.evaluateJavaScript(PyodideSettings.updateScript(defaults: store), completionHandler: nil)
            #endif
            observerFired.fulfill()
        }
        defer { withExtendedLifetime(observer) {} }

        PyodideSettings.setAllowPackageInstalls(true, defaults: store)
        await fulfillment(of: [observerFired], timeout: 5.0)
        #if os(macOS)
        try await waitFor(view, "window.ganymedePyodideInstallPackages === true")
        #endif

        let updatedSources = view.configuration.userContentController.userScripts.map(\.source)
        XCTAssertTrue(updatedSources.contains("window.ganymedePyodideInstallPackages = true;"))
        XCTAssertFalse(updatedSources.contains("window.ganymedePyodideInstallPackages = false;"))
    }

    #if os(macOS)
    @MainActor
    private func waitFor(_ view: WKWebView, _ script: String, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? await view.evaluateJavaScript(script)) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("timed out waiting for \(script)")
    }
    #endif
}
