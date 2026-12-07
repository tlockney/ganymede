import Foundation

/// A JupyterHub single-user server named by a remote's URL, and the Hub
/// protocol that signs in to it (#1271): the Hub's own sign-in page shows in
/// a web view (`HubSignInView`), then the page's session asks the Hub for a
/// new API token scoped to this one server. The token is an ordinary one, so
/// the remote works as any token remote does.
///
/// Only Foundation, so the Mac tests cover it too.
struct HubServer: Equatable {
    /// `scheme://host[:port]`, scheme and host in lower case.
    let origin: String
    /// The path before `user/`, always starting and ending with `/`: `/`
    /// for a Hub at the root, `/jupyter/` for one under a prefix. As in the
    /// URL, so percent-encoded.
    let prefix: String
    /// The signed-in user the URL names, decoded.
    let user: String
    /// The named server, decoded; empty for the user's default server.
    let serverName: String
    /// The Hub's page that makes API tokens: signed out, the Hub sends the
    /// person to its sign-in and back here.
    let tokenPageURL: URL

    /// Page names the single-user server serves under its own URL. A path
    /// like `/user/alice/lab` is the default server's JupyterLab, not a
    /// server named "lab".
    private static let reservedServerNames: Set<String> = [
        "lab", "tree", "notebooks", "doc", "edit", "api", "terminals", "files", "view", "consoles",
    ]

    /// The Hub a server URL belongs to, when the URL is
    /// `<origin><prefix>user/<name>/` or `<origin><prefix>user/<name>/<server>/`
    /// (query, fragment and a missing trailing slash are ignored). `user`
    /// is the third to last path component when there is one (a named
    /// server), else the second to last: `/user/alice/user/` is alice's
    /// server named "user", `/user/user/` is the user "user". Nil for
    /// anything else: other schemes, no host, a path that isn't that of a
    /// single-user server, such as a notebook or lab URL below it, or a
    /// "server" name that is a page of the default server (`/user/alice/lab`).
    static func parse(_ serverURL: String) -> HubServer? {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = parts.host
        else { return nil }
        let host = bareHost(rawHost)
        guard !host.isEmpty else { return nil }
        let raw = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let decoded = raw.compactMap { $0.removingPercentEncoding }
        guard decoded.count == raw.count else { return nil }
        let count = decoded.count
        let index: Int
        if count >= 3, decoded[count - 3] == "user" {
            index = count - 3
        } else if count >= 2, decoded[count - 2] == "user" {
            index = count - 2
        } else {
            return nil
        }
        let serverName = index + 2 < count ? decoded[index + 2] : ""
        guard !reservedServerNames.contains(serverName) else { return nil }
        let before = raw[..<index].joined(separator: "/")
        let prefix = before.isEmpty ? "/" : "/" + before + "/"
        var origin = scheme + "://" + (host.contains(":") ? "[\(host)]" : host)
        if let port = parts.port { origin += ":\(port)" }
        guard let tokenPageURL = URL(string: origin + prefix + "hub/token") else { return nil }
        return HubServer(
            origin: origin, prefix: prefix, user: decoded[index + 1], serverName: serverName,
            tokenPageURL: tokenPageURL)
    }

    /// `host` in lower case without the brackets of an IPv6 address:
    /// `URLComponents.host` gives it without them on Apple platforms, but
    /// don't depend on that.
    private static func bareHost(_ host: String) -> String {
        var bare = host.lowercased()
        if bare.hasPrefix("[") { bare.removeFirst() }
        if bare.hasSuffix("]") { bare.removeLast() }
        return bare
    }

    /// The Hub for the Edit Remote button: the remote connects directly (not
    /// through an SSH tunnel), signs in with a token (not a password), and
    /// its URL is a Hub single-user server.
    static func signInTarget(serverURL: String, usesDirectServer: Bool, passwordSelected: Bool) -> HubServer? {
        guard usesDirectServer, !passwordSelected else { return nil }
        return parse(serverURL)
    }

    /// Whether the caption "Signed in to … Save to keep it." shows: the
    /// token field still holds the token the sheet made, and the URL is
    /// still the server it was made for.
    static func showsSignedInCaption(token: String, mintedToken: String?, signedInURL: String?, currentURL: String) -> Bool {
        guard let mintedToken, !mintedToken.isEmpty, token == mintedToken,
              let signedInURL, RecentHosts.sameServer(signedInURL, currentURL)
        else { return false }
        return true
    }

