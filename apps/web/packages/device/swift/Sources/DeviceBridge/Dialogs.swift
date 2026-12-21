import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// `device.ui.*`: dialogs a cell shows over the notebook and waits on
// (docs/protocol.md, "Dialogs"). The bridge parses each call into a
// `Dialog`, a `DialogQueue` shows one at a time through a
// `DialogPresenter`, and the person's answer becomes the reply.

/// The view whose window a dialog belongs on: the kernel web view of the
/// notebook whose cell asked.
#if os(macOS)
public typealias DialogHost = NSView
#else
public typealias DialogHost = UIView
#endif

public enum DateMode: String, Sendable {
    case date, time, datetime
}

/// A file a cell hands to `share` or `preview`: the name it is shown and
/// saved under, and its bytes.
public struct NamedFile: Equatable, Sendable {
    public let name: String
    public let data: Data
    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

/// One dialog, as a cell asked for it. `share` and `preview` are sheets
/// too, so they queue with the rest.
public enum Dialog: Equatable, Sendable {
    case alert(title: String?, message: String)
    case confirm(title: String?, message: String, destructive: Bool, okLabel: String?)
    case prompt(title: String?, message: String, placeholder: String?, defaultValue: String?, secure: Bool)
    case actionSheet(title: String, message: String?, options: [String], cancel: String?, destructive: Int?)
    case pickDate(title: String?, mode: DateMode, value: Date?, min: Date?, max: Date?)
    case share(text: String?, url: URL?, files: [NamedFile])
    case preview(files: [NamedFile])
    /// `files.pick`: `types` are type identifiers, empty for anything.
    case pickFiles(types: [String], multiple: Bool)
    case exportFile(NamedFile)
    /// `photos.pick`: `limit` 0 for no limit.
    case pickPhotos(limit: Int)
    /// `camera.capture`: the system camera, for one photo.
    case capturePhoto
    /// `folders.pick`: a folder, for reading, or for writing too.
    case pickFolder(write: Bool)
    /// The confirm a machine's `clipboard.readText` and `clipboard.readImage`
    /// show before the read (#877): the clipboard leaves this device for
    /// another computer, whose notebook other people can write. It has no
    /// text of the cell's, so its words are the app's, naming the asker the
    /// remote handler was given.
    case clipboardRead
    /// A secret read prompt for an unsaved secret (docs/secrets.md): shows a
    /// secure text field alongside action buttons (e.g. "Save and Allow Once",
    /// "Save and Always Allow", "Don't Allow") so the person can enter a
    /// credential without it passing through cell source or output.
    case secretPrompt(title: String, message: String, placeholder: String?, options: [String], cancel: String?, destructive: Int?)

    /// Why a dialog call's params were refused. Its description is the
    /// reply's message.
    public struct ParamsError: Error, CustomStringConvertible {
        public let description: String
    }

