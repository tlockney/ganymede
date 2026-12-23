import Foundation

/// Which ports the in-app server asks for and which it remembers (#1226).
/// The page's origin, and so what the web app stores, includes the port: the
/// usual port is saved once and never replaced, so a launch that finds it
/// taken is a detour and a later one goes back.
enum ServerPorts {
    static let usualKey = "serverPort"
    /// The port last used instead of the usual one, so that a port taken for
    /// a long time still leaves one stable origin meanwhile.
    static let fallbackKey = "serverFallbackPort"

    /// The ports to try, in order; the last is 0, any free port. `current`
    /// is the port of the server a restart replaces, and comes first: the
    /// open windows' pages are on its origin, and moving them mid-run would
    /// lose sight of what they stored there.
    static func candidates(in defaults: UserDefaults, replacing current: Int?) -> [Int] {
        let saved = [usualKey, fallbackKey].map { defaults.integer(forKey: $0) }
        var ports: [Int] = []
        for port in [current ?? 0] + saved where isValid(port) && !ports.contains(port) {
            ports.append(port)
        }
        return ports + [0]
    }

    /// What `open` makes on the first of `ports` it succeeds on, ending with
    /// any free port; the error thrown is that last attempt's.
    static func open<T>(onFirstOf ports: [Int], _ open: (Int) throws -> T) throws -> T {
        for port in ports where port != 0 {
            if let opened = try? open(port) { return opened }
        }
        return try open(0)
    }

    /// Saves what a server listening on `bound` changes.
    static func record(_ bound: Int, in defaults: UserDefaults) {
        guard isValid(bound) else { return }
        let usual = defaults.integer(forKey: usualKey)
        if !isValid(usual) {
            defaults.set(bound, forKey: usualKey)
        } else if bound != usual {
            defaults.set(bound, forKey: fallbackKey)
        }
    }

    private static func isValid(_ port: Int) -> Bool { (1...65535).contains(port) }
}