    /// The one server a token made here may reach (JupyterHub scopes):
    /// `access:servers!server=alice/` for the default server, `.../gpu` for
    /// a named one. Not the user's account.
    var scope: String {
        "access:servers!server=\(user)/\(serverName)"
    }

    /// `scheme://host[:port]` without a path: the Hub itself.
    var host: String { origin }

    /// The line the sign-in sheet shows for the page now showing: its scheme
    /// and host, such as `https · github.com` (the port too when the URL has
    /// one), so the person sees whose page they type a password into. The
    /// Hub's own `origin` while there is no page yet, or the URL is not an
    /// http(s) one with a host (`about:blank`).
    func addressLine(for url: URL?) -> String {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = parts.host
        else { return origin }
        let host = Self.bareHost(rawHost)
        guard !host.isEmpty else { return origin }
        var shown = host.contains(":") ? "[\(host)]" : host
        if let port = parts.port { shown += ":\(port)" }
        return "\(scheme) · \(shown)"
    }

    /// Whether an error answer for the main frame stops the sign-in: only
    /// the token page's own (a 404 there means the URL isn't a single-user
    /// server's). Other Hub pages may answer an error as part of signing in,
    /// such as JupyterHub's login form, which answers 403 to a wrong
    /// password and shows the form again.
    func stopsSignIn(responseURL url: URL, status: Int) -> Bool {
        status >= 400 && isTokenPage(url)
    }

    /// Whether `url` is on the Hub's origin: the Hub's scheme, host and
    /// effective port (80 for http and 443 for https when none is written),
    /// whatever the path.
    func isOnHub(_ url: URL) -> Bool {
        guard let hub = URLComponents(url: tokenPageURL, resolvingAgainstBaseURL: false),
              let a = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let aScheme = a.scheme?.lowercased(), aScheme == hub.scheme?.lowercased(),
              let aHost = a.host.map(Self.bareHost), aHost == hub.host.map(Self.bareHost)
        else { return false }
        return Self.effectivePort(scheme: aScheme, port: a.port) == Self.effectivePort(scheme: aScheme, port: hub.port)
    }

    /// Whether `url` is the Hub's token page: on the Hub (`isOnHub`) and
    /// exactly `prefix + "hub/token"` (a trailing slash is fine, a query is
    /// ignored). The only page the minting script runs on.
    func isTokenPage(_ url: URL) -> Bool {
        guard isOnHub(url), let a = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let path = a.percentEncodedPath
        let token = prefix + "hub/token"
        return path == token || path == token + "/"
    }

    private static func effectivePort(scheme: String, port: Int?) -> Int {
        port ?? (scheme == "https" ? 443 : 80)
    }

    /// What the token is called on the Hub's Token page, so the person can
    /// find and revoke it.
    static func note(deviceName: String) -> String {
        "Ganymede on \(deviceName)"
    }