    /// The dialog a `ui.*` call asks for.
    public init(method: String, params: [String: Any]) throws {
        func text(_ key: String) -> String? { params[key] as? String }
        func need(_ key: String) throws -> String {
            guard let value = text(key) else { throw ParamsError(description: "\(method) needs a \(key) string") }
            return value
        }
        func date(_ key: String) throws -> Date? {
            guard let value = params[key], !(value is NSNull) else { return nil }
            guard let text = value as? String, let date = Self.parseDate(text) else {
                throw ParamsError(description: "\(method): \(key) must be an ISO 8601 date")
            }
            return date
        }
        switch method {
        case "ui.alert":
            self = .alert(title: text("title"), message: try need("message"))
        case "ui.confirm":
            self = .confirm(
                title: text("title"), message: try need("message"),
                destructive: params["destructive"] as? Bool ?? false, okLabel: text("okLabel")
            )
        case "ui.prompt":
            self = .prompt(
                title: text("title"), message: try need("message"), placeholder: text("placeholder"),
                defaultValue: text("defaultValue"), secure: params["secure"] as? Bool ?? false
            )
        case "ui.actionSheet":
            guard let options = params["options"] as? [String], !options.isEmpty else {
                throw ParamsError(description: "ui.actionSheet needs a non-empty options array of strings")
            }
            self = .actionSheet(
                title: try need("title"), message: text("message"), options: options,
                cancel: text("cancel"), destructive: Self.index(params["destructive"])
            )
        case "ui.pickDate":
            guard let mode = DateMode(rawValue: text("mode") ?? "datetime") else {
                throw ParamsError(description: "ui.pickDate takes a mode of date, time or datetime")
            }
            self = .pickDate(title: text("title"), mode: mode, value: try date("value"), min: try date("min"), max: try date("max"))
        case "share":
            var url: URL?
            if let text = text("url") {
                // The schemes openURL allows: a file: URL would put a file
                // from the app's container on the sheet.
                guard let parsed = URL(string: text), let scheme = parsed.scheme?.lowercased(),
                    DeviceBridge.urlSchemes.contains(scheme)
                else {
                    throw ParamsError(description: "share: url must be http, https or mailto")
                }
                url = parsed
            }
            let files = try Self.files(method, params["files"] ?? [Any]())
            guard text("text") != nil || url != nil || !files.isEmpty else {
                throw ParamsError(description: "share needs text, a url or files")
            }
            self = .share(text: text("text"), url: url, files: files)
        case "preview":
            let files = try Self.files(method, params["files"] ?? [Any]())
            guard !files.isEmpty else { throw ParamsError(description: "preview needs at least one file") }
            self = .preview(files: files)
        case "files.pick":
            var types: [String] = []
            if let value = params["types"], !(value is NSNull) {
                guard let list = value as? [String] else {
                    throw ParamsError(description: "files.pick: types must be an array of strings")
                }
                types = try list.map { text in
                    guard let type = Self.contentType(text) else {
                        throw ParamsError(description: "files.pick: \(text) isn't a MIME type or extension this device knows")
                    }
                    return type.identifier
                }
            }
            self = .pickFiles(types: types, multiple: params["multiple"] as? Bool ?? false)
        case "files.export":
            guard let name = text("name"), NamedFile.isPlainName(name) else {
                throw ParamsError(description: "files.export needs a plain file name (no slashes)")
            }
            do {
                self = .exportFile(NamedFile(name: name, data: try DeviceBridge.bytes(params["data"])))
            } catch {
                throw ParamsError(description: "files.export: \(error)")
            }
        case "photos.pick":
            guard let limit = Self.index(params["limit"] ?? 1), limit >= 0 else {
                throw ParamsError(description: "photos.pick: limit must be a whole number, 0 for no limit")
            }
            self = .pickPhotos(limit: limit)
        case "camera.capture":
            self = .capturePhoto
        case "folders.pick":
            var write = false
            if let value = params["write"], !(value is NSNull) {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw ParamsError(description: "folders.pick: write must be true or false")
                }
                write = flag.boolValue
            }
            self = .pickFolder(write: write)
        default:
            throw ParamsError(description: "\(method) isn't a dialog")
        }
    }

    /// The reply's `result` for the person's answer: `null` for an alert
    /// and for any dismissal, `false` for a dismissed confirm.
    public func result(_ answer: DialogResult) -> Any {
        switch (self, answer) {
        case (.confirm, .confirmed):
            return true
        case (.confirm, _):
            return false
        case let (.prompt, .text(text)):
            return text
        case let (.actionSheet(_, _, options, _, _), .option(index)) where options.indices.contains(index):
            return index
        case let (.pickDate, .date(date)):
            return Self.formatDate(date)
        case (.share, .shared):
            return true
        case (.share, _):
            return false
        case let (.pickFiles, .files(files)), let (.pickPhotos, .files(files)):
            return files.map { ["name": $0.name, "type": $0.type, "data": ["base64": $0.data.base64EncodedString()]] }
        case (.pickFiles, _), (.pickPhotos, _):
            return [Any]()
        case (.exportFile, .saved):
            return true
        case (.exportFile, _):
            return false
        case let (.capturePhoto, .photo(jpeg)):
            return ["base64": jpeg.base64EncodedString()]
        default:
            return NSNull()
        }
    }

    /// `[{ name, data: { base64 } }]`, each name a plain file name, all
    /// the bytes together within the binary limit.
    private static func files(_ method: String, _ value: Any) throws -> [NamedFile] {
        guard let list = value as? [Any] else {
            throw ParamsError(description: "\(method): files must be an array")
        }
        var files: [NamedFile] = []
        var total = 0
        for item in list {
            guard let object = item as? [String: Any], let name = object["name"] as? String,
                  NamedFile.isPlainName(name)
            else {
                throw ParamsError(description: "\(method): each file needs a plain file name (no slashes)")
            }
            let data: Data
            do {
                data = try DeviceBridge.bytes(object["data"])
            } catch {
                throw ParamsError(description: "\(method): \(name): \(error)")
            }
            total += data.count
            guard total <= DeviceBridge.maxBinaryBytes else {
                throw ParamsError(description: "\(method): files together are limited to \(DeviceBridge.maxBinaryBytes) bytes")
            }
            files.append(NamedFile(name: name, data: data))
        }
        return files
    }

