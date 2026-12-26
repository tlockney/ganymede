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
        move: NotebookMove? = nil,
        unheard: [UnheardFileMove],
        extraScripts: [WKUserScript] = [],
        localRoot: String?,
        pyodideDefaults: UserDefaults = UITestHarness.defaults
    ) {
        let scripts = view.configuration.userContentController
        scripts.removeAllUserScripts()
        for script in extraScripts {
            scripts.addUserScript(script)
        }
        // A restored notebook that moved (#1224), before the page loads.
        if let move {
            scripts.addUserScript(move.pageScript)
        }
        // Sidebar moves no page has confirmed (#1232), likewise.
        if !unheard.isEmpty {
            scripts.addUserScript(unheard.pageScript)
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

    /// The source of a script that sets `window.<name>` to `value`.
    static func globalSource(_ name: String, _ value: some Encodable) -> String {
        // JSON is a JavaScript literal, U+2028 included (ES2019).
        // Sorted, so the same value is always the same script.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(value)) ?? Data("null".utf8)
        return "window.\(name) = \(String(decoding: data, as: UTF8.self));"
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

/// A restored notebook that moved while the app was closed (#1224): the path
/// it had, the one the page opens and when its tab was restored. Handed to
/// the page as a global rather than in its URL, which a link in a notebook's
/// output can choose.
struct NotebookMove: Equatable {
    var from: String
    var to: String
    /// The page leaves alone what has come to `from` since.
    var at: Date

    var pageScriptSource: String {
        struct Global: Encodable {
            var from: String
            var to: String
            var at: Int64
        }
        let global = Global(from: from, to: to, at: Int64(at.timeIntervalSince1970 * 1000))
        return PageScripts.globalSource("ganymedeMoved", global)
    }

    @MainActor
    var pageScript: WKUserScript {
        WKUserScript(source: pageScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
