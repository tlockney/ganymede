import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Offline cell API reference (`reference.html`, #423): resolves bundled files
/// from `web/` under a custom WebKit scheme so Help › API Reference and
/// Settings › Help › API Reference work completely offline without a running
/// local or remote server.
enum APIReferenceResources {
    static let windowID = "api-reference"
    static let title = "API Reference"
    static let scheme = "ganymede-reference"
    static let host = "app"
    static let pagePath = "/reference.html"
    static let pageURL = URL(string: "\(scheme)://\(host)\(pagePath)")!

    enum NavigationDecision: Equatable, Sendable {
        case allow
        case openExternally(URL)
        case cancel
    }

    enum NewWindowDecision: Equatable, Sendable {
        case loadInSelf(URL)
        case openExternally(URL)
        case cancel
    }

    /// Builds a URL to the bundled `reference.html`, optionally targeting a
    /// bundled reference page (`?page=…`) and heading anchor (`#…`).
    static func pageURL(page: String? = nil, anchor: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = pagePath
        if let page = page?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty {
            components.queryItems = [URLQueryItem(name: "page", value: page)]
        }
        if let rawAnchor = anchor?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let trimmed = rawAnchor.hasPrefix("#") ? String(rawAnchor.dropFirst()) : rawAnchor
            if !trimmed.isEmpty {
                components.fragment = trimmed
            }
        }
        return components.url ?? pageURL
    }

    /// Where a reference page is: the `?page=` and `#anchor` of a URL on the
    /// bundled `reference.html`. Nil for either means the reference's own
    /// start or no heading, as in `pageURL(page:anchor:)`.
    struct Location: Equatable, Sendable {
        var page: String?
        var anchor: String?
    }

    /// The inverse of `pageURL(page:anchor:)` (#1180): the page and heading
    /// `url` shows, or nil when it isn't the bundled reference page.
    static func location(of url: URL) -> Location? {
        guard isBundledReferencePage(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else { return nil }
            return trimmed
        }
        let page = nonEmpty(components.queryItems?.first { $0.name == "page" }?.value)
        // `fragment` is percent-decoded, as `pageURL` sets it decoded.
        return Location(page: page, anchor: nonEmpty(components.fragment))
    }

    /// The bundled `web/` folder inside `bundle`.
    static func bundledRoot(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "web", withExtension: nil)
    }

    /// Whether `reference.html` exists as a regular file inside `root`.
    static func isAvailable(in root: URL?) -> Bool {
        guard let root else { return false }
        return file(for: pageURL, in: root) != nil
    }

    /// Resolves `url` to a regular file strictly inside `root`, refusing wrong
    /// schemes/hosts/ports, traversal segments, backslashes, control bytes,
    /// directories, missing files, and symlinks pointing outside `root`.
    static func file(for url: URL, in root: URL) -> URL? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == host,
              url.port == nil
        else { return nil }
        let rawPath = url.path
        guard !rawPath.contains("\\"),
              !rawPath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
        else { return nil }
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.isEmpty,
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { return nil }
        let candidate = parts.reduce(root) { $0.appendingPathComponent(String($1)) }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard resolved.path.hasPrefix(prefix) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return nil }
        return resolved
    }

    /// MIME type for a bundled asset served via `WKURLSchemeHandler`.
    static func mimeType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default:
            return UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
        }
    }

    /// 200 OK HTTP response with explicit Content-Type, Content-Length, and
    /// `X-Content-Type-Options: nosniff`.
    static func response(for url: URL, file: URL, byteCount: Int) -> HTTPURLResponse? {
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mimeType(for: file),
            "Content-Length": String(byteCount),
            "X-Content-Type-Options": "nosniff",
        ])
    }

    /// Whether `url` targets the bundled `/reference.html` document itself.
    static func isBundledReferencePage(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
            && url.host?.lowercased() == host
            && url.port == nil
            && url.path == pagePath
    }

    /// Whether `url` is a safe external web or mail link to hand to the OS.
    static func isExternalNavigableURL(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() ?? "" {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return false }
            return true
        case "mailto":
            let recipient = url.absoluteString.dropFirst("mailto:".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !recipient.isEmpty
        default:
            return false
        }
    }

    /// Safe navigation policy for `WKNavigationDelegate.decidePolicyFor`:
    /// keeps `/reference.html` hash/page navigations inside the web view, opens
    /// clicked `http`/`https`/`mailto` links in the system browser, and cancels
    /// everything else (including `javascript:`, `file:`, `data:`, `ganymede:`,
    /// other bundled pages such as `index.html`, subframes, and unclicked
    /// external navigations).
    static func navigationDecision(
        for url: URL?,
        isLinkActivated: Bool,
        isMainFrame: Bool
    ) -> NavigationDecision {
        guard let url else { return .cancel }
        if isBundledReferencePage(url) {
            return isMainFrame ? .allow : .cancel
        }
        if url.absoluteString.lowercased() == "about:blank", !isLinkActivated, isMainFrame {
            return .allow
        }
        if isLinkActivated, isExternalNavigableURL(url) {
            return .openExternally(url)
        }
        return .cancel
    }

    /// Safe new-window policy for `WKUIDelegate.createWebViewWith` (`target="_blank"`
    /// or `window.open`).
    static func newWindowDecision(
        for url: URL?,
        isLinkActivated: Bool
    ) -> NewWindowDecision {
        guard let url else { return .cancel }
        if isBundledReferencePage(url) {
            return .loadInSelf(url)
        }
        if isLinkActivated, isExternalNavigableURL(url) {
            return .openExternally(url)
        }
        return .cancel
    }
}