    /// The type a `files.pick` type names: a MIME type, a wildcard such as
    /// `image/*`, or an extension with or without its dot.
    public static func contentType(_ text: String) -> UTType? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let text = trimmed.lowercased()
        switch text {
        case "*/*", "*": return .item
        case "image/*": return .image
        case "audio/*": return .audio
        case "video/*": return .movie
        case "text/*": return .text
        case "font/*": return .font
        case "model/*": return .threeDContent
        case "message/*": return .message
        case "application/*": return .data
        default: break
        }
        // A type identifier such as `public.json` or `com.adobe.pdf`.
        if !text.hasPrefix("."), !text.contains("/"), text.contains("."),
            let type = UTType(trimmed), !type.isDynamic
        {
            return type
        }
        // An unknown MIME type would match no file; an unknown extension
        // still matches files with that extension.
        if text.contains("/") { return UTType(mimeType: text).flatMap { $0.isDynamic ? nil : $0 } }
        let ext = text.hasPrefix(".") ? String(text.dropFirst()) : text
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }

    /// A whole number, not a boolean, which WebKit also hands over as an
    /// NSNumber.
    private static func index(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: n.doubleValue)
    }

    /// Reads what `Date.prototype.toISOString` writes, with or without
    /// fractional seconds.
    static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// The line a dialog from a machine's kernel starts with (#877), so the
    /// person knows the call crossed from another computer: "A cell on mini
    /// asks to use this device."
    static func askLine(_ asker: String) -> String {
        "A cell on \(asker) asks to use this device."
    }

    /// A dialog's words as a presenter shows them: a title, in bold, above
    /// the message, either one alone.
    struct Words: Equatable {
        let title: String?
        let message: String?
    }

    /// The words a dialog shows, with the asker's line when a machine
    /// asked (#877). The line comes first: above the cell's own words, as
    /// the title when the dialog has no title of its own, or under
    /// `standIn`, the presenter's own title for a dialog with neither (a
    /// date or time picker has no message of the cell's). A stand-in is
    /// for an asker's line: with nobody to name, a dialog with no title of
    /// its own keeps none, as it did before #877.
    static func words(title: String?, message: String?, asker: String?, standIn: String? = nil) -> Words {
        guard let asker else { return Words(title: title, message: message) }
        let heading = title ?? standIn
        let line = askLine(asker)
        guard let message, !message.isEmpty else {
            return heading.map { Words(title: $0, message: line) } ?? Words(title: line, message: nil)
        }
        guard let heading else { return Words(title: line, message: message) }
        return Words(title: heading, message: line + "\n\n" + message)
    }

    /// The title a presenter gives a date or time picker the cell gave no
    /// title of its own (#877): "Choose a date" or "Choose a time".
    static func pickerTitle(_ mode: DateMode) -> String {
        mode == .time ? "Choose a time" : "Choose a date"
    }

    /// What a picker, the share sheet, the save panel or the preview sheet
    /// does with this device, as the confirm before one says it (#877):
    /// what it takes or writes leaves here for another computer. Nil for a
    /// dialog that only asks the person.
    var takesFromThisDevice: String? {
        switch self {
        case .share: return "to share"
        case .preview: return "to show a preview"
        case .pickFiles: return "to pick files"
        case .exportFile: return "to save a file"
        case .pickPhotos: return "to pick photos"
        default: return nil
        }
    }

    /// The confirm a machine's call shows before one of those (#877): the
    /// ask line and what it wants, with Continue and Cancel. Nil when no
    /// machine asked, or for a dialog that shows as it always did.
    func consent(asker: String?) -> Dialog? {
        guard let asker, let wants = takesFromThisDevice else { return nil }
        return .confirm(
            title: nil, message: "\(Self.askLine(asker)) It wants \(wants).",
            destructive: false, okLabel: "Continue")
    }

    /// The clipboard read confirm's words (#877): who is reading, and that
    /// it is the person's clipboard.
    static func clipboardAsk(_ asker: String?) -> String {
        asker.map { "\($0) asks to read your clipboard." } ?? "A cell asks to read your clipboard."
    }
}

/// What the person did with a dialog.
public enum DialogResult: Equatable, Sendable {
    /// Cancel, Escape, or a swipe down: not an error.
    case dismissed
    /// An alert's OK.
    case ok
    /// A confirm's confirming button.
    case confirmed
    case text(String)
    case option(Int)
    /// An option chosen on a dialog that also carries a text field (such as
    /// `Dialog.secretPrompt`).
    case optionText(Int, String)
    case date(Date)
    /// The share sheet's person picked where to send the items.
    case shared
    /// Files a picker handed over.
    case files([PickedFile])
    /// The save panel's file was written.
    case saved
    /// The camera's photo, as JPEG within the binary limit.
    case photo(Data)
    /// The folder a folder picker handed over.
    case folder(URL)
    /// The person answered, but the answer couldn't be handed over, such
    /// as picked files over the binary limit. The call fails `failed`.
    case failed(String)
    /// "Mute <host> for This Session" (ganymede-ui#1222): the call fails
    /// `unavailable`, and the host is muted. A dialog shown with no mute
    /// treats it as `dismissed`.
    case muted
}

/// A file a picker handed over: its name, MIME type (empty when unknown)
/// and bytes.
public struct PickedFile: Equatable, Sendable {
    public let name: String
    public let type: String
    public let data: Data
    public init(name: String, type: String, data: Data) {
        self.name = name
        self.type = type
        self.data = data
    }
}

