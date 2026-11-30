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
        // The person's name for the notebook rooms (#606): a machine's
        // window only when its remote's setting says so (#842).
        if let script = PersonName.pageScript(for: loaded, place: place, settings: settings) {
            scripts.addUserScript(script)
        }
    }
}