/// What an example's Copy or Insert button posts to the app's
/// `referenceExample` handler (#1186): `{ action, code, language }`, and
/// for an Insert the `request` number its refusal names (#1211), as
/// `src/lib/reference.ts` sends it.
struct APIReferenceExampleMessage: Equatable, Sendable {
    enum Action: String, Sendable {
        case copy
        case insert
    }

    let action: Action
    let code: String
    let language: String
    /// Which Insert click this is, for `insertRefused(request)` to name; nil
    /// from a page that doesn't number them.
    let request: Int?

    /// The most example code the app takes. The page posts what it shows,
    /// and nothing on it is near this large.
    static let maximumCodeBytes = 100 * 1024

    /// The message in `body` as WebKit hands it over (dictionaries, arrays,
    /// strings, numbers, `NSNull`); nil for anything else — a member that
    /// isn't a string, an action the app doesn't know, empty or oversize code.
    init?(body: Any) {
        guard let body = body as? [String: Any],
              let rawAction = body["action"] as? String,
              let action = Action(rawValue: rawAction),
              let code = body["code"] as? String,
              let language = body["language"] as? String,
              !code.isEmpty,
              code.utf8.count <= Self.maximumCodeBytes
        else { return nil }
        self.action = action
        self.code = code
        self.language = language
        self.request = (body["request"] as? NSNumber).map(\.intValue)
    }

    /// The `insert-snippet` command's `arg`: `{ code, language }` as JSON, with
    /// the code's own quotes, newlines and backslashes escaped.
    var insertArgument: String {
        Self.insertArgument(code: code, language: language)
    }

    static func insertArgument(code: String, language: String) -> String {
        let object: [String: String] = ["code": code, "language": language]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return "" }
        return json
    }
}

/// Copy for every presentation of the API reference (#1186): the example's
/// code as plain text on the pasteboard, the same on Mac, iPad and iPhone.
/// Its own rather than `copyToPasteboard`, because the test targets compile
/// this file without `KernelSpecsList.swift`.
@MainActor
enum APIReferencePasteboard {
    static func write(_ code: String) {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        #else
        UIPasteboard.general.string = code
        #endif
    }
}