/// Shows dialogs, behind a protocol so tests needn't show any.
@MainActor
public protocol DialogPresenter {
    /// Shows `dialog` and calls `done` once with the person's answer, after
    /// the dialog has gone from the screen. The closure it returns closes
    /// the dialog without an answer and calls its argument once the dialog
    /// has gone; `done` may still be called then, and is ignored. The next
    /// dialog shows only after one of the two, so it never lands on a
    /// dialog still animating out. Throws when there is nowhere to show
    /// it, such as no window. `host` is the view of the page that asked,
    /// when known; the dialog shows on its window. `asker`, when given, is
    /// the machine the asking kernel runs on (#877): the dialog says so,
    /// above the cell's own words, so a dialog never looks like this
    /// device's own.
    func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close
    /// As `present(_:asker:on:done:)`, with `mute`, when given, the name of
    /// the host a "Mute <host> for This Session" button mutes
    /// (ganymede-ui#1222): the button answers `.muted`. A presenter that
    /// shows no such button needn't implement it.
    func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close
}

extension DialogPresenter {
    public func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close {
        try present(dialog, asker: asker, on: host, done: done)
    }
}

/// Closes a dialog, then calls its argument once the dialog has gone.
public typealias Close = (_ gone: @escaping () -> Void) -> Void

/// One dialog at a time: a second call waits for the first to close, in
/// the order the calls came. A cancel closes the one it names, or takes
/// it off the queue.
@MainActor
final class DialogQueue {
    enum Outcome {
        /// The reply's result, and the person's answer as the presenter gave it.
        case answered(Any, DialogResult)
        case cancelled
        case failed(String, String)
    }

    private struct Waiting {
        let id: Int
        let dialog: Dialog
        /// The machine the asking kernel runs on, when it isn't this device's.
        let asker: String?
        /// The person already gave the consent this call's dialog takes
        /// before it shows (#877).
        var consented = false
        weak var host: DialogHost?
        /// The remote host the dialog can mute, when a remote kernel asked
        /// and the bridge has mutes (ganymede-ui#1222).
        var mute: MuteOffer?
        let reply: (Outcome) -> Void
    }

    /// The dialog on screen or still going away; compared by identity, so
    /// a late answer for one already closed is dropped.
    private final class Showing {
        let id: Int
        /// The host the dialog's call came from, for a mute's drop.
        var muteKey: String?
        let reply: (Outcome) -> Void
        var close: Close?
        /// Answered or cancelled; it may still be on screen.
        var ended = false
        /// The call whose dialog shows once this one, a machine's consent,
        /// is given (#877).
        var then: Waiting?
        init(id: Int, reply: @escaping (Outcome) -> Void) {
            self.id = id
            self.reply = reply
        }
    }

    private let presenter: DialogPresenter
    private var waiting: [Waiting] = []
    private var showing: Showing?

    init(presenter: DialogPresenter) {
        self.presenter = presenter
    }

    func show(
        _ dialog: Dialog, asker: String? = nil, mute: MuteOffer? = nil, id: Int, on host: DialogHost?,
        reply: @escaping (Outcome) -> Void
    ) {
        waiting.append(Waiting(id: id, dialog: dialog, asker: asker, host: host, mute: mute, reply: reply))
        next()
    }

