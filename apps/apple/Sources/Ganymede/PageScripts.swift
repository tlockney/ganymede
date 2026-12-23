import Foundation
import WebKit

/// Installs the pre-load `WKUserScript`s shared by every notebook web view
/// (`WebViewCoordinator.installPageScripts`), kept independent of `AppModel`
/// and `CrashReports` so unit tests can verify script installation in a real
/// `WKWebView` (#292).
enum PageScripts {
    @MainActor
    static func install(
        on view: WKWebView,
        loaded: URL?,
        place: Place,
        settings: PlaceSettings,
        extraScripts: [WKUserScript] = [],
        localRoot: String? = nil,
        pyodideDefaults: UserDefaults = UITestHarness.defaults
    ) {
        let scripts = view.configuration.userContentController
        scripts.removeAllUserScripts()
        for script in extraScripts {
            scripts.addUserScript(script)
        }
        // The UI theme and appearance (#856), before the page loads.
        scripts.addUserScript(ThemeStore.shared.pageScript)
        // The code font (#354), before the page loads.
        scripts.addUserScript(CodeFont.pageScript)
        // Whether in-app Pyodide may fetch unbundled packages (#292, #294).
        scripts.addUserScript(PyodideSettings.pageScript(defaults: pyodideDefaults))
        #if DEBUG
        // UI tests: the seeded menu keys go where a person's live, the page's
        // storage, since the page's first sync resets what it has none for (#1169).
        if let script = UITestHarness.menuKeysPageScript() {
            scripts.addUserScript(script)
        }
        #endif
        // The person's name for the notebook rooms (#606): a machine's
        // window only when its remote's setting says so (#842).
        if let script = PersonName.pageScript(for: loaded, place: place, settings: settings) {
            scripts.addUserScript(script)
        }
        if let script = localRootScript(localRoot, place: place) {
            scripts.addUserScript(script)
        }
    }

    /// `window.ganymedeLocalRoot`: this Mac's own server's `root_dir`, for its
    /// window alone, so a notebook's stored state has one key through either
    /// server (#1226). Never another place's, whose paths are not under it.
    private static func localRootScript(_ root: String?, place: Place) -> WKUserScript? {
        guard place.isThisMac, let root,
              let data = try? JSONEncoder().encode(root),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return WKUserScript(
            source: "window.ganymedeLocalRoot = \(json);",
            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
