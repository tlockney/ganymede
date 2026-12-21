import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif

// `device.widget` (docs/phase-4.md, part 5): publishes what a widget
// shows (by default from a notebook or other run; with opt-in background
// refresh enabled, also from the widget extension itself with
// `reloadsTimelines: false`). `widget.update` keeps the content per
// notebook and kind in a `WidgetStore` (the App Group's UserDefaults
// suite, which the widget extension reads too) and asks WidgetKit to
// redraw. The app turns it on with `DeviceBridge.addWidgets(_:enabled:)`.

/// A widget's content: what `device.widget.update` sent, checked.
public struct WidgetContent: Codable, Equatable, Sendable {
    /// One row: text, or a number with an optional label and unit.
    public struct Row: Codable, Equatable, Sendable {
        public let text: String?
        public let label: String?
        public let value: Double?
        public let unit: String?
    }

    public static let tints = ["red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink", "brown", "gray"]

    public let title: String?
    public let rows: [Row]
    public let tint: String?
    public let sparkline: [Double]

    /// `widget.update`'s `content`, with the limits the cell checks too.
    init(_ value: Any?) throws {
        func bad(_ why: String) -> DeviceCallError { DeviceCallError("failed", "widget.update: \(why)") }
        guard let content = value as? [String: Any] else { throw bad("content must be an object") }
        func text(_ value: Any?, _ max: Int, _ what: String) throws -> String? {
            guard let value, !(value is NSNull) else { return nil }
            guard let text = value as? String, text.utf16.count <= max else { throw bad("\(what) must be text up to \(max) characters") }
            return text
        }
        func number(_ value: Any?) -> Double? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        title = try text(content["title"], 64, "title")
        let rows = content["rows"] as? [Any] ?? []
        guard content["rows"] == nil || content["rows"] is [Any], rows.count <= 6 else { throw bad("rows must be a list of at most 6") }
        self.rows = try rows.map { item in
            guard let row = item as? [String: Any] else { throw bad("each row is { text } or { label, value, unit }") }
            if row["value"] == nil {
                guard let line = try text(row["text"], 128, "a row's text") else { throw bad("each row is { text } or { label, value, unit }") }
                return Row(text: line, label: nil, value: nil, unit: nil)
            }
            guard let value = number(row["value"]) else { throw bad("a row's value must be a finite number") }
            return Row(text: nil, label: try text(row["label"], 32, "a row's label"), value: value, unit: try text(row["unit"], 32, "a row's unit"))
        }
        tint = try text(content["tint"], 16, "tint")
        if let tint, !Self.tints.contains(tint) { throw bad("tint must be one of \(Self.tints.joined(separator: ", "))") }
        let line = content["sparkline"] as? [Any] ?? []
        guard content["sparkline"] == nil || content["sparkline"] is [Any], line.count <= 64 else { throw bad("sparkline must be at most 64 finite numbers") }
        sparkline = try line.map { guard let n = number($0) else { throw bad("sparkline must be at most 64 finite numbers") }; return n }
    }
}

/// One published widget.
public struct PublishedWidget: Codable, Equatable, Sendable {
    public let notebook: String
    public let kind: String
    public let content: WidgetContent
    public let updated: Date
}

/// Where published widgets live, behind a protocol so tests needn't touch
/// UserDefaults.
@MainActor
public protocol WidgetStore {
    func load() -> [PublishedWidget]
    func save(_ widgets: [PublishedWidget])
    /// Asks the system to redraw widgets that show these.
    func reload()
}

/// The App Group's UserDefaults suite, which the widget extension reads
/// with `UserDefaultsWidgetStore(defaults:)` on the same suite. `widgetKind`
/// is the extension's `Widget` kind to reload. Pass `reloadsTimelines: false`
/// when running inside the widget extension's own timeline provider so a
/// refresh run does not trigger a recursive timeline reload.
@MainActor
public struct UserDefaultsWidgetStore: WidgetStore {
    public let key: String
    public let defaults: UserDefaults
    public let widgetKind: String?
    public let reloadsTimelines: Bool
    private let reloader: (@MainActor () -> Void)?

    public init(
        key: String = "ganymede.device.widgets",
        defaults: UserDefaults = .standard,
        widgetKind: String? = nil,
        reloadsTimelines: Bool = true,
        reloader: (@MainActor () -> Void)? = nil
    ) {
        self.key = key
        self.defaults = defaults
        self.widgetKind = widgetKind
        self.reloadsTimelines = reloadsTimelines
        self.reloader = reloader
    }