    func cancel(_ id: Int) {
        if let current = showing, current.id == id, !current.ended {
            end(current)
        } else if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).reply(.cancelled)
        }
    }

    /// Cancels the calls whose id `matches`, showing or waiting.
    func drop(_ matches: (Int) -> Bool) {
        let dropped = waiting.filter { matches($0.id) }
        waiting.removeAll { matches($0.id) }
        if let current = showing, !current.ended, matches(current.id) {
            end(current)
        }
        for call in dropped {
            call.reply(.cancelled)
        }
    }

    /// Closes the dialogs of `host`'s calls, showing or waiting, answering
    /// each `unavailable`: the host was muted (ganymede-ui#1222).
    func dropMuted(_ host: RemoteHost) {
        let outcome = Outcome.failed("unavailable", RemoteMutes.message(host))
        let dropped = waiting.filter { $0.mute?.host.key == host.key }
        waiting.removeAll { $0.mute?.host.key == host.key }
        if let current = showing, !current.ended, current.muteKey == host.key {
            end(current, outcome)
        }
        for call in dropped {
            call.reply(outcome)
        }
    }

    private func next() {
        guard showing == nil, !waiting.isEmpty else { return }
        let call = waiting.removeFirst()
        // A picker, the share sheet, the save panel or the preview sheet
        // takes what it read or wrote to the kernel's machine, so the
        // person is asked first (#877).
        let consent = call.consented ? nil : call.dialog.consent(asker: call.asker)
        let current = Showing(id: call.id, reply: call.reply)
        current.muteKey = call.mute?.host.key
        current.then = consent == nil ? nil : call
        showing = current
        do {
            // The confirm's words name the machine already; the panel that
            // follows carries the asker again, for its own message (#877).
            let asker = consent == nil ? call.asker : nil
            let close = try presenter.present(
                consent ?? call.dialog, asker: asker, mute: call.mute?.host.name, on: call.host
            ) { [weak self] answer in
                guard let self else { return }
                if answer == .muted, let mute = call.mute {
                    self.muted(current, mute)
                } else if case let .failed(message) = answer {
                    self.finish(current, .failed("failed", message))
                } else if consent == nil {
                    self.finish(current, .answered(call.dialog.result(answer), answer))
                } else if answer == .confirmed {
                    self.proceed(current)
                } else {
                    // Cancel answers as the picker's own cancel does.
                    self.finish(current, .answered(call.dialog.result(.dismissed), .dismissed))
                }
            }
            current.close = close
        } catch let error as DialogFailed {
            finish(current, .failed("failed", "\(error)"))
        } catch {
            finish(current, .failed("unavailable", "\(error)"))
        }
    }

    /// The person muted the host from this dialog, which has gone: its call
    /// answers `unavailable`, then the mute closes the host's other dialogs,
    /// here and in other windows, before the next one may show.
    private func muted(_ current: Showing, _ mute: MuteOffer) {
        guard showing === current, !current.ended else { return }
        current.ended = true
        current.then = nil
        current.reply(.failed("unavailable", RemoteMutes.message(mute.host)))
        mute.mute()
        gone(current)
    }

    /// The consent was given: the call's own dialog shows next, and the
    /// call answers only once that one does.
    private func proceed(_ current: Showing) {
        guard showing === current, !current.ended else { return }
        current.ended = true
        if var then = current.then {
            // Its consent is given: the dialog it stood for shows now,
            // without asking again.
            then.consented = true
            current.then = nil
            waiting.insert(then, at: 0)
        }
        gone(current)
    }

    /// Cancels the dialog showing: the call answers now, and the next
    /// dialog waits until this one has gone.
    private func end(_ current: Showing, _ outcome: Outcome = .cancelled) {
        current.ended = true
        current.reply(outcome)
        // A cancelled consent takes the dialog it stood for with it.
        current.then = nil
        if let close = current.close {
            close { [weak self] in self?.gone(current) }
        } else {
            gone(current)
        }
    }

    /// An answer: the presenter calls `done` once the dialog has gone.
    private func finish(_ current: Showing, _ outcome: Outcome) {
        guard showing === current, !current.ended else { return }
        current.ended = true
        current.reply(outcome)
        current.then = nil
        gone(current)
    }

    private func gone(_ current: Showing) {
        guard showing === current else { return }
        showing = nil
        next()
    }
}

/// Why a presenter couldn't show a dialog; the call fails `unavailable`.
public struct DialogUnavailable: Error, CustomStringConvertible {
    public let description: String
    public init(description: String) { self.description = description }
}

/// A dialog that couldn't be shown for a reason other than the device:
/// its call fails `failed`, not `unavailable`.
public struct DialogFailed: Error, CustomStringConvertible {
    public let description: String
    public init(description: String) { self.description = description }
}

#if os(macOS)

/// `NSAlert` sheets on the asking window (or the front window without one).
@MainActor
public struct SystemDialogPresenter: DialogPresenter {
    public init() {}

    static func targetWindow(for host: DialogHost?) -> NSWindow? {
        targetWindow(
            for: host,
            keyWindow: NSApp?.keyWindow,
            mainWindow: NSApp?.mainWindow,
            orderedWindows: NSApp?.orderedWindows ?? [],
            windows: NSApp?.windows ?? []
        )
    }

    static func targetWindow(
        for host: DialogHost?,
        keyWindow: NSWindow?,
        mainWindow: NSWindow?,
        orderedWindows: [NSWindow],
        windows: [NSWindow]
    ) -> NSWindow? {
        if let window = host?.window, window.alphaValue > 0 { return window }
        let canHost: (NSWindow) -> Bool = { $0.isVisible && $0.alphaValue > 0 }
        let candidate = [keyWindow, mainWindow].compactMap { $0 }.first(where: canHost)
            ?? orderedWindows.first(where: { canHost($0) && $0.canBecomeMain })
            ?? orderedWindows.first(where: canHost)
            ?? windows.first(where: canHost)
        return candidate?.tabGroup?.selectedWindow ?? candidate
    }

    public func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close {
        try present(dialog, asker: asker, mute: nil, on: host, done: done)
    }