    /// The body of the function `callAsyncJavaScript` runs in the Hub's
    /// token page, in an isolated world. It gets `prefix`, `note` and
    /// `scope` as variables (never interpolated) and returns `{token}` or
    /// `{status, message, step}` (`step` is `"user"` or `"token"`: which of
    /// the two requests the Hub answered with an error). Plain `fetch`, nothing WebKit-only.
    ///
    /// It asks the Hub who is signed in (an admin may open another user's
    /// server), then for a token for that user. No `expires_in`: the Hub
    /// applies its own maximum if it has one. The `_xsrf` cookie goes in
    /// `X-XSRFToken`; an older Hub without it gets no header. If the Hub's
    /// answer doesn't list the scope (a Hub before JupyterHub 3.0 ignores
    /// `scopes` and makes a full-account token), the script deletes the
    /// token and returns `{status: 0, message}`; if the delete fails too,
    /// the message names the token to revoke by hand.
    static let mintScript = #"""
    const cookie = document.cookie.match(/(?:^|;\s*)_xsrf=([^;]*)/);
    const headers = {};
    if (cookie) headers["X-XSRFToken"] = cookie[1];
    const failure = async (response, step) => {
      let message = "";
      try {
        const body = await response.json();
        if (body && typeof body.message === "string") message = body.message;
      } catch (e) {}
      return { status: response.status, message: message, step: step };
    };
    try {
      const who = await fetch(prefix + "hub/api/user", { headers: headers, credentials: "same-origin" });
      if (!who.ok) return await failure(who, "user");
      const me = await who.json();
      if (!me || typeof me.name !== "string" || me.name === "") {
        return { message: "The Hub did not say who is signed in." };
      }
      const response = await fetch(prefix + "hub/api/users/" + encodeURIComponent(me.name) + "/tokens", {
        method: "POST",
        headers: Object.assign({ "Content-Type": "application/json" }, headers),
        credentials: "same-origin",
        body: JSON.stringify({ note: note, scopes: [scope] }),
      });
      if (response.status !== 201) return await failure(response, "token");
      const made = await response.json();
      // A Hub before JupyterHub 3.0 ignores `scopes` and makes a token for
      // the whole account: take it back.
      if (!made || !Array.isArray(made.scopes) || !made.scopes.includes(scope)) {
        let takenBack = false;
        if (made && typeof made.id === "string" && made.id !== "") {
          try {
            const removed = await fetch(
              prefix + "hub/api/users/" + encodeURIComponent(me.name) + "/tokens/" + encodeURIComponent(made.id),
              { method: "DELETE", headers: headers, credentials: "same-origin" });
            takenBack = removed.ok === true;
          } catch (e) {}
        }
        if (!takenBack) {
          return {
            status: 0,
            message: "This Hub can't limit a token to one server, and the token it made couldn't be taken back: revoke the one named \u201c" + note + "\u201d on its Token page, then paste a token instead.",
          };
        }
        return { status: 0, message: "This Hub can't limit a token to one server. Paste an API token from its Token page instead." };
      }
      if (made && typeof made.token === "string" && made.token !== "") return { token: made.token };
      return { status: response.status, message: "The Hub's answer had no token." };
    } catch (e) {
      return { message: String((e && e.message) || e) };
    }
    """#
}

/// For `.sheet(item:)`: one sheet per Hub server.
extension HubServer: Identifiable {
    var id: String { origin + prefix + scope }
}

/// What the minting script returned.
enum HubTokenResult: Equatable {
    case token(String)
    /// Which request of the script the Hub answered with an error.
    enum Step: String, Equatable {
        /// `GET hub/api/user`: who is signed in.
        case user
        /// `POST hub/api/users/<name>/tokens`: the new token.
        case token
    }

    /// `step` is nil for a failure that isn't a Hub's error answer (the
    /// take-back ones, `fetch` throwing, an unreadable answer).
    case failed(status: Int?, message: String, step: Step? = nil)

    static let genericMessage = "The Hub's answer wasn't what a JupyterHub sends."

    /// Reads the script's result: `callAsyncJavaScript` gives the returned
    /// object as `[String: Any]`, numbers as `NSNumber`.
    static func from(_ jsResult: Any?) -> HubTokenResult {
        guard let dict = jsResult as? [String: Any] else {
            return .failed(status: nil, message: genericMessage)
        }
        if let token = dict["token"] as? String, !token.isEmpty {
            return .token(token)
        }
        let status = (dict["status"] as? NSNumber)?.intValue
        let message = dict["message"] as? String
        if status == nil, message == nil {
            return .failed(status: nil, message: genericMessage)
        }
        let step = (dict["step"] as? String).flatMap(Step.init(rawValue:))
        return .failed(status: status, message: message ?? "", step: step)
    }

    /// What to tell the person about a failure.
    static func failureText(status: Int?, message: String, step: Step? = nil) -> String {
        switch status {
        case 0?:
            return message.isEmpty ? genericMessage : message
        case 401?, 403?:
            // Refusing to say who is signed in is not refusing a token.
            if step == .user { return "The Hub didn't accept this sign-in. Try Again." }
            if status == 403 {
                return "The Hub refused a token for this server. Is it your server, and may you make tokens?"
            }
            return message.isEmpty ? "The Hub answered 401." : "The Hub answered 401: \(message)"
        case 404?:
            return "This doesn't look like a JupyterHub (no /hub/api)."
        case let status?:
            return message.isEmpty ? "The Hub answered \(status)." : "The Hub answered \(status): \(message)"
        case nil:
            return message.isEmpty ? genericMessage : message
        }
    }

    /// `failureText` of a failure; nil for a token.
    var failureText: String? {
        guard case .failed(let status, let message, let step) = self else { return nil }
        return Self.failureText(status: status, message: message, step: step)
    }
}

/// What the sign-in sheet is doing and what to do next, apart from WebKit
/// (`HubSignInController` is only the plumbing): every guard is here so the
/// Mac tests cover it.
struct HubSignInState: Equatable {
    enum Phase: Equatable {
        case loading
        /// A Hub page other than the token page is showing: its sign-in.
        case signingIn
        case minting
        case failed(String)
    }

    /// The apps' App Transport Security allows plain http only to local
    /// addresses, so a web view can't load an http Hub elsewhere.
    static let insecureHubMessage =
        "The app opens only https Hubs, or local addresses, to sign in. Paste an API token from the Hub's Token page instead."

    static let timeoutMessage = "The Hub didn't answer. Try Again, or paste a token."
    /// Seconds a mint may take before `timedOut` fails it.
    static let mintTimeout = 30

    private(set) var phase: Phase = .loading
    /// A mint is in flight: a second `pageFinished` meanwhile starts none.
    private(set) var minting = false
    /// The sheet was cancelled or has its token: nothing more happens.
    private(set) var closed = false
    /// Counts mints, so a late timer or result of an old one is ignored.
    private(set) var generation = 0
    /// The Hub answered a page with an error status (`responseFailed`): the
    /// failure stays on show until Try Again, whatever the page does next.
    private var responseFailure = false

    /// A page finished loading. True: start a mint now (for the generation
    /// in `generation`). False for any other page, while a mint is in
    /// flight, and after close; another page shows the sign-in.
    mutating func pageFinished(isTokenPage: Bool) -> Bool {
        guard !closed, !responseFailure else { return false }
        guard isTokenPage else {
            if !minting { phase = .signingIn }
            return false
        }
        guard !minting else { return false }
        minting = true
        generation += 1
        phase = .minting
        return true
    }

    /// A navigation failed. A cancelled one (a redirect or a new load
    /// replaces it) is not an error; neither is a failure while minting or
    /// after close. `code` is the `NSURLErrorDomain` code, nil for another
    /// domain: App Transport Security refusing a plain http load gets its own
    /// text, since the system's says nothing a person can act on.
    mutating func loadFailed(cancelled: Bool, code: Int?, description: String) {
        guard !cancelled, !closed, !minting else { return }
        if code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            phase = .failed(Self.insecureHubMessage)
        } else {
            phase = .failed(description)
        }
    }

    /// The Hub answered the main frame with an error `status` for `path`
    /// (the page still shows). Fails with where it happened, so a wrong URL
    /// is easy to see. Ignored after close and while minting.
    mutating func responseFailed(status: Int, path: String) {
        guard !closed, !minting else { return }
        responseFailure = true
        phase = .failed(
            "The Hub answered \(status) for \(path). Is the URL the server's /user/<name>/ address?")
    }

    /// The mint of `generation` ended. Returns the token to hand over, once;
    /// nil after close or cancel (`minting` is false then), for a late result
    /// (timed out, or an older mint) and for a failure, which shows its text
    /// and allows Try Again.
    mutating func mintFinished(_ result: HubTokenResult, generation: Int) -> String? {
        guard minting, generation == self.generation else { return nil }
        minting = false
        switch result {
        case .token(let token):
            closed = true
            return token
        case .failed(let status, let message, let step):
            phase = .failed(HubTokenResult.failureText(status: status, message: message, step: step))
            return nil
        }
    }

    /// Cancel, or the sheet going away.
    mutating func cancel() {
        closed = true
        minting = false
    }

    /// Try Again, or the first load: true when the token page should load
    /// again. Refused after close.
    mutating func retry() -> Bool {
        guard !closed else { return false }
        minting = false
        responseFailure = false
        phase = .loading
        return true
    }

    /// The timer of the mint of `generation` fired. True when that mint was
    /// still the one in flight and now failed.
    mutating func timedOut(generation: Int) -> Bool {
        guard minting, generation == self.generation else { return false }
        minting = false
        phase = .failed(Self.timeoutMessage)
        return true
    }
}
