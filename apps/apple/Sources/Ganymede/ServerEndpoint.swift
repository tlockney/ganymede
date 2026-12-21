import Foundation

/// A Jupyter or Ganymede server to speak with over HTTP/WebSocket: its base
/// URL (with a trailing slash) and token.
struct ServerEndpoint: Equatable, Sendable {
    let base: URL
    let token: String

    init(base: URL, token: String) {
        var url = base
        if !url.path.hasSuffix("/") {
            url = url.appendingPathComponent("")
        }
        if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.query = nil
            parts.fragment = nil
            url = parts.url ?? url
        }
        self.base = url
        self.token = token
    }

    /// A URL as the server prints it, `http://host:port/base/?token=...`.
    init?(serverURL: URL) {
        guard let parts = URLComponents(url: serverURL, resolvingAgainstBaseURL: false),
              let token = parts.queryItems?.first(where: { $0.name == "token" })?.value
        else { return nil }
        self.init(base: serverURL, token: token)
    }

    /// A URL and token as entered in Settings; nil when the URL is empty
    /// or not http(s).
    init?(string: String, token: String) {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil
        else { return nil }
        self.init(base: url, token: token)
    }

    func url(_ path: String) -> URL {
        base.appendingPathComponent(path)
    }

    /// This server with a connected machine's mount as its root (#855):
    /// the same token, so the app reaches the machine's contents API
    /// through it. Nil for an id the server wouldn't accept, so a path is
    /// never built from it.
    func mounted(machine id: String) -> ServerEndpoint? {
        guard Self.isValidMachineID(id) else { return nil }
        return ServerEndpoint(
            base: base.appendingPathComponent("machines").appendingPathComponent(id, isDirectory: true),
            token: token)
    }

    /// What the server accepts as a machine id: `[A-Za-z0-9_-]{1,64}`.
    /// Shared by `ServerEndpoint` and `Place` so the validator lives in one place.
    static func isValidMachineID(_ id: String) -> Bool {
        guard (1...64).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F || byte == 0x2D
        }
    }

    func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        authorize(&request)
        return request
    }

    /// The header a Ganymede server lets a program in by, without a token,
    /// when it lets this device in by tailnet identity (ganymede#816).
    /// Other servers ignore it.
    static let clientHeader = (name: "Ganymede-Client", value: "Ganymede app")

    /// Adds the token, when there is one, and `clientHeader`.
    func authorize(_ request: inout URLRequest) {
        if !token.isEmpty {
            request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(Self.clientHeader.value, forHTTPHeaderField: Self.clientHeader.name)
    }
}

extension URL {
    private static let maxResolvedSymlinkHops = 16

    /// Returns this file URL with `.`, `..`, and symlinks resolved through the
    /// deepest existing ancestor (including dangling symlinks), so two spellings
    /// of one place (`/var` and `/private/var`) compare equal even for paths
    /// that do not exist yet. Shared by `AppURL.resolvedURL` and
    /// `BackgroundServer.selectPrimaryServer`.
    func resolvedFileURL(
        fileManager: FileManager = .default,
        linksFollowed: Int = 0
    ) -> URL {
        var existing = standardizedFileURL
        var missing: [String] = []
        while existing.path != "/", !fileManager.fileExists(atPath: existing.path) {
            if linksFollowed < Self.maxResolvedSymlinkHops,
               let destination = try? fileManager.destinationOfSymbolicLink(atPath: existing.path)
            {
                let target = destination.hasPrefix("/")
                    ? URL(fileURLWithPath: destination)
                    : existing.deletingLastPathComponent().appendingPathComponent(destination)
                var followed = target.resolvedFileURL(
                    fileManager: fileManager, linksFollowed: linksFollowed + 1
                )
                for name in missing { followed.appendPathComponent(name) }
                return followed
            }
            missing.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for name in missing { resolved.appendPathComponent(name) }
        return resolved
    }
}