    /// An alert from a remote kernel with a host to mute gets a "Mute
    /// <host> for This Session" button after its own (ganymede-ui#1222).
    /// Panels, the share picker, the preview and the photo picker are the
    /// system's and get none; a machine's are preceded by a confirm that
    /// has it.
    public func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close {
        guard let window = Self.targetWindow(for: host) else {
            throw DialogUnavailable(description: "there is no window to show a dialog on")
        }
        switch dialog {
        case let .share(text, url, files):
            return try SharePresenter.present(text: text, url: url, files: files, on: host, window: window, done: done)
        case let .preview(files):
            return try PreviewPresenter.present(files: files, window: window, done: done)
        case let .pickFiles(types, multiple):
            return FilePanels.open(types: types, multiple: multiple, message: asker.map(Dialog.askLine), window: window, done: done)
        case let .exportFile(file):
            return FilePanels.save(file, message: asker.map(Dialog.askLine), window: window, done: done)
        case let .pickPhotos(limit):
            return try PhotoPicker.present(limit: limit, window: window, done: done)
        case .capturePhoto:
            throw DialogUnavailable(description: "camera.capture shows the camera on iPad and iPhone only")
        case let .pickFolder(write):
            return FilePanels.folder(write: write, window: window, done: done)
        default:
            break
        }
        let alert = NSAlert()
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let answer: (NSApplication.ModalResponse) -> DialogResult
        switch dialog {
        case .share, .preview, .pickFiles, .exportFile, .pickPhotos, .capturePhoto, .pickFolder:
            preconditionFailure("shown above")
        case let .alert(title, message):
            Self.text(alert, Dialog.words(title: title, message: message, asker: asker))
            alert.addButton(withTitle: "OK")
            answer = { _ in .ok }
        case let .confirm(title, message, destructive, okLabel):
            Self.text(alert, Dialog.words(title: title, message: message, asker: asker))
            alert.addButton(withTitle: okLabel ?? "OK").hasDestructiveAction = destructive
            alert.addButton(withTitle: "Cancel")
            answer = { $0.rawValue == first ? .confirmed : .dismissed }
        case let .prompt(title, message, placeholder, defaultValue, secure):
            Self.text(alert, Dialog.words(title: title, message: message, asker: asker))
            let field = secure ? NSSecureTextField() : NSTextField()
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            field.placeholderString = placeholder
            field.stringValue = defaultValue ?? ""
            alert.accessoryView = field
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            answer = { $0.rawValue == first ? .text(field.stringValue) : .dismissed }
        case let .actionSheet(title, message, options, cancel, destructive):
            Self.text(alert, Dialog.words(title: title, message: message, asker: asker))
            for (index, option) in options.enumerated() {
                alert.addButton(withTitle: option).hasDestructiveAction = index == destructive
            }
            alert.addButton(withTitle: cancel ?? "Cancel")
            answer = { response in
                let index = response.rawValue - first
                return options.indices.contains(index) ? .option(index) : .dismissed
            }
        case let .pickDate(title, mode, value, min, max):
            // A date picker has no message of the cell's: the asker's line
            // goes under the presenter's own title (#877). A Mac picker
            // named itself before #877 too, so that title is the title,
            // not a stand-in for an asker's line.
            Self.text(
                alert,
                Dialog.words(title: title ?? Dialog.pickerTitle(mode), message: nil, asker: asker))
            let picker = NSDatePicker()
            picker.datePickerStyle = mode == .time ? .textFieldAndStepper : .clockAndCalendar
            switch mode {
            case .date: picker.datePickerElements = .yearMonthDay
            case .time: picker.datePickerElements = .hourMinute
            case .datetime: picker.datePickerElements = [.yearMonthDay, .hourMinute]
            }
            picker.minDate = min
            picker.maxDate = max
            picker.dateValue = value ?? Date()
            picker.sizeToFit()
            alert.accessoryView = picker
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            answer = { $0.rawValue == first ? .date(picker.dateValue) : .dismissed }
        case .clipboardRead:
            alert.messageText = Dialog.clipboardAsk(asker)
            alert.addButton(withTitle: "Allow")
            // Escape is the safer answer here as everywhere.
            alert.addButton(withTitle: "Don't Allow").keyEquivalent = "\u{1b}"
            answer = { $0.rawValue == first ? .confirmed : .dismissed }
        case let .secretPrompt(title, message, placeholder, options, cancel, destructive):
            Self.text(alert, Dialog.words(title: title, message: message, asker: asker))
            let field = NSSecureTextField()
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            field.placeholderString = placeholder
            alert.accessoryView = field
            for (index, option) in options.enumerated() {
                alert.addButton(withTitle: option).hasDestructiveAction = index == destructive
            }
            alert.addButton(withTitle: cancel ?? "Cancel")
            alert.window.initialFirstResponder = field
            answer = { response in
                let index = response.rawValue - first
                return options.indices.contains(index) ? .optionText(index, field.stringValue) : .dismissed
            }
        }
        var respond = answer
        if let mute {
            // After the alert's own buttons, so their responses stay as
            // they were; AppKit numbers a fourth button and on from the
            // third's response up.
            let index = alert.buttons.count
            alert.addButton(withTitle: Dialog.muteTitle(mute))
            respond = { $0.rawValue == first + index ? .muted : answer($0) }
        }
        alert.beginSheetModal(for: window) { [respond] response in
            done(respond(response))
        }
        return { [weak window] gone in
            // AppKit queues a sheet begun while another ends, so the next
            // one may begin now.
            window?.endSheet(alert.window, returnCode: .cancel)
            gone()
        }
    }