/// Serves bundled `web/` assets synchronously to the offline API reference
/// `WKWebView` (#423).
final class APIReferenceSchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL

    init(root: URL) {
        self.root = root
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let method = (task.request.httpMethod ?? "GET").uppercased()
        guard method == "GET" || method == "HEAD" else {
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 405,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Allow": "GET, HEAD",
                    "Content-Length": "0",
                ]
            ) else {
                task.didFailWithError(URLError(.unsupportedURL))
                return
            }
            task.didReceive(response)
            task.didFinish()
            return
        }
        guard let file = APIReferenceResources.file(for: url, in: root),
              let data = try? Data(contentsOf: file)
        else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        guard let response = APIReferenceResources.response(for: url, file: file, byteCount: data.count) else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        task.didReceive(response)
        if method != "HEAD" {
            task.didReceive(data)
        }
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// Owns the offline API reference `WKWebView`'s navigation policy, theme sync,
/// and crash recovery (#423).
@MainActor
final class APIReferenceWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let root: URL
    private let themeStore: ThemeStore
    private let notificationCenter: NotificationCenter
    private let foregroundNotification: Notification.Name?
    private(set) var loadedURL: URL?
    /// The request token `load(_:token:in:)` last acted on (#1160): a pick
    /// that names the page and anchor already shown still navigates.
    private var loadedToken: Int?
    private weak var webView: WKWebView?
    private var themeObserver: ThemeObserver?
    /// Watches the web view's `url` (#1180): it changes for `pushState` and
    /// hash navigations as well as full loads.
    private var urlObservation: NSKeyValueObservation?
    private var foregroundObserver: ForegroundObserver?
    private(set) var needsReloadAfterTermination = false
    private var terminatedURL: URL?
    var openExternally: (URL) -> Void
    var isBackgrounded: () -> Bool
    /// The script message the page's example buttons post to (#1186).
    static let exampleHandlerName = "referenceExample"
    /// Whether the reference's Insert buttons work: a notebook can take a
    /// cell. Pushed to the page after every load and on every change.
    var insertEnabled = false {
        didSet {
            guard insertEnabled != oldValue else { return }
            pushInsertEnabled()
        }
    }
    /// True when this view has no notebook to insert into at all (a second
    /// iPad scene's sheet), so the page
    /// says Insert isn't available here rather than asking for a notebook.
    var insertUnavailable = false {
        didSet {
            guard insertUnavailable != oldValue else { return }
            pushInsertEnabled()
        }
    }
    /// What the page shows while Insert is disabled for `insertUnavailable`.
    static let insertUnavailableReason = "Insert isn't available here"
    /// Copy: the code goes to the pasteboard as plain text, for every
    /// presentation of the reference (#1186). Tests replace it.
    var onCopy: (String) -> Void = { APIReferencePasteboard.write($0) }
    /// Insert into the notebook `configure(insertEnabled:insertTarget:onInserted:)`
    /// names; nothing when the view has no notebook to insert into.
    var onInsert: (_ code: String, _ language: String, _ request: Int?) -> Void = { _, _, _ in }
    /// The page and heading the main frame committed (#1180), whether from a
    /// load or from the page navigating itself. Not called for a URL that
    /// isn't the bundled reference page. Nil when the owner doesn't record
    /// locations: `loadedURL` then stays the requested URL, so a re-render
    /// does not reload the start page after the user has browsed away.
    var onLocationChange: ((String?, String?) -> Void)?

    init(
        root: URL,
        themeStore: ThemeStore? = nil,
        openExternally: ((URL) -> Void)? = nil,
        isBackgrounded: (() -> Bool)? = nil,
        notificationCenter: NotificationCenter = .default,
        foregroundNotification: Notification.Name? = nil
    ) {
        self.root = root
        self.themeStore = themeStore ?? .shared
        self.openExternally = openExternally ?? Self.defaultOpenExternally
        self.isBackgrounded = isBackgrounded ?? Self.defaultIsBackgrounded
        self.notificationCenter = notificationCenter
        self.foregroundNotification = foregroundNotification ?? Self.defaultForegroundNotification
        super.init()
    }

    private static var defaultForegroundNotification: Notification.Name? {
        #if os(iOS)
        UIApplication.didBecomeActiveNotification
        #else
        nil
        #endif
    }

    private static func defaultOpenExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    private static func defaultIsBackgrounded() -> Bool {
        #if os(macOS)
        return false
        #else
        return UIApplication.shared.applicationState == .background
        #endif
    }

    /// Picks the safe bundled reference URL to reload after WebContent process
    /// termination, refusing non-reference URLs such as `about:blank`.
    static func recoveryURL(currentURL: URL?, loadedURL: URL?) -> URL {
        if let currentURL, APIReferenceResources.isBundledReferencePage(currentURL) {
            return currentURL
        }
        if let loadedURL, APIReferenceResources.isBundledReferencePage(loadedURL) {
            return loadedURL
        }
        return APIReferenceResources.pageURL
    }

    private func installPageScripts(on view: WKWebView) {
        let controller = view.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(themeStore.pageScript)
        controller.addUserScript(Self.insertEnabledScript)
    }

    /// Holds the Insert-enabled value for the page (#1186). The reference
    /// renders its examples after `didFinish` and only then assigns
    /// `window.__ganymedeReference`, so a push at load time would otherwise be
    /// lost and Insert would stay disabled. The getter always returns this
    /// stub: its setter records every value and forwards it to the page's own
    /// bridge when there is one, and the page's assignment hands each new
    /// bridge the last value — so navigating to another page, which reassigns
    /// the bridge, keeps the state instead of applying a stale one.
    private static let insertEnabledScript = WKUserScript(
        source: """
        (() => {
          const key = '__ganymedeReference';
          const pending = { value: null, reason: undefined };
          let bridge = null;
          const stub = {
            setInsertEnabled(enabled, reason) {
              pending.value = !!enabled;
              pending.reason = typeof reason === 'string' ? reason : undefined;
              if (bridge && typeof bridge.setInsertEnabled === 'function') {
                bridge.setInsertEnabled(pending.value, pending.reason);
              }
            },
            insertRefused(request) {
              if (bridge && typeof bridge.insertRefused === 'function') bridge.insertRefused(request);
            },
          };
          Object.defineProperty(window, key, {
            configurable: true,
            get() { return stub; },
            set(value) {
              bridge = value;
              if (pending.value !== null && typeof value?.setInsertEnabled === 'function') {
                value.setInsertEnabled(pending.value, pending.reason);
              }
            },
          });
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )

    func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        // Not the server's origin, but the page keeps `localStorage`: under
        // `-UITesting` it goes in the tests' store too, not the installed
        // app's (#1499).
        config.websiteDataStore = UITestHarness.pageDataStore()
        config.setURLSchemeHandler(APIReferenceSchemeHandler(root: root), forURLScheme: APIReferenceResources.scheme)
        let controller = config.userContentController
        controller.removeScriptMessageHandler(forName: Self.exampleHandlerName)
        controller.add(ReferenceExampleHandler(self), name: Self.exampleHandlerName)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isInspectable = true
        webView = view
        installPageScripts(on: view)
        urlObservation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.reportLocation(of: view.url) }
        }
        themeObserver = observeAppTheme { [weak self, weak view] in
            guard let self, let view else { return }
            self.installPageScripts(on: view)
            view.evaluateJavaScript(self.themeStore.updateScript, completionHandler: nil)
        }
        if let foregroundNotification {
            foregroundObserver = ForegroundObserver(
                name: foregroundNotification,
                center: notificationCenter
            ) { [weak self] in
                self?.reloadIfTerminated()
            }
        }
        #if os(macOS)
        view.setValue(false, forKey: "drawsBackground")
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        #endif
        return view
    }

    /// Loads `url` into `view`, or — when `token` names a new pick — loads it
    /// again even though it is the page already shown (#1160). The page
    /// navigates itself with `pushState`, so its URL is not evidence that the
    /// page and anchor the tab asks for are on screen.
    func load(_ url: URL, token: Int = 0, in view: WKWebView) {
        guard loadedURL != url || loadedToken != token else { return }
        loadedURL = url
        loadedToken = token
        webView = view
        needsReloadAfterTermination = false
        terminatedURL = nil
        installPageScripts(on: view)
        view.load(URLRequest(url: url))
    }

    /// Reports the location the main frame committed to `onLocationChange`.
    /// With no `onLocationChange` nothing is reported and `loadedURL` stays the
    /// requested URL (a window that doesn't record where the user browsed
    /// must not reload its start page on a re-render). Otherwise `loadedURL`
    /// follows first, set to the URL `pageURL` builds for the
    /// reported page and anchor: the owner re-renders with exactly that URL
    /// and the same token, and `load(_:token:in:)` must see nothing to do,
    /// or it would reload the page the user is reading (#1180).
    func reportLocation(of url: URL?) {
        guard let onLocationChange, let url,
              let location = APIReferenceResources.location(of: url)
        else { return }
        loadedURL = APIReferenceResources.pageURL(page: location.page, anchor: location.anchor)
        onLocationChange(location.page, location.anchor)
    }

    /// Wires the view's notebook into the page (#1186): whether Insert works,
    /// and where an insert goes. The notebook's page gets `insert-snippet`
    /// with the example's JSON, and the view then shows that notebook's tab.
    func configure(
        insertEnabled: Bool,
        insertTarget: (() -> PageModel?)?,
        prepareInsert: (() -> Void)? = nil,
        onInserted: (() -> Void)?
    ) {
        self.insertEnabled = insertEnabled
        self.insertUnavailable = insertTarget == nil
        guard let insertTarget else {
            onInsert = { _, _, _ in }
            return
        }
        onInsert = { [weak self] code, language, request in
            guard let page = insertTarget() else { return }
            let arg = APIReferenceExampleMessage.insertArgument(code: code, language: language)
            // A sleeping iPad tab wakes off screen and opens its notebook
            // later, so the insert waits for the notebook; the view shows the
            // notebook only if it took the example, and otherwise the page
            // says it couldn't (#1211).
            prepareInsert?()
            Task { @MainActor in
                if await page.commandWhenNotebookOpens("insert-snippet", arg: arg) {
                    onInserted?()
                } else {
                    self?.insertRefused(request: request)
                }
            }
        }
    }

    /// Tells the page the Insert numbered `request` was refused (#1211).
    /// Tests replace it.
    var reportInsertRefused: ((_ request: Int?) -> Void)?

    private func insertRefused(request: Int?) {
        if let reportInsertRefused { return reportInsertRefused(request) }
        let arg = request.map(String.init) ?? "undefined"
        webView?.evaluateJavaScript("window.__ganymedeReference?.insertRefused?.(\(arg))", completionHandler: nil)
    }

    /// The web view is going away: the configuration's content controller
    /// keeps its handlers, so the page's must let the coordinator go.
    func teardown() {
        urlObservation?.invalidate()
        urlObservation = nil
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: Self.exampleHandlerName)
        webView = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushInsertEnabled()
    }

    /// The script that tells the page whether Insert works. With no notebook
    /// to insert into it carries the reason, as a JSON string literal.
    static func insertEnabledCall(enabled: Bool, unavailable: Bool) -> String {
        let call = "window.__ganymedeReference?.setInsertEnabled"
        guard !enabled, unavailable,
              let data = try? JSONEncoder().encode(insertUnavailableReason),
              let reason = String(data: data, encoding: .utf8)
        else { return "\(call)(\(enabled ? "true" : "false"))" }
        return "\(call)(false, \(reason))"
    }

    /// Tells the page whether its examples can insert (#1186).
    private func pushInsertEnabled() {
        webView?.evaluateJavaScript(
            Self.insertEnabledCall(enabled: insertEnabled, unavailable: insertUnavailable),
            completionHandler: nil
        )
    }

    /// The page's example buttons (#1186). Only the page itself may send it,
    /// and only a message `APIReferenceExampleMessage` accepts.
    func received(referenceExample message: WKScriptMessage) {
        handle(referenceExample: message.body, isMainFrame: message.frameInfo.isMainFrame)
    }

    /// Acts on a reference example's Copy or Insert message (#1186).
    func handle(referenceExample body: Any, isMainFrame: Bool) {
        guard isMainFrame, let example = APIReferenceExampleMessage(body: body) else { return }
        switch example.action {
        case .copy:
            onCopy(example.code)
        case .insert:
            guard insertEnabled else { return }
            onInsert(example.code, example.language, example.request)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let isLinkActivated = navigationAction.navigationType == .linkActivated
        switch APIReferenceResources.navigationDecision(
            for: navigationAction.request.url,
            isLinkActivated: isLinkActivated,
            isMainFrame: isMainFrame
        ) {
        case .allow:
            decisionHandler(.allow)
        case .openExternally(let url):
            openExternally(url)
            decisionHandler(.cancel)
        case .cancel:
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let isLinkActivated = navigationAction.navigationType == .linkActivated
        switch APIReferenceResources.newWindowDecision(
            for: navigationAction.request.url,
            isLinkActivated: isLinkActivated
        ) {
        case .loadInSelf(let url):
            webView.load(URLRequest(url: url))
        case .openExternally(let url):
            openExternally(url)
        case .cancel:
            break
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.webView = webView
        let target = Self.recoveryURL(currentURL: webView.url, loadedURL: loadedURL)
        if isBackgrounded() {
            needsReloadAfterTermination = true
            terminatedURL = target
        } else {
            needsReloadAfterTermination = false
            terminatedURL = nil
            installPageScripts(on: webView)
            webView.load(URLRequest(url: target))
        }
    }

    /// Reloads the reference page if WebContent terminated while backgrounded.
    func reloadIfTerminated(in view: WKWebView? = nil) {
        guard needsReloadAfterTermination, let targetView = view ?? webView else { return }
        let target = Self.recoveryURL(currentURL: terminatedURL ?? targetView.url, loadedURL: loadedURL)
        needsReloadAfterTermination = false
        terminatedURL = nil
        installPageScripts(on: targetView)
        targetView.load(URLRequest(url: target))
    }
}

/// The page's `referenceExample` handler (#1186); weak, since the content
/// controller keeps its handlers.
@MainActor
private final class ReferenceExampleHandler: NSObject, WKScriptMessageHandler {
    weak var coordinator: APIReferenceWebCoordinator?

    init(_ coordinator: APIReferenceWebCoordinator) {
        self.coordinator = coordinator
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        coordinator?.received(referenceExample: message)
    }
}

/// Self-unregistering main-actor notification token for foreground recovery.
final class ForegroundObserver {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(
        name: Notification.Name,
        center: NotificationCenter = .default,
        onFire: @escaping @MainActor () -> Void
    ) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in onFire() }
        }
    }

    deinit {
        center.removeObserver(token)
    }
}

/// Coordinates the Settings sheet on iOS so UIKit never receives overlapping
/// modal presentations and full-screen covers never hide a sheet behind them
/// (#423). The API Reference is a screen or a tab now, not a sheet (#1185).
struct IOSSheetCoordinator: Equatable, Sendable {
    var settings = false
    var pendingSettings = false
    private(set) var dismissingSettings = false

    enum GrantPickerTarget: Equatable, Sendable {
        case cover
        case settings
        case root
    }

    mutating func dismissSettings() {
        if settings {
            settings = false
            dismissingSettings = true
        }
    }

    mutating func requestSettings(coverShown: Bool) {
        guard !coverShown else {
            pendingSettings = false
            return
        }
        if dismissingSettings {
            pendingSettings = true
        } else {
            pendingSettings = false
            settings = true
        }
    }

    mutating func settingsDismissed(coverShown: Bool) {
        settings = false
        dismissingSettings = false
        let wantSettings = pendingSettings
        pendingSettings = false
        guard !coverShown, wantSettings else { return }
        settings = true
    }

    func rootAlertsEnabled(coverShown: Bool) -> Bool {
        !settings && !coverShown
    }

    func grantPickerTarget(coverShown: Bool) -> GrantPickerTarget {
        if coverShown { return .cover }
        if settings { return .settings }
        return .root
    }
}

#if os(macOS)
private struct APIReferenceWebView: NSViewRepresentable {
    let root: URL
    let url: URL
    let token: Int
    let insertEnabled: Bool
    let insertTarget: (() -> PageModel?)?
    let prepareInsert: (() -> Void)?
    let onInserted: (() -> Void)?
    let onLocationChange: ((String?, String?) -> Void)?
    /// Set by the iPad's tab host only (#1227); the Mac ignores it.
    var hidesFromAccessibility = false

    func makeCoordinator() -> APIReferenceWebCoordinator {
        APIReferenceWebCoordinator(root: root)
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView()
        context.coordinator.configure(
            insertEnabled: insertEnabled,
            insertTarget: insertTarget,
            prepareInsert: prepareInsert,
            onInserted: onInserted
        )
        context.coordinator.onLocationChange = onLocationChange
        context.coordinator.load(url, token: token, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.configure(
            insertEnabled: insertEnabled,
            insertTarget: insertTarget,
            prepareInsert: prepareInsert,
            onInserted: onInserted
        )
        context.coordinator.onLocationChange = onLocationChange
        context.coordinator.load(url, token: token, in: view)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: APIReferenceWebCoordinator) {
        coordinator.teardown()
    }
}
#else
private struct APIReferenceWebView: UIViewRepresentable {
    let root: URL
    let url: URL
    let token: Int
    let insertEnabled: Bool
    let insertTarget: (() -> PageModel?)?
    let prepareInsert: (() -> Void)?
    let onInserted: (() -> Void)?
    let onLocationChange: ((String?, String?) -> Void)?
    /// Hidden from VoiceOver and UI tests while the tab isn't shown (#1227).
    var hidesFromAccessibility = false

    func makeCoordinator() -> APIReferenceWebCoordinator {
        APIReferenceWebCoordinator(root: root)
    }

    func makeUIView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView()
        context.coordinator.configure(
            insertEnabled: insertEnabled,
            insertTarget: insertTarget,
            prepareInsert: prepareInsert,
            onInserted: onInserted
        )
        context.coordinator.onLocationChange = onLocationChange
        context.coordinator.load(url, token: token, in: view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        view.hidesFromAccessibility(hidesFromAccessibility)
        context.coordinator.configure(
            insertEnabled: insertEnabled,
            insertTarget: insertTarget,
            prepareInsert: prepareInsert,
            onInserted: onInserted
        )
        context.coordinator.onLocationChange = onLocationChange
        context.coordinator.load(url, token: token, in: view)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: APIReferenceWebCoordinator) {
        coordinator.teardown()
    }
}
#endif

/// Cross-platform offline API reference viewer (#423).
struct APIReferenceView: View {
    var url: URL = APIReferenceResources.pageURL
    var root: URL? = APIReferenceResources.bundledRoot()
    /// A pick's request token (#1160): a new value navigates even to the page
    /// the view already shows.
    var token: Int = 0
    /// Where Insert into notebook goes (#1186): the page that takes the
    /// example's cell, or nil when no open notebook can. A second iPad
    /// scene's sheet has none, and Insert stays disabled there (#1211); the
    /// Mac's reference window goes to a notebook window, and the iPhone's to
    /// the list's notebook.
    var insertTarget: (() -> PageModel?)? = nil
    /// Readies the target before the insert (#1211): the iPad wakes a
    /// sleeping notebook tab without showing it.
    var prepareInsert: (() -> Void)? = nil
    /// Shows the notebook that took the insert, once it has (#1211).
    var onInserted: (() -> Void)? = nil
    /// Called with the page and heading the reference shows after each
    /// navigation inside it (#1180), so the owner can keep them. The URL it
    /// would build for them is already the one on screen: re-rendering with
    /// it does not reload.
    var onLocationChange: ((String?, String?) -> Void)? = nil
    /// Where the owner says the view is, exposed as its accessibility value
    /// so a UI test can tell which page and heading it shows (#1187). Nil
    /// leaves the value empty.
    var locationValue: String? = nil
    /// True while the iPad's tab host keeps this tab off screen (#1227).
    var hidesFromAccessibility = false

    var body: some View {
        // Resolving the target here is what makes Insert follow the window's
        // tabs: opening, closing and focusing one re-evaluates this view.
        let insertEnabled = insertTarget.map { $0() != nil } ?? false
        Group {
            if let root, APIReferenceResources.isAvailable(in: root) {
                APIReferenceWebView(
                    root: root,
                    url: url,
                    token: token,
                    insertEnabled: insertEnabled,
                    insertTarget: insertTarget,
                    prepareInsert: prepareInsert,
                    onInserted: onInserted,
                    onLocationChange: onLocationChange,
                    hidesFromAccessibility: hidesFromAccessibility
                )
            } else {
                ContentUnavailableView(
                    "API Reference Unavailable",
                    systemImage: "books.vertical",
                    description: Text("The bundled offline API reference is not included in this build.")
                )
            }
        }
        .background(ThemeColor(.windowBackground), ignoresSafeAreaEdges: .all)
        .accessibilityIdentifier("api-reference-view")
        .accessibilityValue(locationValue ?? "")
    }
}

#if os(macOS)
/// Help › API Reference (#423, #1160): opens or focuses the API reference in
/// a notebook window's own tab: it selects that window's reference tab as it
/// is, or opens one at the reference's first page. It only falls
/// back to the dedicated offline window when no notebook window exists —
/// with Settings in front of a notebook window, the reference opening routes
/// to that window's tab, not the dedicated window.
struct APIReferenceCommand: View {
    @FocusedValue(\.openReferenceTab) private var openReferenceTab
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(APIReferenceResources.title) {
            NSApp.activate()
            if let openReferenceTab {
                openReferenceTab.open()
            } else {
                APIReferenceOpener.open(openWindow: openWindow)
            }
        }
        // No key until the person gives one (#1169).
        .userMenuKey("menu:api-reference", fixed: nil)
    }
}

extension Notification.Name {
    /// Settings › Help › API Reference asks the frontmost notebook window to
    /// open its reference tab: Settings has no tab store of its own (#1160).
    static let openAPIReferenceTab = Notification.Name("ganymede.openAPIReferenceTab")
}

/// Opens the API reference from outside a notebook window — Settings, or the
/// Help menu with no notebook window focused (#1160). A notebook window in
/// front takes it as a tab; with none open, the dedicated window opens.
@MainActor
enum APIReferenceOpener {
    static func open(openWindow: OpenWindowAction) {
        NSApp.activate()
        if WorkspaceTabs.frontController() != nil {
            NotificationCenter.default.post(name: .openAPIReferenceTab, object: nil)
        } else {
            openWindow(id: APIReferenceResources.windowID)
        }
    }
}

/// Dedicated macOS window for Help › API Reference (#423). It has no tabs,
/// so Insert goes to the frontmost notebook window with a TypeScript notebook
/// (#1211).
struct APIReferenceWindow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        APIReferenceView(
            insertTarget: { WorkspaceTabs.referenceWindowInsertion()?.controller.referenceInsertPage() },
            onInserted: { WorkspaceTabs.showReferenceWindowInsertion() }
        )
            .frame(minWidth: 560, minHeight: 420)
            .navigationTitle(APIReferenceResources.title)
            .toolbarBackground(appTheme.color(.windowBackground, for: colorScheme), for: .windowToolbar)
            .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
            .background(WindowReader { window in
                NotebookSurfaceTracker.shared.apply(to: window, usesPageSurface: true, theme: appTheme)
            })
    }
}
#else
/// The iPhone's pushed reference screens (#1185): the theme's window
/// background behind the index or the page, and the navigation bar drawn in
/// it, as `APIReferenceScreen` does for a secondary scene's sheet, so both
/// follow the app theme in light and dark.
struct PhoneReferenceChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    func body(content: Content) -> some View {
        content
            .background(ThemeColor(.windowBackground), ignoresSafeAreaEdges: .all)
            .toolbarBackground(appTheme.color(.windowBackground, for: colorScheme), for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
    }
}

/// Offline API reference screen inside a secondary iOS scene's sheet (#423).
/// The main window's reference is the iPad's tab or the iPhone's pushed
/// screens (#1160, #1185), not this.
struct APIReferenceScreen: View {
    let done: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        APIReferenceView()
            .navigationTitle(APIReferenceResources.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(appTheme.color(.windowBackground, for: colorScheme), for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: done)
                }
            }
    }
}

/// Offline API reference presented as a page-sized sheet from a secondary iOS
/// scene's menu bar Help › API Reference item (#423), and from the main
/// window's third iOS root (neither pad nor phone), which has no tab or
/// screen to show it in (#1209). The iPad tab and iPhone screens don't use it
/// (#1160, #1185).
struct APIReferenceSheet: View {
    let done: () -> Void

    var body: some View {
        NavigationStack {
            APIReferenceScreen(done: done)
        }
        .presentationSizing(.page)
        .appTheme()
    }
}

/// Exposes Help › API Reference presentation to secondary iOS scenes
/// (`TerminalScene`, `EditorScene`) so the iPadOS menu bar works everywhere (#423).
private struct APIReferencePresenterModifier: ViewModifier {
    @State private var shown = false
    @State private var actionID = UUID()

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.showAPIReference, APIReferenceAction(id: actionID) { shown = true })
            .sheet(isPresented: $shown) {
                APIReferenceSheet { shown = false }
            }
    }
}

extension View {
    func apiReferencePresenter() -> some View {
        modifier(APIReferencePresenterModifier())
    }
}
#endif