    public func load() -> [PublishedWidget] {
        Self.read(defaults, key: key)
    }

    /// What the suite holds, from any thread: for a widget's timeline
    /// provider, which doesn't run on the main actor.
    public nonisolated static func read(_ defaults: UserDefaults, key: String = "ganymede.device.widgets") -> [PublishedWidget] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PublishedWidget].self, from: data)) ?? []
    }

    public func save(_ widgets: [PublishedWidget]) {
        defaults.set(try? JSONEncoder().encode(widgets), forKey: key)
    }

    public func reload() {
        guard reloadsTimelines else { return }
        if let reloader {
            reloader()
            return
        }
        #if canImport(WidgetKit)
        if let widgetKind {
            WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        } else {
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }

    /// Drops published widgets for `notebook` (exact path or any notebook
    /// strictly inside a deleted folder) and reloads timelines when any entry
    /// was removed.
    @discardableResult
    public func remove(notebook: String) -> Int {
        PublishedWidgets(store: self).remove(notebook: notebook)
    }

    /// Moves published widgets for `old` (exact path or any notebook strictly
    /// inside a renamed folder) to `new` and reloads timelines when any entry
    /// moved.
    @discardableResult
    public func move(from old: String, to new: String) -> Int {
        PublishedWidgets(store: self).move(from: old, to: new)
    }

    /// Drops published widgets whose absolute notebook path no longer exists
    /// on disk and reloads timelines when any entry was removed.
    @discardableResult
    public func pruneMissing(fileExists: (String) -> Bool = PublishedWidgets.defaultFileExists) -> Int {
        PublishedWidgets(store: self).pruneMissing(fileExists: fileExists)
    }
}

/// What notebooks published. Instances on one store share it.
@MainActor
public final class PublishedWidgets {
    private let store: WidgetStore
    /// The most a notebook keeps; its oldest go first, so one notebook
    /// can't push out another's.
    static let limit = 16

    public init(store: WidgetStore? = nil) {
        self.store = store ?? UserDefaultsWidgetStore()
    }

    /// Everything published, newest first: for a widget's configuration.
    public var all: [PublishedWidget] { store.load().sorted { $0.updated > $1.updated } }

    public func content(notebook: String, kind: String) -> WidgetContent? {
        store.load().first { $0.notebook == notebook && $0.kind == kind }?.content
    }

    func publish(_ content: WidgetContent, notebook: String, kind: String, at date: Date = Date()) {
        // The same content again changes nothing, and WidgetKit budgets
        // reloads, so a cell updating in a loop doesn't spend them.
        if self.content(notebook: notebook, kind: kind) == content { return }
        let others = store.load().filter { $0.notebook != notebook }
        var own = store.load().filter { $0.notebook == notebook && $0.kind != kind }
        own.append(PublishedWidget(notebook: notebook, kind: kind, content: content, updated: date))
        own.sort { $0.updated > $1.updated }
        store.save((others + own.prefix(Self.limit)).sorted { $0.updated > $1.updated })
        store.reload()
    }

    /// Whether `notebook` is `target` itself or strictly inside `target`
    /// as a folder (requiring a `/` boundary so `/a/foo` never matches
    /// `/a/foobar/x.ipynb`).
    public nonisolated static func path(_ notebook: String, isAtOrUnder target: String) -> Bool {
        let base = trimmed(target)
        guard !base.isEmpty else { return false }
        if notebook == base { return true }
        let prefix = base == "/" ? "/" : base + "/"
        return notebook.hasPrefix(prefix)
    }

    /// The new path for `notebook` when `old` moved to `new` (exact file or
    /// folder with strict `/` boundary), or nil when `notebook` is unaffected.
    public nonisolated static func movedPath(_ notebook: String, from old: String, to new: String) -> String? {
        let oldBase = trimmed(old)
        let newBase = trimmed(new)
        guard !oldBase.isEmpty, !newBase.isEmpty, oldBase != newBase else { return nil }
        if notebook == oldBase { return newBase }
        let prefix = oldBase == "/" ? "/" : oldBase + "/"
        guard notebook.hasPrefix(prefix) else { return nil }
        let suffix = notebook.dropFirst(oldBase == "/" ? 0 : oldBase.count)
        return (newBase == "/" ? "" : newBase) + suffix
    }