    /// A title in bold with the message under it, or the message alone.
    private static func text(_ alert: NSAlert, _ words: Dialog.Words) {
        alert.messageText = words.title ?? words.message ?? ""
        alert.informativeText = words.title == nil ? "" : words.message ?? ""
    }
}

#else

/// `UIAlertController`s, and a date picker sheet, over the key window's
/// top view controller.
@MainActor
public struct SystemDialogPresenter: DialogPresenter {
    public init() {}

    public func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close {
        try present(dialog, asker: asker, mute: nil, on: host, done: done)
    }

    /// An alert, action sheet or date picker from a remote kernel with a
    /// host to mute gets a "Mute <host> for This Session" button
    /// (ganymede-ui#1222). Pickers, the share sheet and the preview are the
    /// system's and get none; a machine's are preceded by a confirm that
    /// has it.
    public func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close {
        let window = host?.window
        guard let top = Self.topViewController(in: window) else {
            throw DialogUnavailable(description: "there is no window to show a dialog on")
        }
        let controller: UIViewController
        // A write folder pick's alert hands over to the picker: close
        // whichever is showing.
        var consentFlow: ConsentFlow?
        switch dialog {
        case let .alert(title, message):
            let words = Dialog.words(title: title, message: message, asker: asker)
            let alert = UIAlertController(title: words.title, message: words.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in done(.ok) })
            controller = alert
        case let .confirm(title, message, destructive, okLabel):
            let words = Dialog.words(title: title, message: message, asker: asker)
            let alert = UIAlertController(title: words.title, message: words.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(.dismissed) })
            alert.addAction(UIAlertAction(title: okLabel ?? "OK", style: destructive ? .destructive : .default) { _ in
                done(.confirmed)
            })
            controller = alert
        case let .prompt(title, message, placeholder, defaultValue, secure):
            let words = Dialog.words(title: title, message: message, asker: asker)
            let alert = UIAlertController(title: words.title, message: words.message, preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = placeholder
                field.text = defaultValue
                field.isSecureTextEntry = secure
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(.dismissed) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in
                done(.text(alert?.textFields?.first?.text ?? ""))
            })
            controller = alert
        case let .actionSheet(title, message, options, cancel, destructive):
            let words = Dialog.words(title: title, message: message, asker: asker)
            let sheet = UIAlertController(title: words.title, message: words.message, preferredStyle: .actionSheet)
            for (index, option) in options.enumerated() {
                sheet.addAction(UIAlertAction(title: option, style: index == destructive ? .destructive : .default) { _ in
                    done(.option(index))
                })
            }
            sheet.addAction(UIAlertAction(title: cancel ?? "Cancel", style: .cancel) { _ in done(.dismissed) })
            // An iPad shows an action sheet as a popover, which needs an
            // anchor: the middle of the view, with no arrow.
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = top.view
                popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            controller = sheet
        case let .pickDate(title, mode, value, min, max):
            // The asker's line goes under the sheet's title, above the
            // picker, which has no message of the cell's (#877). A sheet
            // with no asker keeps no title of its own, as before #877, so
            // the stand-in names the picker only for a machine's call.
            let words = Dialog.words(
                title: title, message: nil, asker: asker, standIn: Dialog.pickerTitle(mode))
            let picker = DatePickerController(
                title: words.title, message: words.message, mode: mode,
                value: value, min: min, max: max, mute: mute, done: done)
            let navigation = UINavigationController(rootViewController: picker)
            navigation.modalPresentationStyle = .formSheet
            navigation.presentationController?.delegate = picker
            controller = navigation
        case let .share(text, url, files):
            controller = try SharePresenter.controller(text: text, url: url, files: files, anchor: top.view, done: done)
        case let .preview(files):
            controller = try PreviewPresenter.controller(files: files, done: done)
        case let .pickFiles(types, multiple):
            controller = FilePicker.open(types: types, multiple: multiple, done: done)
        case let .exportFile(file):
            controller = try FilePicker.export(file, done: done)
        case let .pickPhotos(limit):
            controller = PhotoPicker.controller(limit: limit, done: done)
        case .capturePhoto:
            controller = try CameraPicker.controller(done: done)
        case let .pickFolder(write):
            if write {
                let flow = ConsentFlow(done: done)
                consentFlow = flow
                controller = flow.alert
            } else {
                controller = FilePicker.folder(done: done)
            }
        case .clipboardRead:
            let alert = UIAlertController(
                title: nil, message: Dialog.clipboardAsk(asker), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Don't Allow", style: .cancel) { _ in done(.dismissed) })
            alert.addAction(UIAlertAction(title: "Allow", style: .default) { _ in done(.confirmed) })
            controller = alert
        case let .secretPrompt(title, message, placeholder, options, cancel, destructive):
            let words = Dialog.words(title: title, message: message, asker: asker)
            let alert = UIAlertController(title: words.title, message: words.message, preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = placeholder
                field.isSecureTextEntry = true
            }
            for (index, option) in options.enumerated() {
                alert.addAction(UIAlertAction(title: option, style: index == destructive ? .destructive : .default) { [weak alert] _ in
                    done(.optionText(index, alert?.textFields?.first?.text ?? ""))
                })
            }
            alert.addAction(UIAlertAction(title: cancel ?? "Cancel", style: .cancel) { _ in done(.dismissed) })
            controller = alert
        }
        // Before the cancel action UIKit puts last, as a plain action. Not
        // on a folder's consent flow, whose alert leads to more of its own.
        if let mute, consentFlow == nil, let alert = controller as? UIAlertController {
            alert.addAction(UIAlertAction(title: Dialog.muteTitle(mute), style: .default) { _ in done(.muted) })
        }
        let consent = consentFlow
        let state = Presentation()
        let show = {
            guard !state.closed else { return }
            // Whatever is on top once the transition has ended.
            let presenter = Self.topViewController(in: window) ?? top
            consent?.host = presenter
            presenter.present(controller, animated: true)
            state.presented = true
        }
        // UIKit drops a presentation on a controller still going away, such
        // as a sheet the person just closed.
        if top.isBeingDismissed || top.isBeingPresented, let coordinator = top.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in show() }
        } else {
            show()
        }
        return { [weak controller] gone in
            state.closed = true
            consent?.closed = true
            if state.presented, let controller = consent?.shown ?? controller, controller.presentingViewController != nil {
                // Already going away (the person answered): wait for that
                // transition instead of dismissing a second time.
                if controller.isBeingDismissed, let coordinator = controller.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in gone() }
                    return
                }
                controller.dismiss(animated: true, completion: gone)
            } else {
                gone()
            }
        }
    }

    /// Whether a dialog was shown yet, or closed before it could be.
    private final class Presentation {
        var presented = false
        var closed = false
    }

    /// The top view controller of `window` (the asking page's), or else of
    /// the foreground scene's key window.
    private static func topViewController(in window: UIWindow?) -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = (window ?? scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first)?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

