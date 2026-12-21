import Foundation
import Observation

/// A server whose kernels reach this device through the remote handler
/// (`registerRemote`), as a mute names it (ganymede-ui#1222): the app's
/// place for a window, such as a machine's id, and what dialogs call it.
public struct RemoteHost: Hashable, Sendable {
    /// What the mute is kept by: every window of the same server shares it.
    public let key: String
    /// The name the mute button and Settings show, such as "mini".
    public let name: String

    public init(key: String, name: String) {
        self.key = key
        self.name = name
    }
}

/// The hosts the person muted for this session (ganymede-ui#1222), one list
/// for the app: every window's bridge reads it, and Settings › Device and a
/// notebook's toolbar unmute from it. In memory only, so the app's next
/// launch starts with none.
///
/// While a host is muted, the remote handler answers its kernels' messages
/// `unavailable` (its `hello` too, so a kernel's announce gets no link), and
/// muting it closes the dialogs its calls have showing or waiting, in every
/// window, answering them `unavailable`.
@MainActor
@Observable
public final class RemoteMutes {
    /// The muted hosts, in the order they were muted.
    public private(set) var hosts: [RemoteHost] = []

    /// The bridges to tell of a mute, held weakly: a window's bridge goes
    /// with its window.
    @ObservationIgnored private var bridges: [WeakBridge] = []

    public init() {}

    public func isMuted(_ key: String) -> Bool {
        hosts.contains { $0.key == key }
    }

    /// The muted host kept by `key`, for a toolbar's "Unmute".
    public func host(_ key: String) -> RemoteHost? {
        hosts.first { $0.key == key }
    }

    /// Mutes `host`, and closes its dialogs in every bridge that listens.
    /// Muting a host already muted does nothing.
    public func mute(_ host: RemoteHost) {
        guard !isMuted(host.key) else { return }
        hosts.append(host)
        bridges.removeAll { $0.bridge == nil }
        for entry in bridges {
            entry.bridge?.remoteMuted(host)
        }
    }

    /// Answers `key`'s kernels again from their next message.
    public func unmute(_ key: String) {
        hosts.removeAll { $0.key == key }
    }

    /// Tells `bridge` of each mute from now on. `DeviceBridge.mutes` calls it.
    func listen(_ bridge: DeviceBridge) {
        bridges.removeAll { $0.bridge == nil || $0.bridge === bridge }
        bridges.append(WeakBridge(bridge: bridge))
    }

    /// What a muted host's calls are answered: `unavailable`, with how to
    /// unmute.
    nonisolated static func message(_ host: RemoteHost) -> String {
        "\(host.name) is muted for this session: this device turns its kernels' device calls away (unmute it from the notebook's toolbar or Settings › Device)"
    }

    private struct WeakBridge {
        weak var bridge: DeviceBridge?
    }
}

/// A dialog's "Mute <host> for This Session" (ganymede-ui#1222): the host,
/// and the list its button adds it to.
struct MuteOffer {
    let host: RemoteHost
    weak var mutes: RemoteMutes?

    @MainActor func mute() {
        mutes?.mute(host)
    }
}

extension Dialog {
    /// The mute button's title, as every platform shows it.
    public static func muteTitle(_ name: String) -> String {
        "Mute \(name) for This Session"
    }
}
