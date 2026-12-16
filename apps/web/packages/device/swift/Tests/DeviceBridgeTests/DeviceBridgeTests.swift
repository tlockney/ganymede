@testable import DeviceBridge
import UniformTypeIdentifiers
import XCTest
#if os(macOS)
import AppKit
#endif

/// A date from what `Date.prototype.toISOString` writes.
private func isoDate(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: text)
}

@MainActor
private final class FakeClipboard: Clipboard {
    var text: String?
    func readText() -> String? { text }
    func writeText(_ text: String) { self.text = text }
    var image: Data?
    func readImage() -> Data? { image }
    func writeImage(_ data: Data) -> Bool {
        // Stands in for the image decoder: PNG's signature, or not an image.
        guard data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return false }
        image = data
        return true
    }
}

@MainActor
private final class FakeHaptics: Haptics {
    var isAvailable = true
    var played: [String] = []
    func impact(_ style: ImpactStyle) { played.append("impact \(style.rawValue)") }
    func notification(_ type: NotificationFeedback) { played.append("notification \(type.rawValue)") }
    func selection() { played.append("selection") }
}

@MainActor
private final class FakeOpener: URLOpener {
    var opened: [(URL, Bool)] = []
    func open(_ url: URL, inApp: Bool) { opened.append((url, inApp)) }
}

@MainActor
private struct FakeState: DeviceState {
    func current() -> [String: Any] {
        ["isPad": true, "darkMode": false, "locale": "en-US", "screen": ["width": 1180.0, "height": 820.0, "scale": 2.0]]
    }
}

@MainActor
private final class FakeSound: SoundPlayback {
    let duration: TimeInterval = 3
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var volume: Float = 1
    var onFinish: (() -> Void)?
    var starts = true
    func play() -> Bool {
        isPlaying = starts
        return starts
    }
    func pause() { isPlaying = false }
}

@MainActor
private final class FakeSoundLoader: SoundLoader {
    var loaded: [FakeSound] = []
    var refuse = false
    var silent = false
    func load(_ data: Data) throws -> SoundPlayback {
        if refuse { throw CocoaError(.fileReadCorruptFile) }
        let sound = FakeSound()
        sound.starts = !silent
        loaded.append(sound)
        return sound
    }
}

/// Shows nothing: records each dialog, and the test answers it.
@MainActor
private final class FakePresenter: DialogPresenter {
    var shown: [Dialog] = []
    /// The machine named for each dialog, when one was (#877).
    var askers: [String?] = []
    var hosts: [DialogHost?] = []
    var closed = 0
    var refuse = false
    var fail = false
    /// Holds each close's `gone` until `finishClosing()`, as an animation would.
    var slowClose = false
    private var closing: [() -> Void] = []
    private var answers: [(DialogResult) -> Void] = []
    /// The host each dialog offered to mute, when it offered one
    /// (ganymede-ui#1222).
    var mutes: [String?] = []
    func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close {
        let close = try present(dialog, asker: asker, on: host, done: done)
        mutes.append(mute)
        return close
    }
    func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close {
        if refuse { throw DialogUnavailable(description: "no window") }
        if fail { throw DialogFailed(description: "disk full") }
        shown.append(dialog)
        askers.append(asker)
        hosts.append(host)
        answers.append(done)
        return { [weak self] gone in
            guard let self else { return }
            self.closed += 1
            if self.slowClose { self.closing.append(gone) } else { gone() }
        }
    }
    func finishClosing() {
        let pending = closing
        closing = []
        pending.forEach { $0() }
    }
    /// Answers the newest dialog shown.
    func answer(_ result: DialogResult) {
        answers.last?(result)
    }
}

/// A dialog call's replies, as WebKit would deliver them.
@MainActor
private final class Replies {
    var all: [[String: Any]] = []
    var last: [String: Any]? { all.last }
    lazy var reply: ([String: Any]) -> Void = { [unowned self] in self.all.append($0) }
}