    /// Returns false only when `stat` confirms the path does not exist
    /// (`ENOENT` or `ENOTDIR`), so an inaccessible security-scoped folder on
    /// iOS (`EPERM`/`EACCES`) isn't mistakenly pruned.
    public nonisolated static func defaultFileExists(_ path: String) -> Bool {
        var info = stat()
        if stat(path, &info) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }

    private nonisolated static func trimmed(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// A notebook or folder was renamed or moved: its widgets follow.
    /// Returns how many entries moved.
    @discardableResult
    public func move(from old: String, to new: String) -> Int {
        let widgets = store.load()
        var movedCount = 0
        let updated = widgets.map { widget -> PublishedWidget in
            guard let target = Self.movedPath(widget.notebook, from: old, to: new) else { return widget }
            movedCount += 1
            return PublishedWidget(notebook: target, kind: widget.kind, content: widget.content, updated: widget.updated)
        }
        guard movedCount > 0 else { return 0 }
        store.save(updated)
        store.reload()
        return movedCount
    }

    /// Forgets what `notebook` (or any notebook inside a deleted folder)
    /// published. Returns how many entries were removed.
    @discardableResult
    public func remove(notebook: String) -> Int {
        let widgets = store.load()
        let kept = widgets.filter { !Self.path($0.notebook, isAtOrUnder: notebook) }
        let removed = widgets.count - kept.count
        guard removed > 0 else { return 0 }
        store.save(kept)
        store.reload()
        return removed
    }

    /// Forgets everything published, for turning Notebook Widgets off (#494).
    /// Returns how many entries were removed; reloads timelines when any was.
    @discardableResult
    public func removeAll() -> Int {
        let removed = store.load().count
        guard removed > 0 else { return 0 }
        store.save([])
        store.reload()
        return removed
    }

    /// Drops entries whose absolute notebook path no longer exists on disk.
    /// Non-absolute pseudo-paths (such as `shortcuts/foo.ipynb`) are kept.
    /// Returns how many entries were removed.
    @discardableResult
    public func pruneMissing(fileExists: (String) -> Bool = PublishedWidgets.defaultFileExists) -> Int {
        let widgets = store.load()
        let kept = widgets.filter { widget in
            guard widget.notebook.hasPrefix("/") else { return true }
            return fileExists(widget.notebook)
        }
        let removed = widgets.count - kept.count
        guard removed > 0 else { return 0 }
        store.save(kept)
        store.reload()
        return removed
    }
}

extension DeviceBridge {
    /// Turns on `device.widget.update`. No permission: a widget shows only
    /// what the person configured it to. `enabled` is asked on every call
    /// (in the params check, which runs before the handler), so a switch
    /// (the app's Settings) takes effect at once, in kernels already
    /// running; when it says no the call fails `unavailable` and nothing is
    /// kept. It has no default, so a caller can't drop the switch by
    /// accident.
    public func addWidgets(
        _ widgets: PublishedWidgets? = nil, enabled: @escaping @MainActor () -> Bool
    ) {
        let widgets = widgets ?? PublishedWidgets()
        publishedWidgets = widgets
        func off() -> DeviceCallError {
            DeviceCallError("unavailable", "widget.update: Notebook Widgets are off; turn them on in Settings › Device")
        }
        addMethod("widget.update", check: { params in
            guard enabled() else { throw off() }
            _ = try Self.widgetKind(params)
            _ = try WidgetContent(params["content"])
        }, contextHandler: { params, context, reply in
            do {
                guard let notebook = context.notebook else {
                    throw DeviceCallError("denied", "widget.update: the app hasn't said which notebook this kernel runs")
                }
                widgets.publish(try WidgetContent(params["content"]), notebook: notebook, kind: try Self.widgetKind(params))
                reply(.success(NSNull()))
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "widget.update: \(error)")))
            }
            return nil
        })
    }

    static func widgetKind(_ params: [String: Any]) throws -> String {
        guard let kind = params["kind"] as? String, (1...64).contains(kind.utf8.count),
              kind.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) })
        else {
            throw DeviceCallError("failed", "widget.update: kind must be 1 to 64 letters, digits, '.', '_' or '-'")
        }
        return kind
    }
}