/// A date or time picker with Cancel and Done, as a sheet.
@MainActor
final class DatePickerController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let picker = UIDatePicker()
    /// The line under the title, naming the asker when a machine's kernel
    /// asked (#877).
    private let message: String?
    /// The host a "Mute <host> for This Session" button under the picker
    /// mutes (ganymede-ui#1222).
    private let mute: String?
    private let done: (DialogResult) -> Void
    private var answered = false

    init(
        title: String?, message: String?, mode: DateMode, value: Date?, min: Date?, max: Date?,
        mute: String? = nil, done: @escaping (DialogResult) -> Void
    ) {
        self.message = message
        self.mute = mute
        self.done = done
        super.init(nibName: nil, bundle: nil)
        self.title = title
        switch mode {
        case .date: picker.datePickerMode = .date
        case .time: picker.datePickerMode = .time
        case .datetime: picker.datePickerMode = .dateAndTime
        }
        picker.preferredDatePickerStyle = mode == .time ? .wheels : .inline
        picker.minimumDate = min
        picker.maximumDate = max
        picker.date = value ?? Date()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not from a storyboard")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        picker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(picker)
        var top = view.safeAreaLayoutGuide.topAnchor
        if let message {
            let label = UILabel()
            label.text = message
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.numberOfLines = 0
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
                label.topAnchor.constraint(equalTo: top, constant: 8),
            ])
            top = label.bottomAnchor
        }
        NSLayoutConstraint.activate([
            picker.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            picker.topAnchor.constraint(equalTo: top, constant: 8),
        ])
        if let mute {
            var configuration = UIButton.Configuration.plain()
            configuration.title = Dialog.muteTitle(mute)
            let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
                self?.finish(.muted)
            })
            button.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(button)
            NSLayoutConstraint.activate([
                button.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                button.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 8),
            ])
        }
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.finish(.dismissed)
        })
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.finish(.date(self.picker.date))
        })
    }

    private func finish(_ answer: DialogResult) {
        guard !answered else { return }
        answered = true
        // Answers once the sheet has gone, so the next dialog can show.
        dismiss(animated: true) { [done] in done(answer) }
    }

    /// A swipe down is a dismissal.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !answered else { return }
        answered = true
        done(.dismissed)
    }
}

#endif
