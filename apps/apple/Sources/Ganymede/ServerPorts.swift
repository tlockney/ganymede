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

    /// The ports to try, in order; the last is 0, any free port.
    static func candidates(in defaults: UserDefaults) -> [Int] {
        var ports: [Int] = []
        for key in [usualKey, fallbackKey] {
            let port = defaults.integer(forKey: key)
            if isValid(port), !ports.contains(port) { ports.append(port) }
        }
        return ports + [0]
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
