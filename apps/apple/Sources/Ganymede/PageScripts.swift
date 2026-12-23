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
    }
}

/// A restored notebook that moved while the app was closed (#1224): the path
/// it had and the one the page opens. Handed to the page as a global rather
/// than in its URL, which a link in a notebook's output can choose.
struct NotebookMove: Equatable {
    var from: String
    var to: String

    var pageScriptSource: String {
        // JSON is a JavaScript literal, U+2028 included (ES2019).
        let data = (try? JSONEncoder().encode(["from": from, "to": to])) ?? Data("null".utf8)
        return "window.ganymedeMoved = \(String(decoding: data, as: UTF8.self));"
    }

    @MainActor
    var pageScript: WKUserScript {
        WKUserScript(source: pageScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

/// Gives a `NotebookMove` to one load: its script is installed until that
/// load commits, so no reload or later page sees it. A load that fails before
/// committing and is tried again still has it.
struct NotebookMoveDelivery {
    /// The move the page hasn't been given yet.
    var pending: NotebookMove?
    private var navigation: AnyObject?

    /// The app's load, as it starts.
    mutating func started(_ navigation: AnyObject?) {
        self.navigation = navigation
    }

    /// True when `navigation` is that load, committing with a move: the move
    /// is then spent, and the scripts are installed again without it.
    mutating func committed(_ navigation: AnyObject?) -> Bool {
        guard pending != nil, let navigation, navigation === self.navigation else { return false }
        pending = nil
        self.navigation = nil
        return true
    }
}
