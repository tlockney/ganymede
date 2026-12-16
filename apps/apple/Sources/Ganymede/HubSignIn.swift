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

    /// Whether `url` is Google's sign-in: `https` on `accounts.google.com` or
    /// a subdomain of it, on the default port (none or 443). The host is
    /// matched whole, case-insensitively and with one trailing dot allowed, so
    /// `accounts.google.com.evil.test`, `notaccounts.google.com` and
    /// `google.com` are not. Google refuses to sign anyone in inside a web
    /// view (#1283). Plain http is not matched: the apps' App Transport
    /// Security refuses it, and Google redirects to https, which is.
    static func isGoogleSignIn(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let rawHost = parts.host
        else { return false }
        var host = bareHost(rawHost)
        if host.hasSuffix(".") { host.removeLast() }
        let google = "accounts.google.com"
        guard host == google || host.hasSuffix("." + google) else { return false }
        return parts.port == nil || parts.port == 443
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

    /// Whether a script that sends the person's Hub session to `hub/api/...`
    /// (the delete and the Cancel sweep) may run in the page showing, given
    /// its URL as of the last commit (not a page still loading): only on
    /// the Hub's own origin, else the request would go to another site. Nil
    /// (no page has committed) is no.
    func canRunTokenScript(onPage url: URL?) -> Bool {
        guard let url else { return false }
        return isOnHub(url)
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
    /// find and revoke it. `tag` is short and unique to one sign-in sheet
    /// (`HubSignInController.makeTag()`): every mint of that sheet has this
    /// note, and `mintScript` deletes the sheet's earlier tokens by it.
    static func note(deviceName: String, tag: String) -> String {
        "Ganymede on \(deviceName) (\(tag))"
    }

    /// The JavaScript function both `mintScript` and `sweepScript` start with
    /// (one source, so the two sweeps can't drift): `sweepNote(tokensURL,
    /// headers, note, keepID)` lists `GET tokensURL` and deletes (`DELETE
    /// tokensURL/<id>`) each entry of the answer's `api_tokens` whose `note`
    /// equals `note` exactly and whose `id` is a non-empty string other than
    /// `keepID` (`null` keeps none). Entries that aren't objects, have another
    /// note, or have a missing, empty or non-string `id` (a number, `null`)
    /// are never deleted. Returns `{swept, failed}`: tokens deleted, and
    /// requests that failed (the list answering an error status or throwing,
    /// a delete answering an error or throwing). A delete the Hub answers
    /// with 404 means the token is already gone: neither counted. Never
    /// throws: it is best effort.
    static let sweepFunctionSource = #"""
    const sweepNote = async (tokensURL, headers, note, keepID) => {
      const counts = { swept: 0, failed: 0 };
      try {
        const listed = await fetch(tokensURL, { headers: headers, credentials: "same-origin" });
        const body = listed.ok === true ? await listed.json() : null;
        if (body && Array.isArray(body.api_tokens)) {
          for (const old of body.api_tokens) {
            if (!old || old.note !== note || typeof old.id !== "string" || old.id === "" || old.id === keepID) continue;
            try {
              const removed = await fetch(tokensURL + "/" + encodeURIComponent(old.id),
                { method: "DELETE", headers: headers, credentials: "same-origin" });
              if (removed.ok === true) counts.swept += 1;
              else if (removed.status !== 404) counts.failed += 1;
            } catch (e) {
              counts.failed += 1;
            }
          }
        } else if (listed.ok !== true) {
          counts.failed += 1;
        }
      } catch (e) {
        counts.failed += 1;
      }
      return counts;
    };
    """#

    /// The body of the function `callAsyncJavaScript` runs in the Hub's
    /// token page, in an isolated world. It gets `prefix`, `note` and
    /// `scope` as variables (never interpolated) and returns `{token, user}`
    /// plus `id` when the Hub's answer has one (a non-empty string; `user`
    /// and `id` are what `deleteScript` needs to take the token back), or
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
    ///
    /// After a token that lists the scope is made, the script sweeps
    /// (`sweepFunctionSource`, shared with `sweepScript`): it lists
    /// the user's tokens (`api_tokens` of `GET hub/api/users/<user>/tokens`)
    /// and deletes each one whose `note` equals this mint's `note` exactly and
    /// whose `id` isn't the new token's. An earlier try of the same sheet
    /// (same note) may have made a token whose answer never reached the app;
    /// this takes it back (#1290). Another sheet, another device or a token
    /// the person made by hand has another note and is never touched. The
    /// sweep is best effort: whatever fails in it (the list, an answer of
    /// another shape, a delete) leaves the result as it is, the new token. It
    /// adds `swept` (tokens deleted) and `sweepFailed` (requests that failed)
    /// to the result, for tests and the log. The old-Hub take-back above
    /// doesn't sweep.
    static let mintScript = sweepFunctionSource + "\n" + #"""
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
      if (made && typeof made.token === "string" && made.token !== "") {
        const result = { token: made.token, user: me.name, swept: 0, sweepFailed: 0 };
        if (typeof made.id === "string" && made.id !== "") {
          result.id = made.id;
          // Without the new token's id the sweep could delete it: skip.
          const swept = await sweepNote(
            prefix + "hub/api/users/" + encodeURIComponent(me.name) + "/tokens", headers, note, made.id);
          result.swept = swept.swept;
          result.sweepFailed = swept.failed;
        }
        return result;
      }
      return { status: response.status, message: "The Hub's answer had no token." };
    } catch (e) {
      return { message: String((e && e.message) || e) };
    }
    """#

    /// The body of the function `callAsyncJavaScript` runs in the Hub's token
    /// page, in an isolated world, to delete a token `mintScript` made: the
    /// sheet's way to take back a token that arrived after a Try Again
    /// replaced its mint (#1290). It gets `prefix`, `user` and `id` as
    /// variables (never interpolated) and sends `DELETE
    /// <prefix>hub/api/users/<user>/tokens/<id>`, both names
    /// percent-encoded, with the `_xsrf` cookie in `X-XSRFToken` as
    /// `mintScript` does. Returns `{ok: true}`, or `{ok: false, status}` when
    /// the Hub answered an error (a 404 means the token is already gone, which
    /// the controller counts as done), or `{ok: false}` when the request threw.
    static let deleteScript = #"""
    const cookie = document.cookie.match(/(?:^|;\s*)_xsrf=([^;]*)/);
    const headers = {};
    if (cookie) headers["X-XSRFToken"] = cookie[1];
    try {
      const removed = await fetch(
        prefix + "hub/api/users/" + encodeURIComponent(user) + "/tokens/" + encodeURIComponent(id),
        { method: "DELETE", headers: headers, credentials: "same-origin" });
      if (removed.ok === true) return { ok: true };
      return { ok: false, status: removed.status };
    } catch (e) {
      return { ok: false };
    }
    """#

    /// The body of the function `callAsyncJavaScript` runs in the Hub's token
    /// page, in an isolated world, when the person cancels the sign-in sheet
    /// (#1290): it deletes every token of the sheet that is on the Hub. It
    /// gets `prefix` and `note` as variables (never interpolated), asks `GET
    /// <prefix>hub/api/user` who is signed in, then runs `sweepNote` on that
    /// user's tokens with no id kept: every entry whose `note` equals `note`
    /// exactly goes, as in `mintScript`'s sweep (same function source).
    /// Returns `{ok: true, swept, sweepFailed}`, or `{ok: false, status}`
    /// when the Hub answered an error to the user request, or `{ok: false}`
    /// when it threw or didn't say who is signed in.
    static let sweepScript = sweepFunctionSource + "\n" + #"""
    const cookie = document.cookie.match(/(?:^|;\s*)_xsrf=([^;]*)/);
    const headers = {};
    if (cookie) headers["X-XSRFToken"] = cookie[1];
    try {
      const who = await fetch(prefix + "hub/api/user", { headers: headers, credentials: "same-origin" });
      if (!who.ok) return { ok: false, status: who.status };
      const me = await who.json();
      if (!me || typeof me.name !== "string" || me.name === "") return { ok: false };
      const swept = await sweepNote(
        prefix + "hub/api/users/" + encodeURIComponent(me.name) + "/tokens", headers, note, null);
      return { ok: true, swept: swept.swept, sweepFailed: swept.failed };
    } catch (e) {
      return { ok: false };
    }
    """#
}

/// For `.sheet(item:)`: one sheet per Hub server.
extension HubServer: Identifiable {
    var id: String { origin + prefix + scope }
}

/// What the minting script returned.
enum HubTokenResult: Equatable {
    /// The new token, and what to delete it with: the Hub's id for it and
    /// the user it was made for. Nil when the script's answer had none. (The
    /// script's `swept` and `sweepFailed` counts are not read here: the
    /// controller logs them from the raw answer.)
    case token(String, id: String? = nil, user: String? = nil)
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
    /// object as `[String: Any]`, numbers as `NSNumber`. A token's `id` and
    /// `user` are nil unless they are non-empty strings.
    static func from(_ jsResult: Any?) -> HubTokenResult {
        guard let dict = jsResult as? [String: Any] else {
            return .failed(status: nil, message: genericMessage)
        }
        if let token = dict["token"] as? String, !token.isEmpty {
            return .token(token, id: nonEmptyString(dict["id"]), user: nonEmptyString(dict["user"]))
        }
        let status = (dict["status"] as? NSNumber)?.intValue
        let message = dict["message"] as? String
        if status == nil, message == nil {
            return .failed(status: nil, message: genericMessage)
        }
        let step = (dict["step"] as? String).flatMap(Step.init(rawValue:))
        return .failed(status: status, message: message ?? "", step: step)
    }

    /// `value` when it is a non-empty string, else nil.
    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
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

/// What the delete script (`HubServer.deleteScript`) answered, as the
/// controller logs it: a 404 means the token is already gone (a newer mint's
/// sweep took it), which is as good as deleted.
enum HubDeleteResult: Equatable {
    case done
    /// What to log: the token stays on the Hub's Token page.
    case failed(String)

    /// From the script's value: `{ok: true}` is done, so is `{ok: false,
    /// status: 404}`; any other status, or none, fails.
    static func from(_ value: Any?) -> HubDeleteResult {
        let answer = value as? [String: Any]
        if answer?["ok"] as? Bool == true { return .done }
        let status = (answer?["status"] as? NSNumber)?.intValue
        if status == 404 { return .done }
        return .failed(status.map { "the Hub answered \($0)" } ?? "the request failed")
    }

    /// From the script call throwing.
    static func from(error: Error) -> HubDeleteResult {
        .failed(error.localizedDescription)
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
        /// The main frame went to Google's sign-in, which refuses web views
        /// (#1283): the navigation was cancelled and the sheet sends the
        /// person to the Hub's Token page in their browser instead. Final:
        /// no mint runs after it, and Try Again isn't offered.
        case googleRefused
    }

    /// What the sheet tells the person in `googleRefused`.
    static let googleRefusedMessage =
        "Google doesn't allow signing in inside apps. Open the Hub's Token page in your browser, create a token, then use Paste a Token to paste it into the remote."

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
    /// The generation whose 30-second timer fired and failed it (`timedOut`).
    /// Its token may still arrive: used while the sheet is open and nothing
    /// has replaced that mint. Never cleared: once a Try Again or a new mint
    /// replaces it, `supersededThrough` covers its generation first, and a
    /// later generation never equals it.
    private var timedOutGeneration: Int?
    /// Mints up to this generation were replaced by a newer one (`retry()`
    /// and `pageFinished` set it to the generation then, before a new mint
    /// starts): a token one of them makes late is deleted on the Hub, not
    /// used.
    private var supersededThrough = 0

    /// What to do with the token or failure of a mint that ended.
    enum MintOutcome: Equatable {
        /// Nothing: the sheet is closed, the result is a failure that shows
        /// (or must not replace what shows), or a token that can't be taken
        /// back (the answer had no id or user).
        case none
        /// Hand this token over: the sheet is closed now.
        case use(String)
        /// A token of a mint a Try Again or a newer mint replaced: delete it on the Hub
        /// (`HubServer.deleteScript`) and carry on with the newer mint.
        case discard(id: String, user: String)

        /// The token to delete on the Hub, if any: only `.discard` has one.
        var tokenToDelete: (id: String, user: String)? {
            guard case .discard(let id, let user) = self else { return nil }
            return (id, user)
        }
    }

    /// Whether Cancel sweeps the sheet's tokens (`HubServer.sweepScript`),
    /// asked before `cancel()`: the sheet isn't closed (a token handed over
    /// was swept by its mint, and a second Cancel has nothing to add), at
    /// least one mint started (else the sheet made no token), and the page
    /// showing is on the Hub (`HubServer.canRunTokenScript`).
    func sweepsOnCancel(onHub: Bool) -> Bool {
        !closed && generation > 0 && onHub
    }

    /// Whether Cancel stops the web view's loading. Not while a sweep runs
    /// (a second Cancel, the sheet going away): the sweep relies on nothing
    /// but the web view staying alive, so it is left alone.
    static func stopsLoadingOnCancel(sweepRunning: Bool) -> Bool {
        !sweepRunning
    }

    /// The web view's main frame or a subframe is about to navigate to `url`:
    /// true to let it, false to cancel it. Only a main-frame navigation to
    /// Google's sign-in (`HubServer.isGoogleSignIn`) is refused: the
    /// sheet then shows `googleRefused`, the mint in flight (if any) is
    /// replaced, so a token it makes late is deleted on the Hub, not used,
    /// and nothing mints afterwards (`pageFinished`). A subframe (an iframe
    /// on a Hub page) to Google is allowed, and after close everything is.
    mutating func navigationAllowed(to url: URL, isMainFrame: Bool) -> Bool {
        guard isMainFrame, !closed, HubServer.isGoogleSignIn(url) else { return true }
        supersededThrough = generation
        minting = false
        phase = .googleRefused
        return false
    }

    /// A page finished loading. True: start a mint now (for the generation
    /// in `generation`), which replaces the mints before it: a token one of
    /// them makes late is deleted, not used (the token page can load again
    /// by itself after a timeout, a refresh or the Hub's own Token link,
    /// without a Try Again). False for any other page, while a mint is in
    /// flight, and after close; another page shows the sign-in.
    mutating func pageFinished(isTokenPage: Bool) -> Bool {
        guard !closed, !responseFailure, phase != .googleRefused else { return false }
        guard isTokenPage else {
            if !minting { phase = .signingIn }
            return false
        }
        guard !minting else { return false }
        supersededThrough = generation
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
        guard !cancelled, !closed, !minting, phase != .googleRefused else { return }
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
        guard !closed, !minting, phase != .googleRefused else { return }
        responseFailure = true
        phase = .failed(
            "The Hub answered \(status) for \(path). Is the URL the server's /user/<name>/ address?")
    }

    /// The mint of `generation` ended; says what to do with its result. In
    /// order:
    /// - after close or cancel (`closed`): `.none`, whatever the result: a
    ///   token made now stays on the Hub for the person to revoke;
    /// - a mint a Try Again or a newer mint replaced (`generation <= supersededThrough`): a
    ///   token with an id and a user is `.discard`ed (deleted on the Hub), one
    ///   without is `.none`, a failure is `.none`; the newer mint is not
    ///   touched;
    /// - the mint in flight: a token closes the sheet and is `.use`d, a
    ///   failure shows its text and allows Try Again, with `.none`;
    /// - the mint that timed out, with no Try Again since: a token closes the
    ///   sheet and is `.use`d (the Hub answered after the app stopped
    ///   waiting; the token is good), a failure is `.none` and the timeout
    ///   text stays;
    /// - any other: `.none`.
    /// A token is used at most once, since `.use` closes the sheet.
    mutating func mintFinished(_ result: HubTokenResult, generation: Int) -> MintOutcome {
        guard !closed else { return .none }
        if generation <= supersededThrough {
            guard case .token(_, let id?, let user?) = result else { return .none }
            return .discard(id: id, user: user)
        }
        guard generation == self.generation else { return .none }
        let inFlight = minting
        guard inFlight || timedOutGeneration == generation else { return .none }
        minting = false
        switch result {
        case .token(let token, _, _):
            closed = true
            return .use(token)
        case .failed(let status, let message, let step):
            // A late failure leaves the timeout text on show.
            if inFlight {
                phase = .failed(HubTokenResult.failureText(status: status, message: message, step: step))
            }
            return .none
        }
    }

    /// Cancel, or the sheet going away.
    mutating func cancel() {
        closed = true
        minting = false
    }

    /// Try Again, or the first load: true when the token page should load
    /// again. Refused after close. Replaces the mint in flight or timed out
    /// (`supersededThrough`): a token it makes later is deleted
    /// (`mintFinished`), not used.
    mutating func retry() -> Bool {
        guard !closed else { return false }
        supersededThrough = generation
        minting = false
        responseFailure = false
        phase = .loading
        return true
    }

    /// The timer of the mint of `generation` fired. True when that mint was
    /// still the one in flight and now failed; its token is still used if it
    /// arrives before a Try Again (`mintFinished`).
    mutating func timedOut(generation: Int) -> Bool {
        guard minting, generation == self.generation else { return false }
        minting = false
        timedOutGeneration = generation
        phase = .failed(Self.timeoutMessage)
        return true
    }
}
