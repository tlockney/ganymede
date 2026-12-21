import Foundation

/// A server's address in the form two spellings of one server share: what
/// `ganymede://open?server=…` is matched against a connected machine's
/// server URL with (#1385).
struct RemoteServerKey: Equatable {
    /// `http` or `https`.
    var scheme: String
    /// Lowercase, without the brackets of an IPv6 literal.
    var host: String
    /// The port written, or the scheme's default (80, 443).
    var port: Int
    /// The server's base URL path: its non-empty segments joined by `/`,
    /// "" for the root. Case matters.
    var basePath: String

    /// The key of the server at `text`, an absolute http(s) URL; nil for
    /// anything else: another scheme, no host, a port that isn't a number
    /// in 1...65535. A query and a fragment are ignored (a saved machine's
    /// URL may carry `?token=`). Userinfo is refused unless
    /// `ignoringUserInfo`, which a saved machine's URL gets, since a link
    /// must not carry credentials.
    static func parse(_ text: String, ignoringUserInfo: Bool = false) -> RemoteServerKey? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let written = parts.host, !written.isEmpty
        else { return nil }
        if !ignoringUserInfo, parts.user != nil || parts.password != nil { return nil }
        // Case and an IPv6 literal's brackets, as This Mac's check reads a host.
        let host = ThisMacServer.normalize(written)
        guard !host.isEmpty else { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        let basePath = parts.path.split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
        return RemoteServerKey(scheme: scheme, host: host, port: port, basePath: basePath)
    }
}

/// What `ganymede://open?server=<server base URL>&notebook=<API path>` asks
/// for (#1385, ganymede#1111): the notebook at `notebook` on the connected
/// machine whose server URL is `server`. `notebook` is the notebook's API path
/// on that server, relative to its root, not a disk path, so it means the
/// same to every client of the server.
///
/// A link is untrusted input, and only ever names a machine the person
/// already connected: it never adds one or changes its credentials.
struct RemoteLink: Equatable {
    /// The server as the link wrote it, trimmed, for messages.
    var server: String
    var key: RemoteServerKey
    /// The API path, without a leading `/`, without empty, `.` or `..`
    /// segments to climb out of the server's root.
    var path: String

    /// Throws `badValue` for an empty `server` and for a `notebook` (this `path`) that is
    /// empty, climbs (`..`, also as `%2e%2e`), uses `\`, has control
    /// characters or more than one leading `/`; `noMachine` for a `server`
    /// that isn't an absolute http(s) URL without userinfo, since no
    /// machine can have that address.
    init(server: String, path: String) throws {
        let name = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AppURLError.badValue("server", server) }
        guard let key = RemoteServerKey.parse(name) else { throw AppURLError.noMachine(name) }
        guard let clean = Self.apiPath(path) else { throw AppURLError.badValue("notebook", path) }
        self.server = name
        self.key = key
        self.path = clean
    }

    /// `text` as an API path: a single leading `/` dropped; nil when what
    /// is left is empty, starts with another `/`, has a `.` or `..`
    /// segment (also percent-encoded), a `\`, or a control character.
    static func apiPath(_ text: String) -> String? {
        var rest = Substring(text)
        if rest.hasPrefix("/") { rest = rest.dropFirst() }
        guard !rest.isEmpty, !rest.hasPrefix("/") else { return nil }
        guard !rest.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !rest.contains("\\"), !rest.lowercased().contains("%5c")
        else { return nil }
        let segments = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { FolderEntry.isDotSegment(String($0)) }) else { return nil }
        // A trailing `/` names a folder: no notebook.
        guard segments.last?.isEmpty == false else { return nil }
        return String(rest)
    }

    /// The machine whose server URL is the link's: the first of `remotes`
    /// in the order the person keeps them. A remote with no server URL
    /// (SSH only, or an SSH tunnel) has no address to match; a stock
    /// Jupyter server (#706) is a remote like any other.
    static func match(_ link: RemoteLink, in remotes: [Remote]) -> Remote? {
        remotes.first { remote in
            remote.hasServer
                && RemoteServerKey.parse(remote.serverURL, ignoringUserInfo: true) == link.key
        }
    }
}

// MARK: Opening

/// Where a matched link opens on iPad and iPhone (#1385): what
/// `ContentView.showMachineNotebook` decides, apart from the views.
struct MachineOpening: Equatable {
    enum Surface: Equatable {
        /// A tab of the machine's place (iPad's tabbed layout).
        case tab
        /// The machine's place switched to, then the notebook opened in its
        /// page (iPhone, and iPad without tabs).
        case page
    }

    var place: Place
    var machineID: String
    /// The notebook's API path, as the machine's page takes it.
    var path: String
    var surface: Surface

    /// Nil for a remote that isn't a machine (no server URL or tunnel).
    static func decide(_ remote: Remote, path: String, tabbed: Bool) -> MachineOpening? {
        guard let place = Place(remote: remote), let id = place.machineID else { return nil }
        return MachineOpening(place: place, machineID: id, path: path, surface: tabbed ? .tab : .page)
    }
}

#if os(macOS)
extension RemoteLink {
    /// The Mac's window or tab for `link`: the matching machine's notebook
    /// (`.machineFile`, path from the machine's root); nil when no machine
    /// matches or the machine's id or path isn't one a target takes.
    static func windowTarget(for link: RemoteLink, in remotes: [Remote]) -> WindowTarget? {
        guard let remote = match(link, in: remotes) else { return nil }
        return WindowTarget.machine(remote.id.uuidString, path: link.path, isFolder: false)
    }
}
#endif
