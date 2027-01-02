import SwiftUI
import WebKit
#if canImport(UIKit)
import UIKit
#endif

/// The keyboard shortcuts, listed and rebound in Settings (#332). The
/// page keeps them (`shortcuts.ts`, in its local storage), so this is the
/// page's own list, loaded alone (`view=shortcuts`) from the app's server:
/// the same origin as the notebook windows, whose pages take a change as
/// it is made. It loads with `chrome=native` too, though the page draws no
/// chrome there: the list leaves out the rows that are a browser's only
/// (#1166), as the apps' own sidebar and inspector have their own keys.
struct ShortcutsPane: View {
    let server: URL

    var body: some View {
        ShortcutsWebView(url: Self.url(server: server))
    }

    /// The server's page with `view=shortcuts` and `chrome=native` beside
    /// its own query.
    static func url(server: URL) -> URL {
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else { return server }
        parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "view" && $0.name != "chrome" }
            + [
                URLQueryItem(name: "view", value: "shortcuts"),
                URLQueryItem(name: "chrome", value: "native"),
            ]
        return parts.url ?? server
    }
}

/// Stays on the app's server: the list has no links. A server restart's
/// new URL loads the page again.
@MainActor
final class ShortcutsWebCoordinator: NSObject, WKNavigationDelegate {
    var url: URL?
    private weak var view: WKWebView?

    /// Answers the page's request for the app's commands (#1169): the ones
    /// whose keys Settings can change, with their keys now. They don't depend
    /// on a window's state, so the list is the same wherever Settings opens.
    func sendAppCommands() {
        #if os(macOS)
        let items = MenuCommands.settingsItems(userKeys: UserMenuKeyStore.shared.keys)
        #else
        let items = IPadMenuCommands.settingsItems(
            userKeys: UserMenuKeyStore.shared.keys, phone: UIDevice.current.userInterfaceIdiom == .phone)
        #endif
        view?.evaluateJavaScript(
            PageCommand.script("app-commands", arg: AppCommandList.json(items)), completionHandler: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let to = action.request.url
        let same = to?.scheme == url?.scheme && to?.host == url?.host && to?.port == url?.port
        decisionHandler(same ? .allow : .cancel)
    }

    func load(_ url: URL, in view: WKWebView) {
        guard url != self.url else { return }
        self.url = url
        view.load(URLRequest(url: url))
    }

    func makeView() -> WKWebView {
        // The page lists the app's own commands here too, and sends the keys
        // the person gives them (#1169). The iPhone has no menu of its own.
        let configuration = WKWebViewConfiguration()
        // The page loads the app's own server: the tests' store (#1499).
        configuration.websiteDataStore = UITestHarness.pageDataStore()
        #if os(macOS)
        configuration.userContentController.add(ShortcutsAppCommandHandler(self), name: "appCommand")
        #else
        if UIDevice.current.userInterfaceIdiom != .phone || UITestHarness.phoneAppCommands {
            configuration.userContentController.add(ShortcutsAppCommandHandler(self), name: "appCommand")
        }
        #endif
        let view = WKWebView(frame: .zero, configuration: configuration)
        self.view = view
        view.navigationDelegate = self
        #if os(macOS)
        // The Settings window's own background shows through the page's.
        view.setValue(false, forKey: "drawsBackground")
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        #endif
        return view
    }
}

/// The list page's `appCommand` messages (#1169): a request for the app's
/// commands, the keys the person gave them, and the page's keys for the
/// app's own controls (#1684). Weak, since the content
/// controller keeps its handlers.
private final class ShortcutsAppCommandHandler: NSObject, WKScriptMessageHandler {
    weak var coordinator: ShortcutsWebCoordinator?

    init(_ coordinator: ShortcutsWebCoordinator) {
        self.coordinator = coordinator
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if UserMenuKeys.receive(message.body, isMainFrame: message.frameInfo.isMainFrame) { return }
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
            body["id"] as? String == "app-commands"
        else { return }
        coordinator?.sendAppCommands()
    }
}

#if os(macOS)
private struct ShortcutsWebView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> ShortcutsWebCoordinator { ShortcutsWebCoordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = context.coordinator.makeView()
        context.coordinator.load(url, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.load(url, in: view)
    }
}
#else
private struct ShortcutsWebView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> ShortcutsWebCoordinator { ShortcutsWebCoordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let view = context.coordinator.makeView()
        context.coordinator.load(url, in: view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.load(url, in: view)
    }
}
#endif