@MainActor
final class DeviceBridgeTests: XCTestCase {
    private func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    func testHelloListsTheMethodsItAnswers() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), appVersion: "1.2.3")
        let result = bridge.handle(["id": 1, "method": "hello", "params": [:]])["result"] as? [String: Any]
        XCTAssertEqual(result?["appVersion"] as? String, "1.2.3")
        XCTAssertEqual(
            result?["capabilities"] as? [String],
            ["clipboard.readText", "clipboard.writeText", "clipboard.readImage", "clipboard.writeImage", "info", "openURL",
             "ui.alert", "ui.confirm", "ui.prompt", "ui.actionSheet", "ui.pickDate", "share", "preview",
             "files.pick", "files.export", "photos.pick", "sound.play", "sound.player", "sound.control", "sound.close"]
                + (SystemHaptics().isAvailable
                ? ["haptics.impact", "haptics.notification", "haptics.selection"] : [])
        )
        #if os(macOS)
        XCTAssertEqual(result?["platform"] as? String, "macos")
        #endif
        XCTAssertNotNil(result?["osVersion"] as? String)
    }

    func testClipboardRoundTrip() {
        let clipboard = FakeClipboard()
        let bridge = DeviceBridge(clipboard: clipboard, appVersion: "")
        XCTAssertTrue(bridge.handle(["id": 1, "method": "clipboard.readText"])["result"] is NSNull)
        XCTAssertTrue(bridge.handle(["id": 2, "method": "clipboard.writeText", "params": ["text": "Io"]])["result"] is NSNull)
        XCTAssertEqual(clipboard.text, "Io")
        XCTAssertEqual(bridge.handle(["id": 3, "method": "clipboard.readText", "params": [:]])["result"] as? String, "Io")
    }

    func testClipboardImagesCrossAsBase64() {
        let clipboard = FakeClipboard()
        let bridge = DeviceBridge(clipboard: clipboard, appVersion: "")
        XCTAssertTrue(bridge.handle(["id": 1, "method": "clipboard.readImage"])["result"] is NSNull)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 255])
        let write = bridge.handle(["id": 2, "method": "clipboard.writeImage", "params": ["image": ["base64": png.base64EncodedString()]]])
        XCTAssertTrue(write["result"] is NSNull, "\(write)")
        XCTAssertEqual(clipboard.image, png)
        let read = bridge.handle(["id": 3, "method": "clipboard.readImage"])["result"] as? [String: Any]
        XCTAssertEqual(read?["base64"] as? String, png.base64EncodedString())
    }

    func testBadImagesFail() {
        let clipboard = FakeClipboard()
        let bridge = DeviceBridge(clipboard: clipboard, appVersion: "")
        func write(_ image: Any) -> String? {
            errorCode(bridge.handle(["id": 1, "method": "clipboard.writeImage", "params": ["image": image]]))
        }
        XCTAssertEqual(write("iVBORw=="), "failed", "a bare string isn't bytes")
        XCTAssertEqual(write(["base64": "not base64!"]), "failed")
        XCTAssertEqual(write(["base64": Data("text".utf8).base64EncodedString()]), "failed", "not an image")
        let tooBig = String(repeating: "A", count: (DeviceBridge.maxBinaryBytes / 3 + 1) * 4)
        XCTAssertEqual(write(["base64": tooBig]), "failed")
        XCTAssertNil(clipboard.image)

        clipboard.image = Data(count: DeviceBridge.maxBinaryBytes + 1)
        XCTAssertEqual(errorCode(bridge.handle(["id": 2, "method": "clipboard.readImage"])), "failed")
    }

    func testErrorsCarryProtocolCodes() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), appVersion: "")
        XCTAssertEqual(errorCode(bridge.handle(["id": 1, "method": "camera.takePhoto"])), "unavailable")
        XCTAssertEqual(errorCode(bridge.handle(["id": 2, "method": "clipboard.writeText", "params": ["text": 5]])), "failed")
        XCTAssertEqual(errorCode(bridge.handle("nonsense")), "failed")
        XCTAssertEqual(errorCode(bridge.handle(["id": 3])), "failed")
    }

    func testCancelIsAcknowledged() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), appVersion: "")
        XCTAssertNil(bridge.handle(["id": 1, "cancel": true])["error"])
    }

    func testHelloListsHapticsOnlyWhereThereAreSome() {
        let haptics = FakeHaptics()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), haptics: haptics, appVersion: "")
        XCTAssertTrue(bridge.capabilities.contains("haptics.impact"))
        haptics.isAvailable = false
        XCTAssertFalse(bridge.capabilities.contains("haptics.impact"))
        XCTAssertEqual(errorCode(bridge.handle(["id": 1, "method": "haptics.selection"])), "unavailable")
        XCTAssertEqual(haptics.played, [])
    }

    func testHapticsPlayWhatTheCellAsked() {
        let haptics = FakeHaptics()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), haptics: haptics, appVersion: "")
        XCTAssertTrue(bridge.handle(["id": 1, "method": "haptics.impact", "params": ["style": "heavy"]])["result"] is NSNull)
        XCTAssertTrue(bridge.handle(["id": 2, "method": "haptics.impact", "params": [:]])["result"] is NSNull)
        XCTAssertTrue(bridge.handle(["id": 3, "method": "haptics.notification", "params": ["type": "error"]])["result"] is NSNull)
        XCTAssertTrue(bridge.handle(["id": 4, "method": "haptics.selection"])["result"] is NSNull)
        XCTAssertEqual(haptics.played, ["impact heavy", "impact medium", "notification error", "selection"])
        XCTAssertEqual(errorCode(bridge.handle(["id": 5, "method": "haptics.impact", "params": ["style": "loud"]])), "failed")
        XCTAssertEqual(errorCode(bridge.handle(["id": 6, "method": "haptics.notification"])), "failed")
    }

    func testOpenURLTakesWebAndMailLinksOnly() {
        let opener = FakeOpener()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), urlOpener: opener, appVersion: "")
        let open = { (url: Any, inApp: Bool?) -> [String: Any] in
            var params: [String: Any] = ["url": url]
            params["inApp"] = inApp
            return bridge.handle(["id": 1, "method": "openURL", "params": params])
        }
        XCTAssertTrue(open("https://deno.com", true)["result"] is NSNull)
        XCTAssertTrue(open("HTTP://example.com", nil)["result"] is NSNull)
        XCTAssertTrue(open("mailto:a@example.com", nil)["result"] is NSNull)
        XCTAssertEqual(opener.opened.map { $0.0.absoluteString }, ["https://deno.com", "HTTP://example.com", "mailto:a@example.com"])
        XCTAssertEqual(opener.opened.map { $0.1 }, [true, false, false])
        for bad: Any in ["file:///etc/passwd", "shortcuts://run-shortcut?name=x", "not a url", 5] {
            XCTAssertEqual(errorCode(open(bad, nil)), "failed", "\(bad)")
        }
        XCTAssertEqual(opener.opened.count, 3)
    }

    func testInfoReportsTheCurrentState() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), state: FakeState(), appVersion: "")
        let result = bridge.handle(["id": 1, "method": "info"])["result"] as? [String: Any]
        XCTAssertEqual(result?["isPad"] as? Bool, true)
        XCTAssertEqual(result?["locale"] as? String, "en-US")
        XCTAssertEqual((result?["screen"] as? [String: Any])?["scale"] as? Double, 2.0)
    }

    func testSystemStateIsPlainValues() throws {
        // What WebKit can carry: the reply must be a property list.
        let state = SystemDeviceState().current()
        XCTAssertNotNil(state["locale"] as? String)
        XCTAssertNotNil(state["darkMode"] as? Bool)
        XCTAssertNotNil(state["isPad"] as? Bool)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(state))
    }

    func testHelloNamesTheModel() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), appVersion: "")
        let result = bridge.handle(["id": 1, "method": "hello"])["result"] as? [String: Any]
        XCTAssertFalse((result?["model"] as? String ?? "").isEmpty)
    }

    func testDialogsAnswerWithWhatThePersonChose() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        func ask(_ id: Int, _ method: String, _ params: [String: Any]) {
            bridge.respond(to: ["id": id, "method": method, "params": params], reply: replies.reply)
        }

        ask(1, "ui.alert", ["message": "Done"])
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "Done"))
        XCTAssertTrue(replies.all.isEmpty, "a dialog answers only once it closes")
        presenter.answer(.ok)
        XCTAssertTrue(replies.last?["result"] is NSNull)

        ask(2, "ui.confirm", ["message": "Delete?", "destructive": true])
        XCTAssertEqual(presenter.shown.last, .confirm(title: nil, message: "Delete?", destructive: true, okLabel: nil))
        presenter.answer(.confirmed)
        XCTAssertEqual(replies.last?["result"] as? Bool, true)
        ask(3, "ui.confirm", ["message": "Delete?"])
        presenter.answer(.dismissed)
        XCTAssertEqual(replies.last?["result"] as? Bool, false)

        ask(4, "ui.prompt", ["message": "Name?", "placeholder": "Alex", "secure": true])
        XCTAssertEqual(presenter.shown.last, .prompt(title: nil, message: "Name?", placeholder: "Alex", defaultValue: nil, secure: true))
        presenter.answer(.text("Io"))
        XCTAssertEqual(replies.last?["result"] as? String, "Io")
        ask(5, "ui.prompt", ["message": "Name?"])
        presenter.answer(.dismissed)
        XCTAssertTrue(replies.last?["result"] is NSNull)

        ask(6, "ui.actionSheet", ["title": "Quality", "options": ["Low", "High"], "destructive": 1])
        XCTAssertEqual(presenter.shown.last, .actionSheet(title: "Quality", message: nil, options: ["Low", "High"], cancel: nil, destructive: 1))
        presenter.answer(.option(1))
        XCTAssertEqual(replies.last?["result"] as? Int, 1)

        let min = isoDate("2026-01-01T00:00:00.000Z")!
        ask(7, "ui.pickDate", ["mode": "date", "min": "2026-01-01T00:00:00.000Z"])
        XCTAssertEqual(presenter.shown.last, .pickDate(title: nil, mode: .date, value: nil, min: min, max: nil))
        presenter.answer(.date(isoDate("2026-11-04T20:30:00.250Z")!))
        XCTAssertEqual(replies.last?["result"] as? String, "2026-11-04T20:30:00.250Z")
        XCTAssertEqual(replies.all.count, 7)
        XCTAssertTrue(replies.all.allSatisfy { JSONSerialization.isValidJSONObject($0) })
    }

    func testOneDialogAtATime() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let first = Replies()
        let second = Replies()
        bridge.respond(to: ["id": 1, "method": "ui.alert", "params": ["message": "one"]], reply: first.reply)
        bridge.respond(to: ["id": 2, "method": "ui.alert", "params": ["message": "two"]], reply: second.reply)
        XCTAssertEqual(presenter.shown.count, 1, "the second waits for the first")
        presenter.answer(.ok)
        XCTAssertEqual(first.all.count, 1)
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "two"))
        presenter.answer(.ok)
        XCTAssertEqual(second.all.count, 1)
        presenter.answer(.ok)
        XCTAssertEqual(first.all.count + second.all.count, 2, "a second answer to a closed dialog is dropped")
    }

    func testCancelClosesTheDialogOrTakesItOffTheQueue() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let shown = Replies()
        let queued = Replies()
        let next = Replies()
        bridge.respond(to: ["id": 1, "method": "ui.prompt", "params": ["message": "a"]], reply: shown.reply)
        bridge.respond(to: ["id": 2, "method": "ui.prompt", "params": ["message": "b"]], reply: queued.reply)
        bridge.respond(to: ["id": 3, "method": "ui.prompt", "params": ["message": "c"]], reply: next.reply)

        XCTAssertNil(bridge.handle(["id": 2, "cancel": true])["error"])
        XCTAssertEqual(errorCode(queued.last ?? [:]), "cancelled")
        XCTAssertEqual(presenter.closed, 0, "a queued dialog was never shown")

        _ = bridge.handle(["id": 1, "cancel": true])
        XCTAssertEqual(presenter.closed, 1)
        XCTAssertEqual(errorCode(shown.last ?? [:]), "cancelled")
        XCTAssertEqual(presenter.shown.map { $0 }, [
            .prompt(title: nil, message: "a", placeholder: nil, defaultValue: nil, secure: false),
            .prompt(title: nil, message: "c", placeholder: nil, defaultValue: nil, secure: false),
        ], "the next waiting dialog shows")
        _ = bridge.handle(["id": 99, "cancel": true])
        XCTAssertTrue(next.all.isEmpty, "a cancel for another id leaves it alone")
    }

    func testTheNextDialogWaitsForTheCancelledOneToGo() {
        let presenter = FakePresenter()
        presenter.slowClose = true
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let first = Replies()
        let second = Replies()
        bridge.respond(to: ["id": 1, "method": "ui.alert", "params": ["message": "one"]], reply: first.reply)
        bridge.respond(to: ["id": 2, "method": "ui.alert", "params": ["message": "two"]], reply: second.reply)
        _ = bridge.handle(["id": 1, "cancel": true])
        XCTAssertEqual(errorCode(first.last ?? [:]), "cancelled", "the cancel answers at once")
        XCTAssertEqual(presenter.shown.count, 1, "the second waits while the first goes away")
        _ = bridge.handle(["id": 1, "cancel": true])
        XCTAssertEqual(presenter.closed, 1, "a second cancel doesn't close it again")
        presenter.answer(.ok)
        XCTAssertEqual(first.all.count, 1, "a late answer is dropped")
        presenter.finishClosing()
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "two"))
        presenter.answer(.ok)
        XCTAssertEqual(second.all.count, 1)
    }

    func testDropAllClosesEverything() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        bridge.respond(to: ["id": 1, "method": "ui.alert", "params": ["message": "a"]], reply: replies.reply)
        bridge.respond(to: ["id": 2, "method": "ui.alert", "params": ["message": "b"]], reply: replies.reply)
        bridge.dropAll()
        XCTAssertEqual(presenter.closed, 1)
        XCTAssertEqual(replies.all.compactMap { errorCode($0) }, ["cancelled", "cancelled"])
        XCTAssertEqual(presenter.shown.count, 1)
        presenter.answer(.ok)
        XCTAssertEqual(replies.all.count, 2)
    }

    func testADialogShowsOnThePageThatAsked() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let page = DialogHost()
        bridge.respond(to: ["id": 1, "method": "ui.alert", "params": ["message": "m"]], from: page) { _ in }
        XCTAssertTrue(presenter.hosts.last! === page)
    }

    func testDialogHostHookResolvesOwnerAndRespectsExplicitHost() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let ownerPage = DialogHost()
        let explicitPage = DialogHost()
        bridge.dialogHost = { owner in owner == 7 ? ownerPage : nil }

        bridge.respondPage(to: ["id": 1, "owner": 7, "method": "ui.alert", "params": ["message": "m"]]) { _ in }
        XCTAssertTrue(presenter.hosts.last! === ownerPage)
        presenter.answer(.ok)

        bridge.respondPage(to: ["id": 2, "owner": 9, "method": "ui.alert", "params": ["message": "m"]]) { _ in }
        XCTAssertNil(presenter.hosts.last!)
        presenter.answer(.ok)

        bridge.respondPage(to: ["id": 3, "owner": 9, "method": "ui.alert", "params": ["message": "m"]], from: explicitPage) { _ in }
        XCTAssertTrue(presenter.hosts.last! === explicitPage)
        presenter.answer(.ok)
    }

    #if os(macOS)
    func testSystemDialogPresenterTargetWindowPrefersSelectedTabInTabGroup() {
        let w1 = NSWindow(
            contentRect: NSRect(x: -2000, y: 100, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let w2 = NSWindow(
            contentRect: NSRect(x: -2000, y: 100, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w1.isReleasedWhenClosed = false
        w2.isReleasedWhenClosed = false
        w1.tabbingIdentifier = "device-bridge-tab-test"
        w2.tabbingIdentifier = "device-bridge-tab-test"
        w1.tabbingMode = .preferred
        w2.tabbingMode = .preferred
        let host1 = DialogHost()
        w1.contentView = host1
        defer {
            w2.close()
            w1.close()
        }
        w1.orderFront(nil)
        w1.addTabbedWindow(w2, ordered: .above)
        w2.makeKeyAndOrderFront(nil)

        XCTAssertTrue(SystemDialogPresenter.targetWindow(for: host1) === w1)
        XCTAssertTrue(
            SystemDialogPresenter.targetWindow(
                for: nil, keyWindow: nil, mainWindow: nil, orderedWindows: [w2, w1], windows: [w1, w2]
            ) === w2
        )
        XCTAssertTrue(
            SystemDialogPresenter.targetWindow(
                for: nil, keyWindow: nil, mainWindow: nil, orderedWindows: [], windows: [w1, w2]
            ) === w2
        )
    }

    func testSystemDialogPresenterTargetWindowSkipsZeroAlphaOffscreenWindows() {
        let offscreen = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        offscreen.isReleasedWhenClosed = false
        offscreen.alphaValue = 0
        let hiddenHost = DialogHost()
        offscreen.contentView = hiddenHost
        offscreen.orderBack(nil)
        defer { offscreen.close() }

        XCTAssertNil(SystemDialogPresenter.targetWindow(for: hiddenHost))
        XCTAssertNil(
            SystemDialogPresenter.targetWindow(
                for: nil, keyWindow: nil, mainWindow: nil, orderedWindows: [offscreen], windows: [offscreen]
            )
        )
    }
    #endif

    func testAnActionSheetsDestructiveIsAnIndex() throws {
        let sheet = { (destructive: Any) in
            try Dialog(method: "ui.actionSheet", params: ["title": "t", "options": ["a", "b"], "destructive": destructive])
        }
        XCTAssertEqual(try sheet(NSNumber(value: 1)), .actionSheet(title: "t", message: nil, options: ["a", "b"], cancel: nil, destructive: 1))
        XCTAssertEqual(try sheet(NSNumber(value: true)), .actionSheet(title: "t", message: nil, options: ["a", "b"], cancel: nil, destructive: nil))
    }

    func testBadDialogsFail() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        let bad: [[String: Any]] = [
            ["id": 1, "method": "ui.alert", "params": [:]],
            ["id": 2, "method": "ui.actionSheet", "params": ["title": "t", "options": []]],
            ["id": 3, "method": "ui.pickDate", "params": ["mode": "week"]],
            ["id": 4, "method": "ui.pickDate", "params": ["min": "yesterday"]],
            ["method": "ui.alert", "params": ["message": "no id"]],
            ["id": 1e300, "method": "ui.alert", "params": ["message": "id too big"]],
            ["id": Double.infinity, "method": "ui.alert", "params": ["message": "id not finite"]],
        ]
        for call in bad {
            bridge.respond(to: call, reply: replies.reply)
            XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "\(call)")
        }
        XCTAssertTrue(presenter.shown.isEmpty)
        XCTAssertEqual(errorCode(bridge.handle(["id": 5, "method": "ui.alert", "params": ["message": "m"]])), "failed")

        presenter.refuse = true
        bridge.respond(to: ["id": 6, "method": "ui.alert", "params": ["message": "m"]], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "unavailable")
        presenter.refuse = false
        presenter.fail = true
        bridge.respond(to: ["id": 8, "method": "ui.alert", "params": ["message": "m"]], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "a write that fails isn't a missing device")
        presenter.fail = false
        bridge.respond(to: ["id": 7, "method": "ui.alert", "params": ["message": "m"]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.count, 1, "a refused dialog doesn't block the next")
    }

    func testShareAndPreviewShowAsSheets() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let file: [String: Any] = ["name": "plot.png", "data": ["base64": png.base64EncodedString()]]
        XCTAssertTrue(bridge.capabilities.contains("share") && bridge.capabilities.contains("preview"))

        bridge.respond(
            to: ["id": 1, "method": "share", "params": ["text": "hi", "url": "https://deno.com/", "files": [file]]],
            reply: replies.reply
        )
        XCTAssertEqual(
            presenter.shown.last,
            .share(text: "hi", url: URL(string: "https://deno.com/"), files: [NamedFile(name: "plot.png", data: png)])
        )
        XCTAssertTrue(replies.all.isEmpty, "a sheet answers only once it closes")
        presenter.answer(.shared)
        XCTAssertEqual(replies.last?["result"] as? Bool, true)

        bridge.respond(to: ["id": 2, "method": "share", "params": ["text": "hi", "files": []]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .share(text: "hi", url: nil, files: []))
        presenter.answer(.dismissed)
        XCTAssertEqual(replies.last?["result"] as? Bool, false, "a dismissed share sheet is false, not an error")

        bridge.respond(to: ["id": 3, "method": "preview", "params": ["files": [file, file]]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .preview(files: Array(repeating: NamedFile(name: "plot.png", data: png), count: 2)))
        presenter.answer(.dismissed)
        XCTAssertTrue(replies.last?["result"] is NSNull)
        XCTAssertEqual(replies.all.count, 3)
    }

    func testBadSharesAndPreviewsFail() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        let data: [String: Any] = ["base64": "AQ=="]
        let bad: [[String: Any]] = [
            ["id": 1, "method": "share", "params": [:]],
            ["id": 2, "method": "share", "params": ["url": "not a url"]],
            ["id": 9, "method": "share", "params": ["url": "file:///etc/hosts"]],
            ["id": 3, "method": "share", "params": ["files": [["name": "a/b", "data": data]]]],
            ["id": 4, "method": "share", "params": ["files": [["name": "..", "data": data]]]],
            ["id": 5, "method": "share", "params": ["files": [["name": "a", "data": ["base64": "!!"]]]]],
            ["id": 6, "method": "preview", "params": ["files": []]],
            ["id": 7, "method": "preview", "params": ["files": "x"]],
        ]
        for call in bad {
            bridge.respond(to: call, reply: replies.reply)
            XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "\(call)")
        }
        XCTAssertTrue(presenter.shown.isEmpty)
        XCTAssertTrue(NamedFile.isPlainName("report 1.pdf"))
        XCTAssertFalse(NamedFile.isPlainName(" "))
        XCTAssertFalse(NamedFile.isPlainName("\n"), "as the page trims it")
    }

    func testPickersAnswerFilesAndExportSaves() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        for method in ["files.pick", "files.export", "photos.pick"] {
            XCTAssertTrue(bridge.capabilities.contains(method), method)
        }

        bridge.respond(
            to: ["id": 1, "method": "files.pick", "params": ["types": ["text/csv", ".json", "image/*"], "multiple": true]],
            reply: replies.reply
        )
        XCTAssertEqual(presenter.shown.last, .pickFiles(types: ["public.comma-separated-values-text", "public.json", "public.image"], multiple: true))
        presenter.answer(.files([PickedFile(name: "a.csv", type: "text/csv", data: Data([1, 2]))]))
        let picked = replies.last?["result"] as? [[String: Any]]
        XCTAssertEqual(picked?.count, 1)
        XCTAssertEqual(picked?.first?["name"] as? String, "a.csv")
        XCTAssertEqual(picked?.first?["type"] as? String, "text/csv")
        XCTAssertEqual((picked?.first?["data"] as? [String: Any])?["base64"] as? String, "AQI=")

        bridge.respond(to: ["id": 2, "method": "files.pick", "params": [:]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .pickFiles(types: [], multiple: false))
        presenter.answer(.dismissed)
        XCTAssertEqual((replies.last?["result"] as? [Any])?.count, 0, "a cancelled picker is [], not an error")

        bridge.respond(to: ["id": 3, "method": "photos.pick", "params": [:]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .pickPhotos(limit: 1))
        presenter.answer(.failed("the picked files together are too large"))
        XCTAssertEqual(errorCode(replies.last ?? [:]), "failed")

        bridge.respond(to: ["id": 4, "method": "files.export", "params": ["name": "out.txt", "data": ["base64": "aGk="]]], reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .exportFile(NamedFile(name: "out.txt", data: Data("hi".utf8))))
        presenter.answer(.saved)
        XCTAssertEqual(replies.last?["result"] as? Bool, true)

        bridge.respond(to: ["id": 5, "method": "files.export", "params": ["name": "out.txt", "data": ["base64": "aGk="]]], reply: replies.reply)
        presenter.answer(.dismissed)
        XCTAssertEqual(replies.last?["result"] as? Bool, false)
        XCTAssertEqual(replies.all.count, 5)
    }

    func testBadPickerCallsFail() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        let bad: [[String: Any]] = [
            ["id": 1, "method": "files.pick", "params": ["types": "text/csv"]],
            ["id": 2, "method": "files.pick", "params": ["types": ["no/such-type-here"]]],
            ["id": 3, "method": "files.export", "params": ["name": "a/b", "data": ["base64": "AQ=="]]],
            ["id": 4, "method": "files.export", "params": ["name": "a"]],
            ["id": 5, "method": "photos.pick", "params": ["limit": -1]],
            ["id": 6, "method": "photos.pick", "params": ["limit": true]],
        ]
        for call in bad {
            bridge.respond(to: call, reply: replies.reply)
            XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "\(call)")
        }
        XCTAssertTrue(presenter.shown.isEmpty)
        XCTAssertEqual(Dialog.contentType("csv")?.identifier, "public.comma-separated-values-text")
        XCTAssertEqual(Dialog.contentType(".PNG")?.identifier, "public.png")
        XCTAssertNotNil(Dialog.contentType(".parquet"), "an unknown extension still filters by extension")
        XCTAssertEqual(Dialog.contentType("public.json")?.identifier, "public.json", "a type identifier is taken as one")
        XCTAssertEqual(Dialog.contentType("com.adobe.pdf")?.identifier, "com.adobe.pdf")
        XCTAssertEqual(Dialog.contentType("font/*"), .font)
        XCTAssertEqual(Dialog.contentType("application/*"), .data)
    }

    /// Photo providers backed by files of `sizes` bytes.
    private func photoProviders(_ sizes: [Int]) throws -> [NSItemProvider] {
        try sizes.map { size in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try Data(count: size).write(to: url)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            let provider = NSItemProvider()
            provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { completion in
                completion(url, false, nil)
                return nil
            }
            return provider
        }
    }

    func testPhotoLoaderStopsOncePastTheLimit() throws {
        let loaded = expectation(description: "loaded")
        var under: DialogResult?
        PhotoLoader.load(try photoProviders([10, 10]), limit: 100) { result in
            under = result
            loaded.fulfill()
        }
        let refused = expectation(description: "refused")
        var over: DialogResult?
        PhotoLoader.load(try photoProviders([10, 10, 10]), limit: 15) { result in
            over = result
            refused.fulfill()
        }
        wait(for: [loaded, refused], timeout: 10)
        guard case let .files(files) = under else { return XCTFail("expected files, got \(String(describing: under))") }
        XCTAssertEqual(files.map(\.data.count), [10, 10])
        guard case let .failed(message) = over else { return XCTFail("expected failed, got \(String(describing: over))") }
        XCTAssertEqual(message, PickedFiles.tooLargeMessage)
    }

    func testSoundsPlayAndPlayersAnswerByID() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        for method in ["sound.play", "sound.player", "sound.control", "sound.close"] {
            XCTAssertTrue(bridge.capabilities.contains(method), method)
        }

        XCTAssertTrue(bridge.handle(["method": "sound.play", "params": ["data": audio, "volume": 0.5]])["result"] is NSNull)
        XCTAssertEqual(loader.loaded.last?.isPlaying, true)
        XCTAssertEqual(loader.loaded.last?.volume, 0.5)
        loader.silent = true
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.play", "params": ["data": audio]])), "failed", "a sound that can't start")
        loader.silent = false

        let opened = bridge.handle(["method": "sound.player", "params": ["data": audio]])["result"] as? [String: Any]
        let id = opened?["player"] as? Int
        XCTAssertNotNil(id)
        XCTAssertEqual(opened?["duration"] as? Double, 3)
        let player = loader.loaded.last
        XCTAssertEqual(player?.isPlaying, false, "a player opens paused")

        func control(_ params: [String: Any]) -> [String: Any] {
            bridge.handle(["method": "sound.control", "params": params.merging(["player": id ?? 0]) { $1 }])
        }
        XCTAssertEqual((control(["action": "play"])["result"] as? [String: Any])?["playing"] as? Bool, true)
        XCTAssertEqual((control(["action": "seek", "time": 1.5])["result"] as? [String: Any])?["time"] as? Double, 1.5)
        XCTAssertEqual((control(["action": "seek", "time": 9])["result"] as? [String: Any])?["time"] as? Double, 3, "seek stops at the end")
        _ = control(["action": "stop"])
        XCTAssertEqual(player?.isPlaying, false)
        XCTAssertEqual(player?.currentTime, 0)
        _ = control(["volume": 0.25])
        XCTAssertEqual(player?.volume, 0.25)
        XCTAssertEqual(errorCode(control(["action": "rewind"])), "failed")
        XCTAssertEqual(errorCode(control(["action": "seek", "time": -1])), "failed")

        XCTAssertTrue(bridge.handle(["method": "sound.close", "params": ["player": id ?? 0]])["result"] is NSNull)
        XCTAssertEqual(errorCode(control(["action": "play"])), "failed", "a closed player is gone")

        _ = bridge.handle(["method": "sound.player", "params": ["data": audio]])
        loader.loaded.last?.play()
        bridge.dropAll()
        XCTAssertTrue(loader.loaded.allSatisfy { !$0.isPlaying }, "dropAll stops every sound")
    }

    func testCancellingAnOpenClosesThePlayer() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        let kept = (bridge.handle(["id": 1, "method": "sound.player", "params": ["data": audio]])["result"] as? [String: Any])?["player"] as? Int
        let dropped = (bridge.handle(["id": 2, "method": "sound.player", "params": ["data": audio]])["result"] as? [String: Any])?["player"] as? Int
        // The page cancelled call 2 after the answer left: it never learns the id.
        XCTAssertTrue(bridge.handle(["id": 2, "cancel": true])["result"] is NSNull)
        let state: [String: Any] = ["method": "sound.control", "params": ["player": dropped ?? 0]]
        XCTAssertEqual(errorCode(bridge.handle(state)), "failed", "the cancelled call's player is closed")
        XCTAssertNotNil(bridge.handle(["method": "sound.control", "params": ["player": kept ?? 0]])["result"], "the other stays open")
        // A cancel for a call that opened nothing, or after its player closed, does nothing.
        _ = bridge.handle(["method": "sound.close", "params": ["player": kept ?? 0]])
        XCTAssertTrue(bridge.handle(["id": 1, "cancel": true])["result"] is NSNull)
        XCTAssertTrue(bridge.handle(["id": 9, "cancel": true])["result"] is NSNull)
    }

    func testSoundControlChecksBeforeChanging() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let opened = bridge.handle(["method": "sound.player", "params": ["data": ["base64": "AQI="]]])["result"] as? [String: Any]
        let id = opened?["player"] as? Int ?? 0
        let player = loader.loaded.last
        func control(_ params: [String: Any]) -> [String: Any] {
            bridge.handle(["method": "sound.control", "params": params.merging(["player": id]) { $1 }])
        }
        XCTAssertEqual(errorCode(control(["action": "rewind", "volume": 0.5])), "failed")
        XCTAssertEqual(errorCode(control(["action": "seek", "volume": 0.5])), "failed")
        XCTAssertEqual(errorCode(control(["action": 3, "volume": 0.5])), "failed")
        XCTAssertEqual(player?.volume, 1, "a refused call leaves the volume alone")
        XCTAssertNotNil(control(["action": NSNull()])["result"], "a null action means state, as a null volume means none")
        player?.starts = false
        XCTAssertEqual(errorCode(control(["action": "play"])), "failed", "play that can't start fails")
    }

    func testInterruptedSoundsFreeTheirSlots() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let play: [String: Any] = ["method": "sound.play", "params": ["data": ["base64": "AQI="]]]
        for _ in 0 ..< 32 {
            XCTAssertTrue(bridge.handle(play)["result"] is NSNull)
        }
        XCTAssertEqual(errorCode(bridge.handle(play)), "failed", "at most 32 playing")
        // An interruption pauses them; they never call onFinish.
        for sound in loader.loaded { sound.pause() }
        XCTAssertTrue(bridge.handle(play)["result"] is NSNull, "paused sounds no longer count")
    }

    func testSoundsBelongToTheirKernel() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        func open(_ owner: Int) -> Int {
            let reply = bridge.handle(["owner": owner, "method": "sound.player", "params": ["data": audio]])
            return (reply["result"] as? [String: Any])?["player"] as? Int ?? 0
        }
        func state(_ owner: Int, _ player: Int) -> [String: Any] {
            bridge.handle(["owner": owner, "method": "sound.control", "params": ["player": player]])
        }
        let a = open(1)
        let b = open(2)
        XCTAssertEqual(errorCode(state(2, a)), "failed", "another kernel's player isn't there")
        _ = bridge.handle(["owner": 2, "method": "sound.close", "params": ["player": a]])
        XCTAssertNotNil(state(1, a)["result"], "nor can it close it")

        // Limits count per kernel.
        for _ in 1 ..< 32 { _ = open(1) }
        XCTAssertEqual(errorCode(bridge.handle(["owner": 1, "method": "sound.player", "params": ["data": audio]])), "failed")
        XCTAssertNotEqual(open(2), 0, "kernel 2 still has room")

        // Kernel 1's Worker restarts: its new hello closes what the old one opened.
        _ = bridge.handle(["owner": 1, "method": "sound.play", "params": ["data": audio]])
        let kernel1Sound = loader.loaded.last
        XCTAssertEqual(kernel1Sound?.isPlaying, true)
        XCTAssertNotNil(bridge.handle(["owner": 1, "method": "hello"])["result"])
        XCTAssertEqual(kernel1Sound?.isPlaying, false, "its sound stops")
        XCTAssertEqual(errorCode(state(1, a)), "failed", "its players close")
        XCTAssertNotNil(state(2, b)["result"], "kernel 2's stay")
        XCTAssertNotEqual(open(1), 0, "and kernel 1 has its slots back")

        // Kernel 2 shuts down: release closes its players.
        XCTAssertTrue(bridge.handle(["owner": 2, "release": true])["result"] is NSNull)
        XCTAssertEqual(errorCode(state(2, b)), "failed")
    }

    func testBadSoundsFail() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.play", "params": [:]])), "failed")
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.play", "params": ["data": ["base64": "AQ=="], "volume": 2]])), "failed")
        loader.refuse = true
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.player", "params": ["data": ["base64": "AQ=="]]])), "failed")
        loader.refuse = false
        for _ in 0 ..< 32 {
            _ = bridge.handle(["method": "sound.player", "params": ["data": ["base64": "AQ=="]]])
        }
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.player", "params": ["data": ["base64": "AQ=="]]])), "failed", "at most 32 open")
        XCTAssertEqual(errorCode(bridge.handle(["method": "sound.close", "params": [:]])), "failed")
    }

    func testOtherMethodsStillAnswerThroughRespond() {
        let replies = Replies()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), appVersion: "")
        bridge.respond(to: ["id": 1, "method": "clipboard.writeText", "params": ["text": "x"]], reply: replies.reply)
        XCTAssertTrue(replies.last?["result"] is NSNull)
        bridge.respond(to: ["id": 2, "method": "ui.unknown"], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "unavailable")
    }

    // MARK: Remote handler

    func testRemoteHelloListsOnlyTheRemoteSubset() {
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), appVersion: "1")
        let replies = Replies()
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]], reply: replies.reply)
        let capabilities = (replies.last?["result"] as? [String: Any])?["capabilities"] as? [String] ?? []
        XCTAssertTrue(capabilities.contains("clipboard.readText"))
        XCTAssertTrue(capabilities.contains("ui.alert"))
        XCTAssertFalse(capabilities.contains("sound.player"))
        XCTAssertFalse(capabilities.contains("sound.control"))
        XCTAssertTrue(capabilities.allSatisfy { DeviceBridge.remoteMethods.contains($0) })
    }

    func testRemoteCallsOutsideTheSubsetAreRefused() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let replies = Replies()
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "sound.player", "params": ["data": ["base64": "AQI="]]], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "unavailable")
        XCTAssertTrue(loader.loaded.isEmpty)
        bridge.respondRemote(to: ["id": 2, "owner": 1, "method": "clipboard.writeText", "params": ["text": "x"]], reply: replies.reply)
        XCTAssertTrue(replies.last?["result"] is NSNull)
        bridge.respondRemote(to: ["id": -3, "owner": 1, "method": "info"], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "ids are the page's, from 1")
        bridge.respondRemote(to: ["id": 3, "owner": 1, "method": "ui.unknown"], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "unavailable")
        bridge.respondRemote(to: ["id": 4, "method": "info"], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "a remote call names its owner")
        bridge.respondRemote(to: ["release": true], reply: replies.reply)
        XCTAssertEqual(errorCode(replies.last ?? [:]), "failed", "so does a release")
    }

    func testRemoteAndKernelPageIdsDontCollide() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let kernelPage = Replies()
        let remote = Replies()
        bridge.respond(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "kernel"]], reply: kernelPage.reply)
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "remote"]], reply: remote.reply)
        XCTAssertEqual(presenter.shown.count, 1, "one dialog at a time, across both handlers")

        bridge.respondRemote(to: ["id": 1, "cancel": true], reply: { _ in })
        XCTAssertEqual(errorCode(remote.last ?? [:]), "cancelled", "the remote cancel took its own call off the queue")
        XCTAssertTrue(kernelPage.all.isEmpty, "and left the kernel page's dialog open")
        XCTAssertEqual(presenter.closed, 0)

        _ = bridge.handle(["id": 1, "cancel": true])
        XCTAssertEqual(errorCode(kernelPage.last ?? [:]), "cancelled")
    }

    func testARemotesDialogNamesTheMachineThatAsked() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        // This device's windows name no one, as they always didn't.
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "a"]], reply: replies.reply)
        presenter.answer(.ok)
        // A machine's window says who asked (#877).
        let options = RemoteOptions(asker: "mini")
        let second = Replies()
        bridge.respondRemote(
            to: ["id": 2, "owner": 1, "method": "ui.alert", "params": ["message": "b"]],
            options: options, reply: second.reply)
        presenter.answer(.ok)
        XCTAssertEqual(presenter.askers, [nil, "mini"])
        // The dialog is the cell's, unchanged: the presenter is where it
        // says who asked.
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "b"))
        // The asker's line, as every platform shows it.
        XCTAssertEqual(Dialog.askLine("mini"), "A cell on mini asks to use this device.")
        XCTAssertEqual(Dialog.clipboardAsk("mini"), "mini asks to read your clipboard.")
        XCTAssertEqual(Dialog.clipboardAsk(nil), "A cell asks to read your clipboard.")
    }

    /// A dialog's words with the asker named (#877): the line above the
    /// cell's own words, or as the title when the dialog has none.
    func testDialogsWordsPutTheAskLineFirst() {
        let line = Dialog.askLine("mini")
        // As it always was: the title, the message, or both.
        XCTAssertEqual(Dialog.words(title: "Rename", message: nil, asker: nil), .init(title: "Rename", message: nil))
        XCTAssertEqual(Dialog.words(title: nil, message: "Done", asker: nil), .init(title: nil, message: "Done"))
        XCTAssertEqual(Dialog.words(title: "Rename", message: "Done", asker: nil), .init(title: "Rename", message: "Done"))
        // A machine's: the line above the cell's words, or the title.
        XCTAssertEqual(
            Dialog.words(title: nil, message: "Done", asker: "mini"), .init(title: line, message: "Done"))
        XCTAssertEqual(
            Dialog.words(title: "Rename", message: "Done", asker: "mini"),
            .init(title: "Rename", message: line + "\n\nDone"))
        // An empty message has nothing to go under the line.
        XCTAssertEqual(
            Dialog.words(title: "Rename", message: "", asker: "mini"), .init(title: "Rename", message: line))
        XCTAssertEqual(Dialog.words(title: nil, message: "", asker: "mini"), .init(title: line, message: nil))
        // An action sheet needn't have a message: the line goes under its title.
        XCTAssertEqual(
            Dialog.words(title: "Quality", message: nil, asker: "mini"), .init(title: "Quality", message: line))
    }

    /// A picker the cell gave no title of its own (#877): the presenter's
    /// stand-in is the asker's line's title, and with no asker there is no
    /// title at all, as on the iOS sheet before #877.
    func testAPickerWithoutATitleStandsInOnlyForAnAsker() {
        XCTAssertEqual(Dialog.pickerTitle(.date), "Choose a date")
        XCTAssertEqual(Dialog.pickerTitle(.time), "Choose a time")
        XCTAssertEqual(
            Dialog.words(title: nil, message: nil, asker: "mini", standIn: Dialog.pickerTitle(.date)),
            .init(title: "Choose a date", message: Dialog.askLine("mini")))
        XCTAssertEqual(
            Dialog.words(title: nil, message: nil, asker: nil, standIn: Dialog.pickerTitle(.date)),
            .init(title: nil, message: nil))
        // The Mac's picker named itself before #877 as well, so there the
        // stand-in is passed as the title, and shows with or without one.
        XCTAssertEqual(
            Dialog.words(title: Dialog.pickerTitle(.time), message: nil, asker: nil),
            .init(title: "Choose a time", message: nil))
    }

    /// A machine's picker, share sheet, save panel or preview sheet takes
    /// what it read or wrote to the other computer, so it asks first, naming
    /// the machine (#877): Continue shows it, Cancel answers as cancelling
    /// it does.
    func testAMachinesSheetsAskFirstNamingTheMachine() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let options = RemoteOptions(asker: "mini")
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let file: [String: Any] = ["name": "plot.png", "data": ["base64": png.base64EncodedString()]]

        let calls: [(method: String, params: [String: Any], wants: String, dialog: Dialog, answer: DialogResult)] = [
            (
                "files.pick", ["types": ["text/csv"]], "to pick files",
                .pickFiles(types: ["public.comma-separated-values-text"], multiple: false),
                .files([PickedFile(name: "a.csv", type: "text/csv", data: Data([1]))])
            ),
            (
                "photos.pick", [:], "to pick photos", .pickPhotos(limit: 1),
                .files([PickedFile(name: "p.jpg", type: "image/jpeg", data: png)])
            ),
            (
                "files.export", ["name": "out.txt", "data": ["base64": "aGk="]], "to save a file",
                .exportFile(NamedFile(name: "out.txt", data: Data("hi".utf8))), .saved
            ),
            ("share", ["text": "hi"], "to share", .share(text: "hi", url: nil, files: []), .shared),
            (
                "preview", ["files": [file]], "to show a preview",
                .preview(files: [NamedFile(name: "plot.png", data: png)]), .dismissed
            ),
        ]
        func ask(_ replies: Replies, _ id: Int, _ call: (method: String, params: [String: Any])) {
            bridge.respondRemote(
                to: ["id": id, "owner": 1, "method": call.method, "params": call.params],
                options: options, reply: replies.reply)
        }
        let confirm = { (wants: String) in
            Dialog.confirm(
                title: nil, message: "A cell on mini asks to use this device. It wants \(wants).",
                destructive: false, okLabel: "Continue")
        }

        // Continue shows the picker or sheet, and it answers the call.
        for (index, call) in calls.enumerated() {
            let replies = Replies()
            ask(replies, index + 1, (call.method, call.params))
            XCTAssertEqual(presenter.shown.last, confirm(call.wants), call.method)
            XCTAssertNil(presenter.askers.last.flatMap { $0 }, "\(call.method): the confirm's words name the machine")
            XCTAssertTrue(replies.all.isEmpty, "\(call.method): nothing shows before the person continues")
            presenter.answer(.confirmed)
            XCTAssertEqual(presenter.shown.last, call.dialog, "\(call.method): Continue shows it")
            presenter.answer(call.answer)
            XCTAssertNil(replies.last?["error"], "\(call.method): \(String(describing: replies.last))")
            XCTAssertEqual(replies.all.count, 1, call.method)
        }

        // Cancel answers as cancelling the picker itself does, and shows
        // nothing.
        for (index, call) in calls.enumerated() {
            let replies = Replies()
            ask(replies, index + 10, (call.method, call.params))
            XCTAssertEqual(presenter.shown.last, confirm(call.wants), call.method)
            let shown = presenter.shown.count
            presenter.answer(.dismissed)
            XCTAssertEqual(presenter.shown.count, shown, "\(call.method): Cancel shows no picker")
            XCTAssertNil(replies.last?["error"], "\(call.method): a cancel isn't an error")
            XCTAssertEqual(
                replies.last?["result"].map { String(describing: $0) } ?? "none",
                String(describing: call.dialog.result(.dismissed)), call.method)
        }

        // This device's own calls are as they always were: no confirm.
        let replies = Replies()
        bridge.respondRemote(
            to: ["id": 20, "owner": 1, "method": "files.pick", "params": [:]],
            reply: replies.reply)
        XCTAssertEqual(presenter.shown.last, .pickFiles(types: [], multiple: false))
        XCTAssertNil(presenter.askers.last.flatMap { $0 })
    }

    func testAMachinesClipboardReadAsksEachTime() {
        let clipboard = FakeClipboard()
        clipboard.text = "a secret"
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: clipboard, presenter: presenter, appVersion: "")
        let options = RemoteOptions(asker: "mini", confirmClipboardReads: true)
        let refused = Replies()
        bridge.respondRemote(
            to: ["id": 1, "owner": 1, "method": "clipboard.readText", "params": [:]],
            options: options, reply: refused.reply)
        XCTAssertEqual(presenter.shown.last, .clipboardRead)
        XCTAssertEqual(presenter.askers.last, "mini")
        XCTAssertTrue(refused.all.isEmpty, "nothing is read before the person answers")
        // Don't Allow is a refusal, the code a person's refusal has.
        presenter.answer(.dismissed)
        XCTAssertEqual(errorCode(refused.last ?? [:]), "denied")

        let allowed = Replies()
        bridge.respondRemote(
            to: ["id": 2, "owner": 1, "method": "clipboard.readText", "params": [:]],
            options: options, reply: allowed.reply)
        presenter.answer(.confirmed)
        XCTAssertEqual(allowed.last?["result"] as? String, "a secret")
        XCTAssertEqual(presenter.shown.count, 2, "every read asks, not just the first")

        // An image too, and this device's windows (no asker, no confirm)
        // read as they did.
        clipboard.image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let image = Replies()
        bridge.respondRemote(
            to: ["id": 3, "owner": 1, "method": "clipboard.readImage", "params": [:]],
            options: options, reply: image.reply)
        presenter.answer(.confirmed)
        XCTAssertNotNil(image.last?["result"])
        let unasked = Replies()
        bridge.respondRemote(to: ["id": 4, "owner": 1, "method": "clipboard.readText", "params": [:]], reply: unasked.reply)
        XCTAssertEqual(unasked.last?["result"] as? String, "a secret")
        XCTAssertEqual(presenter.shown.count, 3)
    }

    // MARK: Muting a remote host (ganymede-ui#1222)

    private let mini = RemoteHost(key: "machine:mini", name: "mini")
    private let io = RemoteHost(key: "machine:io", name: "io")

    private func remoteAlert(
        _ bridge: DeviceBridge, _ id: Int, _ host: RemoteHost?, _ replies: Replies, asker: String? = nil
    ) {
        bridge.respondRemote(
            to: ["id": id, "owner": 1, "method": "ui.alert", "params": ["message": "\(id)"]],
            options: RemoteOptions(asker: asker, host: host), reply: replies.reply)
    }

    func testMutingFromARemoteDialogFailsTheHostsCallsAndRefusesItUntilUnmuted() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let mutes = RemoteMutes()
        bridge.mutes = mutes
        let first = Replies(), second = Replies(), other = Replies(), kernelPage = Replies()
        remoteAlert(bridge, 1, mini, first)
        remoteAlert(bridge, 2, mini, second)
        remoteAlert(bridge, 3, io, other)
        bridge.respond(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "kernel"]], reply: kernelPage.reply)
        XCTAssertEqual(presenter.shown.count, 1)
        XCTAssertEqual(presenter.mutes, ["mini"], "the dialog offers to mute the host that asked")

        presenter.answer(.muted)
        XCTAssertEqual(errorCode(first.last ?? [:]), "unavailable")
        XCTAssertEqual(errorCode(second.last ?? [:]), "unavailable", "the host's waiting dialog goes without showing")
        XCTAssertEqual(first.all.count, 1, "answered once")
        XCTAssertTrue(mutes.isMuted(mini.key))
        XCTAssertEqual(mutes.hosts, [mini])
        // Another host's dialog, and the kernel page's, show in turn.
        XCTAssertEqual(presenter.shown.count, 2)
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "3"))
        XCTAssertEqual(presenter.mutes.last, "io")
        presenter.answer(.ok)
        XCTAssertTrue(other.last?["result"] is NSNull)
        XCTAssertEqual(presenter.mutes.last, .some(nil), "the kernel page's own dialog offers no mute")
        presenter.answer(.ok)
        XCTAssertTrue(kernelPage.last?["result"] is NSNull)

        // Muted: the next call and a re-announce's hello are refused, with
        // no dialog. A cancel still goes through.
        let later = Replies()
        remoteAlert(bridge, 4, mini, later)
        XCTAssertEqual(errorCode(later.last ?? [:]), "unavailable")
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]], options: RemoteOptions(host: mini), reply: later.reply)
        XCTAssertEqual(errorCode(later.last ?? [:]), "unavailable", "the announce gets no link")
        bridge.respondRemote(to: ["id": 4, "cancel": true], options: RemoteOptions(host: mini), reply: later.reply)
        XCTAssertNil(later.last?["error"])
        XCTAssertEqual(presenter.shown.count, 3)
        // Another host is answered as before.
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]], options: RemoteOptions(host: io), reply: later.reply)
        XCTAssertNotNil(later.last?["result"])

        mutes.unmute(mini.key)
        let again = Replies()
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]], options: RemoteOptions(host: mini), reply: again.reply)
        XCTAssertNotNil(again.last?["result"], "unmuted: answered again")
        remoteAlert(bridge, 5, mini, again)
        XCTAssertEqual(presenter.shown.count, 4)
        presenter.answer(.ok)
        XCTAssertTrue(again.last?["result"] is NSNull)
    }

    func testAMuteClosesTheHostsDialogInEveryWindow() {
        let mutes = RemoteMutes()
        let presenterA = FakePresenter(), presenterB = FakePresenter()
        let windowA = DeviceBridge(clipboard: FakeClipboard(), presenter: presenterA, appVersion: "")
        let windowB = DeviceBridge(clipboard: FakeClipboard(), presenter: presenterB, appVersion: "")
        windowA.mutes = mutes
        windowB.mutes = mutes
        let a = Replies(), b = Replies(), bWaiting = Replies()
        remoteAlert(windowA, 1, mini, a)
        remoteAlert(windowB, 1, mini, b)
        remoteAlert(windowB, 2, mini, bWaiting)
        presenterA.answer(.muted)
        XCTAssertEqual(errorCode(a.last ?? [:]), "unavailable")
        XCTAssertEqual(errorCode(b.last ?? [:]), "unavailable", "the other window's showing dialog closes")
        XCTAssertEqual(presenterB.closed, 1)
        XCTAssertEqual(errorCode(bWaiting.last ?? [:]), "unavailable")
        XCTAssertEqual(presenterB.shown.count, 1, "and its waiting one never shows")
        // A late answer from the closed dialog is dropped.
        presenterB.answer(.ok)
        XCTAssertEqual(b.all.count, 1)
    }

    func testWithoutMutesOrAHostNoMuteIsOffered() {
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, appVersion: "")
        let replies = Replies()
        // A host, but no list: nothing to mute into.
        remoteAlert(bridge, 1, mini, replies)
        XCTAssertEqual(presenter.mutes, [nil])
        // A presenter's mute with nothing offered is a dismissal.
        presenter.answer(.muted)
        XCTAssertTrue(replies.last?["result"] is NSNull)
        // A list, but no host: this window names none.
        bridge.mutes = RemoteMutes()
        remoteAlert(bridge, 2, nil, replies)
        XCTAssertEqual(presenter.mutes, [nil, nil])
        presenter.answer(.ok)
        XCTAssertTrue(bridge.mutes?.hosts.isEmpty == true)
    }

    func testAMachinesClipboardConfirmAndSheetConsentOfferTheMute() {
        let clipboard = FakeClipboard()
        clipboard.text = "a secret"
        let presenter = FakePresenter()
        let bridge = DeviceBridge(clipboard: clipboard, presenter: presenter, appVersion: "")
        let mutes = RemoteMutes()
        bridge.mutes = mutes
        let options = RemoteOptions(asker: "mini", confirmClipboardReads: true, host: mini)
        let read = Replies()
        bridge.respondRemote(
            to: ["id": 1, "owner": 1, "method": "clipboard.readText", "params": [:]],
            options: options, reply: read.reply)
        XCTAssertEqual(presenter.shown.last, .clipboardRead)
        XCTAssertEqual(presenter.mutes.last, "mini")
        presenter.answer(.muted)
        XCTAssertEqual(errorCode(read.last ?? [:]), "unavailable")
        XCTAssertNil(read.last?["result"], "nothing was read")

        mutes.unmute(mini.key)
        let pick = Replies()
        bridge.respondRemote(
            to: ["id": 2, "owner": 1, "method": "files.pick", "params": [:]],
            options: options, reply: pick.reply)
        XCTAssertEqual(presenter.mutes.last, "mini", "a machine's consent before a picker offers it too")
        presenter.answer(.muted)
        XCTAssertEqual(errorCode(pick.last ?? [:]), "unavailable")
        XCTAssertEqual(presenter.shown.count, 2, "no picker after a mute")
    }

    func testRemoteMutesKeepsEachHostOnceAndForgetsGoneBridges() {
        let mutes = RemoteMutes()
        mutes.mute(mini)
        mutes.mute(mini)
        mutes.mute(io)
        XCTAssertEqual(mutes.hosts, [mini, io])
        XCTAssertEqual(mutes.host(io.key), io)
        mutes.unmute(mini.key)
        mutes.unmute(mini.key)
        XCTAssertEqual(mutes.hosts, [io])
        XCTAssertFalse(mutes.isMuted(mini.key))
        // A bridge that went (its window closed) is held weakly: a mute
        // after it has gone reaches only the bridges still there.
        do {
            let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), appVersion: "")
            bridge.mutes = mutes
        }
        mutes.mute(mini)
        XCTAssertTrue(mutes.isMuted(mini.key))
        XCTAssertEqual(Dialog.muteTitle("mini"), "Mute mini for This Session")
        XCTAssertTrue(RemoteMutes.message(mini).hasPrefix("mini is muted for this session"))
    }

    func testARemoteReleaseStopsOnlyItsOwnSounds() {
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: FakePresenter(), sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        _ = bridge.handle(["owner": 1, "method": "sound.play", "params": ["data": audio]])
        let kernelSound = loader.loaded.last
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "sound.play", "params": ["data": audio]], reply: { _ in })
        let remoteSound = loader.loaded.last
        bridge.respondRemote(to: ["owner": 1, "release": true], reply: { _ in })
        XCTAssertEqual(remoteSound?.isPlaying, false)
        XCTAssertEqual(kernelSound?.isPlaying, true)
    }
    func testDropPageLeavesTheRemoteHandlersCalls() {
        let presenter = FakePresenter()
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        let kernelPage = Replies()
        let remote = Replies()
        bridge.respond(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "kernel"]], reply: kernelPage.reply)
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "remote"]], reply: remote.reply)
        _ = bridge.handle(["owner": 1, "method": "sound.play", "params": ["data": audio]])
        let kernelSound = loader.loaded.last
        bridge.respondRemote(to: ["id": 2, "owner": 1, "method": "sound.play", "params": ["data": audio]], reply: { _ in })
        let remoteSound = loader.loaded.last

        bridge.dropPage()
        XCTAssertEqual(errorCode(kernelPage.last ?? [:]), "cancelled")
        XCTAssertEqual(presenter.closed, 1, "the kernel page's dialog closed")
        XCTAssertTrue(remote.all.isEmpty, "the remote dialog still waits")
        XCTAssertEqual(kernelSound?.isPlaying, false)
        XCTAssertEqual(remoteSound?.isPlaying, true)

        presenter.finishClosing()
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "remote"))
        presenter.answer(.ok)
        XCTAssertNotNil(remote.last?["result"], "and is answered")
    }

    func testDropRemoteLeavesTheKernelPagesCalls() {
        let presenter = FakePresenter()
        let loader = FakeSoundLoader()
        let bridge = DeviceBridge(clipboard: FakeClipboard(), presenter: presenter, sounds: loader, appVersion: "")
        let audio: [String: Any] = ["base64": "AQI="]
        let kernelPage = Replies()
        let remote = Replies()
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "remote"]], reply: remote.reply)
        bridge.respond(to: ["id": 1, "owner": 1, "method": "ui.alert", "params": ["message": "kernel"]], reply: kernelPage.reply)
        _ = bridge.handle(["method": "sound.play", "params": ["data": audio]])
        let kernelSound = loader.loaded.last
        bridge.respondRemote(to: ["id": 2, "owner": 1, "method": "sound.play", "params": ["data": audio]], reply: { _ in })
        let remoteSound = loader.loaded.last

        bridge.dropRemote()
        XCTAssertEqual(errorCode(remote.last ?? [:]), "cancelled")
        XCTAssertTrue(kernelPage.all.isEmpty, "the kernel page's dialog still waits")
        XCTAssertEqual(remoteSound?.isPlaying, false)
        XCTAssertEqual(kernelSound?.isPlaying, true, "an owner-less sound is the kernel page's")

        presenter.finishClosing()
        XCTAssertEqual(presenter.shown.last, .alert(title: nil, message: "kernel"))
    }
}
