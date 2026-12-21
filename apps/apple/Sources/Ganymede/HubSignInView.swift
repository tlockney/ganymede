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
    /// Tells this sheet's tokens from every other's on the Hub: all its mints
    /// have the note `HubServer.note(deviceName:tag:)` with this tag, so a
    /// mint can delete the sheet's earlier tokens (`HubServer.mintScript`),
    /// and Cancel can delete the sheet's tokens (`HubServer.sweepScript`).
    @ObservationIgnored private let tag = HubSignInController.makeTag()
    /// A Cancel's sweep of the sheet's tokens is running: Cancel again (the
    /// sheet going away) must not stop loading under it.
    @ObservationIgnored private var sweeping = false

    /// The note of every token this sheet makes, such as `Ganymede on Mac
    /// (3f2a9c8d41be)`: the same on every read for this controller (the
    /// device name is read once), and different for another controller.
    @ObservationIgnored private(set) lazy var mintNote: String =
        HubServer.note(deviceName: Self.deviceName, tag: tag)

    /// A short tag for one sheet: 12 lowercase hex characters (48 bits), so
    /// two sheets of one person never share a note in practice.
    nonisolated static func makeTag() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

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

    /// Cancel, or the sheet going away. A token a mint makes after this is
    /// dropped here and stays on the Hub for the person to revoke. (While the
    /// sheet is open, a token that arrives late is used or deleted instead:
    /// `HubSignInState.mintFinished`.)
    ///
    /// It stops loading first, so a pending Try Again load can't replace the
    /// page under the sweep: no script runs yet, so nothing is killed. Then,
    /// when `HubSignInState.sweepsOnCancel` says so (not after a token was
    /// handed over, at least one mint started, the page showing, as of the
    /// last commit, is on the Hub), it deletes the sheet's tokens it can see
    /// (`HubServer.sweepScript`, by the note): fire and forget, the sheet
    /// doesn't wait, and a failure is only logged. Best effort: the sheet
    /// going away may tear the web view down before the script ends, and a
    /// token the Hub makes after the sweep stays.
    ///
    /// The second `cancel()` (the sheet going away after the Cancel button)
    /// starts no second sweep (the state is closed) and doesn't stop loading
    /// while the sweep runs (`stopsLoadingOnCancel`). What this relies on:
    /// `stopLoading` only stops navigation, and it runs before the sweep
    /// script starts, so it can't end it. A mint's script may be running
    /// then; it is dropped anyway (`closed`). Nothing relies on `stopLoading`
    /// leaving a running script alone, since it isn't called again while the
    /// sweep runs. Try Again can't load once closed (`load()`).
    func cancel() {
        let sweeps = state.sweepsOnCancel(onHub: server.canRunTokenScript(onPage: currentURL))
        if HubSignInState.stopsLoadingOnCancel(sweepRunning: sweeping) {
            webView.stopLoading()
        }
        state.cancel()
        timeout?.cancel()
        if sweeps {
            sweeping = true
            let view = webView
            let hub = server
            let note = mintNote
            Task { @MainActor [weak self] in
                await Self.sweep(server: hub, note: note, in: view)
                self?.sweeping = false
            }
        }
    }

    /// Deletes the tokens with `note` on the Hub, in the page now showing
    /// (the Hub's own origin has the session). Logs what fails; the tokens then stay on the Hub's Token
    /// page.
    private static func sweep(server: HubServer, note: String, in view: WKWebView) async {
        let arguments: [String: Any] = ["prefix": server.prefix, "note": note]
        do {
            let value = try await view.callAsyncJavaScript(
                HubServer.sweepScript, arguments: arguments, in: nil, contentWorld: .defaultClient)
            let answer = value as? [String: Any]
            if answer?["ok"] as? Bool == true {
                if let failed = (answer?["sweepFailed"] as? NSNumber)?.intValue, failed > 0 {
                    NSLog("Ganymede: couldn't delete %ld Hub token(s) of the cancelled sign-in", failed)
                }
            } else {
                let status = (answer?["status"] as? NSNumber)?.intValue
                let detail = status.map { "the Hub answered \($0)" } ?? "the request failed"
                NSLog("Ganymede: couldn't look for the cancelled sign-in's Hub tokens: %@", detail)
            }
        } catch {
            NSLog("Ganymede: couldn't look for the cancelled sign-in's Hub tokens: %@", error.localizedDescription)
        }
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

    /// Cancels a main-frame navigation to Google's sign-in, so the page never
    /// loads (#1283): Google refuses web views, and the sheet says to use the
    /// Token page in a browser (`HubSignInState.navigationAllowed`). Redirects
    /// come through here too. Subframes are always allowed.
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        if state.navigationAllowed(to: url, isMainFrame: isMainFrame) {
            decisionHandler(.allow)
        } else {
            timeout?.cancel()
            decisionHandler(.cancel)
        }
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
            "note": mintNote,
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
                // The script's sweep of this sheet's earlier tokens is best
                // effort; a failure leaves a token on the Hub: log it.
                if let failed = (value as? [String: Any])?["sweepFailed"] as? NSNumber, failed.intValue > 0 {
                    NSLog("Ganymede: couldn't delete %ld earlier Hub token(s) of this sign-in", failed.intValue)
                }
            } catch {
                result = .failed(status: nil, message: error.localizedDescription)
            }
            guard let self else { return }
            let outcome = self.state.mintFinished(result, generation: generation)
            if case .use(let token) = outcome {
                self.timeout?.cancel()
                self.onToken(token)
            } else if let gone = outcome.tokenToDelete {
                // A token a Try Again or a newer mint replaced: take it back.
                // The sheet's phase is the newer mint's, so nothing here
                // changes it.
                await self.deleteToken(id: gone.id, user: gone.user, in: view)
            }
        }
    }

    /// Deletes a token on the Hub, in the page now showing (the Hub's own
    /// origin has the session): skipped, and logged, when the page showing
    /// (last committed) isn't the Hub's (`canRunTokenScript`), since the
    /// script would send the request to another site. A 404 means the token
    /// is already gone (`HubDeleteResult`). Any other failure leaves the
    /// token on the Hub's Token page for the person to revoke: logged, not
    /// shown.
    private func deleteToken(id: String, user: String, in view: WKWebView) async {
        guard server.canRunTokenScript(onPage: currentURL) else {
            NSLog("Ganymede: couldn't delete the late Hub token %@ of %@: the page showing isn't the Hub's", id, user)
            return
        }
        let arguments: [String: Any] = ["prefix": server.prefix, "user": user, "id": id]
        let result: HubDeleteResult
        do {
            let value = try await view.callAsyncJavaScript(
                HubServer.deleteScript, arguments: arguments, in: nil, contentWorld: .defaultClient)
            result = HubDeleteResult.from(value)
        } catch {
            result = HubDeleteResult.from(error: error)
        }
        if case .failed(let detail) = result {
            NSLog("Ganymede: couldn't delete the late Hub token %@ of %@: %@", id, user, detail)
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
    @Environment(\.openURL) private var openURL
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
            if case .googleRefused = controller.phase {
                googleRefused
            } else {
                HubWebView(webView: controller.webView)
            }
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

    /// Google refused: the Token page opens in the browser, and the token
    /// goes in the remote's own token field behind this sheet (Paste a Token
    /// closes the sheet; no second field here).
    private var googleRefused: some View {
        VStack(spacing: 16) {
            Spacer()
            Text(HubSignInState.googleRefusedMessage)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("hub-sign-in-google-refused")
            Button("Open Token Page") { openURL(controller.server.tokenPageURL) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("hub-sign-in-open-token-page")
            Button("Paste a Token") {
                controller.cancel()
                dismiss()
            }
            .accessibilityIdentifier("hub-sign-in-paste-token")
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        case .googleRefused:
            Text("Paste the token in the remote's token field.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
