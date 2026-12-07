import Observation
import SwiftUI
#if os(macOS)
import SystemConfiguration
#else
import UIKit
#endif
import WebKit

/// Owns the sign-in web view and mints one token once the Hub's token page
/// has loaded (#1271). Only WebKit plumbing: what to do on each event is
/// `HubSignInState`'s decision.
@MainActor
@Observable
final class HubSignInController: NSObject, WKNavigationDelegate, WKUIDelegate {
    let server: HubServer
    private(set) var state = HubSignInState()
    /// The page now showing, as of the last commit: where the person is
    /// typing a password. Nil before the first page commits.
    private(set) var currentURL: URL?
    /// Called once with the new token.
    @ObservationIgnored var onToken: (String) -> Void = { _ in }
    @ObservationIgnored private var timeout: Task<Void, Never>?

    var phase: HubSignInState.Phase { state.phase }

    @ObservationIgnored lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        // No Hub cookie outlives the sheet.
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }()

    init(server: HubServer) {
        self.server = server
        super.init()
    }

    /// The first load, and Try Again.
    func load() {
        guard state.retry() else { return }
        webView.load(URLRequest(url: server.tokenPageURL))
    }

    /// Cancel, or the sheet going away: a token made meanwhile stays on the
    /// Hub for the person to revoke, and is dropped here.
    func cancel() {
        state.cancel()
        timeout?.cancel()
        webView.stopLoading()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        currentURL = webView.url
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let isTokenPage = webView.url.map { server.isTokenPage($0) } ?? false
        if state.pageFinished(isTokenPage: isTokenPage) { mint() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        let nsError = error as NSError
        // A redirect or a new navigation cancels the one before it.
        let cancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        let code = nsError.domain == NSURLErrorDomain ? nsError.code : nil
        state.loadFailed(cancelled: cancelled, code: code, description: nsError.localizedDescription)
    }

    /// A main-frame answer from the Hub with an error status still shows (the
    /// Hub's own error page), and the sheet says what it answered and for
    /// where: a wrong URL is the usual cause. Always allowed.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse,
           let url = response.url, server.stopsSignIn(responseURL: url, status: response.statusCode) {
            state.responseFailed(status: response.statusCode, path: url.path.isEmpty ? "/" : url.path)
        }
        decisionHandler(.allow)
    }

    /// A page that opens a new window (target=_blank, window.open) loads here
    /// instead.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    /// Runs the minting script for the mint `state` just started.
    private func mint() {
        let generation = state.generation
        let arguments: [String: Any] = [
            "prefix": server.prefix,
            "note": HubServer.note(deviceName: Self.deviceName),
            "scope": server.scope,
        ]
        let view = webView
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(HubSignInState.mintTimeout) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            _ = self?.state.timedOut(generation: generation)
        }
        Task { @MainActor [weak self] in
            let result: HubTokenResult
            do {
                // The page's scripts can't see the isolated world, and the
                // script runs only on the token page (`isTokenPage`).
                let value = try await view.callAsyncJavaScript(
                    HubServer.mintScript, arguments: arguments, in: nil, contentWorld: .defaultClient)
                result = HubTokenResult.from(value)
            } catch {
                result = .failed(status: nil, message: error.localizedDescription)
            }
            guard let self else { return }
            if let token = self.state.mintFinished(result, generation: generation) {
                self.timeout?.cancel()
                self.onToken(token)
            }
        }
    }

    /// What the token's note calls this device, to find it on the Hub's
    /// Token page: the Mac's computer name, or "iPad" / "iPhone" (iOS gives
    /// no user-assigned name without an entitlement).
    private static var deviceName: String {
        #if os(macOS)
        // Not `Host.current()`: it can block on name resolution.
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
        if let name, !name.isEmpty { return name }
        return "Mac"
        #else
        UIDevice.current.name
        #endif
    }
}

#if os(macOS)
private struct HubWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct HubWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif

/// The sheet that signs in to a JupyterHub and hands back a token for one
/// server (#1271). It shows the scheme and host of the page now showing (the
/// Hub's, then its sign-in provider's), so the person sees where they are
/// signing in.
struct HubSignInView: View {
    let onToken: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var controller: HubSignInController

    init(server: HubServer, onToken: @escaping (String) -> Void) {
        self.onToken = onToken
        _controller = State(initialValue: HubSignInController(server: server))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in with JupyterHub").font(.headline)
                    Text(controller.server.addressLine(for: controller.currentURL))
                        .font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("hub-sign-in-host")
                }
                Spacer()
                Button("Cancel") {
                    controller.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("hub-sign-in-cancel")
            }
            .padding()
            Divider()
            HubWebView(webView: controller.webView)
            Divider()
            HStack {
                status
                Spacer()
                if case .failed = controller.phase {
                    Button("Try Again") { controller.load() }
                        .accessibilityIdentifier("hub-sign-in-retry")
                }
            }
            .padding()
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 680)
        #endif
        .onAppear {
            controller.onToken = { token in
                onToken(token)
                dismiss()
            }
            controller.load()
        }
        .onDisappear { controller.cancel() }
    }

    @ViewBuilder private var status: some View {
        switch controller.phase {
        case .loading:
            HStack { ProgressView().controlSize(.small); Text("Loading…") }
                .font(.caption)
        case .signingIn:
            Text("Sign in; Ganymede then asks the Hub for a token for this server.")
                .font(.caption).foregroundStyle(.secondary)
        case .minting:
            HStack { ProgressView().controlSize(.small); Text("Getting a token…") }
                .font(.caption)
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red)
                .accessibilityIdentifier("hub-sign-in-error")
        }
    }
}
