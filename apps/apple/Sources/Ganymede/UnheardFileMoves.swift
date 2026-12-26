import Foundation
import WebKit

/// A rename, move or trash made in the Mac sidebar that no page has said it
/// applied (#1232).
struct UnheardFileMove: Codable, Equatable {
    /// A UUID. Pages apply a move with one id once, and confirm it by it.
    var id: String
    var place: Place
    /// The root folder of this Mac's own server when the move was made, whose
    /// paths these are; nil for the app's own server.
    var root: String?
    var from: String
    /// Nil for a trash.
    var to: String?
    /// When, in whole ms, as the page takes it.
    var atMs: Int64

    init(place: Place, root: String?, from: String, to: String?, at: Date) {
        self.id = UUID().uuidString
        self.place = place
        self.root = root
        self.from = from
        self.to = to
        self.atMs = Int64(at.timeIntervalSince1970 * 1000)
    }
}

/// The sidebar moves no page has confirmed, in the order made and kept across
/// a quit (#1232). Every page load of a server gets all of its moves.
@MainActor
final class UnheardFileMoves {
    static let shared = UnheardFileMoves(defaults: UITestHarness.defaults)

    static let defaultsKey = "unheardFileMoves"
    /// Past this the oldest go: a server whose page is never opened again
    /// would otherwise collect them for good.
    static let limit = 500

    private let defaults: UserDefaults
    private var entries: [UnheardFileMove]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([UnheardFileMove].self, from: $0) } ?? []
    }

    /// Keeps a move of `place`'s files and answers its id. Nil, keeping
    /// nothing, for a machine's, whose page is never told of one
    /// (`PageModel.fileMoved`), and when the path didn't change.
    @discardableResult
    func record(place: Place, root: String?, from: String, to: String?, at: Date) -> String? {
        guard place.indexesLocally, from != to else { return nil }
        let move = UnheardFileMove(
            place: place, root: place.isThisMac ? root : nil, from: from, to: to, at: at)
        entries.append(move)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        save()
        return move.id
    }

    /// The moves for `place`'s page to apply. `root` is this Mac's own
    /// server's folder now: a move made under another meant other files, so
    /// it goes, and while the folder isn't known there are none.
    func moves(for place: Place, root: String?) -> [UnheardFileMove] {
        guard place.indexesLocally else { return [] }
        if place.isThisMac {
            guard let root else { return [] }
            let count = entries.count
            entries.removeAll { $0.place == place && $0.root != root }
            if entries.count != count { save() }
        }
        return entries.filter { $0.place == place }
    }

    /// A page on `port` applied the moves with these ids: they go. Any page
    /// given an id may confirm it, also one whose window has since lost this
    /// Mac's trust. One on another port than the usual moved only what that
    /// port's pages keep (`ServerPorts`), so the moves stay for the usual one.
    func heard(_ ids: [String], onPort port: Int?) {
        guard !entries.isEmpty, port == defaults.integer(forKey: ServerPorts.usualKey) else { return }
        let heard = Set(ids)
        let count = entries.count
        entries.removeAll { heard.contains($0.id) }
        if entries.count != count { save() }
    }

    private func save() {
        // Strings and whole numbers always encode.
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// One move as the page reads it.
private struct PageMove: Encodable {
    var move: UnheardFileMove

    enum CodingKeys: String, CodingKey {
        case id, from, to, at
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(move.id, forKey: .id)
        try fields.encode(move.from, forKey: .from)
        // `encode`, not `encodeIfPresent`: a trash says `"to": null`.
        try fields.encode(move.to, forKey: .to)
        try fields.encode(move.atMs, forKey: .at)
    }
}

extension Array where Element == UnheardFileMove {
    /// `window.ganymedeUnheardMoves`. A global, not a URL parameter, which a
    /// link in a notebook's output can choose (#1224).
    var pageScriptSource: String {
        PageScripts.globalSource("ganymedeUnheardMoves", map { PageMove(move: $0) })
    }

    @MainActor
    var pageScript: WKUserScript {
        WKUserScript(source: pageScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
