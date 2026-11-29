import CoreGraphics
@testable import DeviceBridge
import XCTest

/// Calendar events in memory, with the permission the test sets.
@MainActor
private final class FakeCalendar: CalendarStore {
    var status: PermissionStatus
    var answer: PermissionStatus = .authorized
    var prompts = 0
    var calendarsList = [
        EventCalendar(id: "work", title: "Work", color: "#1E88E5", readOnly: false, source: "iCloud", isDefault: true),
        EventCalendar(id: "home", title: "Home", color: "#43A047", readOnly: false, source: "iCloud", isDefault: false),
        EventCalendar(id: "hols", title: "Holidays", color: nil, readOnly: true, source: nil, isDefault: false),
    ]
    var stored: [CalendarEventRecord] = []
    var lastLimit: Int?
    private var next = 0

    init(_ status: PermissionStatus) {
        self.status = status
    }

    func request(_ done: @escaping @MainActor (PermissionStatus) -> Void) {
        if status == .notDetermined {
            prompts += 1
            status = answer
        }
        done(status)
    }

    func calendars(_ done: @escaping @MainActor (Result<[EventCalendar], DeviceCallError>) -> Void) {
        done(.success(calendarsList))
    }

    func events(
        start: Date, end: Date, calendar: String?, limit: Int,
        done: @escaping @MainActor (Result<[CalendarEventRecord], DeviceCallError>) -> Void
    ) {
        lastLimit = limit
        if let calendar, !calendarsList.contains(where: { $0.id == calendar }) {
            done(.failure(DeviceCallError("failed", "calendar.events: there is no event calendar \(calendar)")))
            return
        }
        let filtered = stored.filter { e in
            (calendar.map { e.calendar == $0 } ?? true) && e.end >= start && e.start <= end
        }.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.end != rhs.end { return lhs.end < rhs.end }
            return lhs.id < rhs.id
        }
        done(.success(Array(filtered.prefix(limit))))
    }

    func add(_ input: CalendarEventInput, done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void) {
        let calID = input.calendar ?? calendarsList.first(where: \.isDefault)?.id
        guard let calID, let cal = calendarsList.first(where: { $0.id == calID }), !cal.readOnly else {
            done(.failure(DeviceCallError("failed", "calendar.add: there is no writable calendar \(calID ?? "default")")))
            return
        }
        next += 1
        let record = CalendarEventRecord(
            id: "e\(next)", title: input.title, start: input.start, end: input.end,
            allDay: input.allDay, calendar: cal.id, location: input.location,
            notes: input.notes, url: input.url
        )
        stored.append(record)
        done(.success(record))
    }

    func update(
        _ id: String, _ patch: CalendarEventPatch,
        done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void
    ) {
        guard let index = stored.firstIndex(where: { $0.id == id }) else {
            done(.failure(DeviceCallError("failed", "calendar.update: there is no event \(id)")))
            return
        }
        var current = stored[index]
        if calendarsList.first(where: { $0.id == current.calendar })?.readOnly == true {
            done(.failure(DeviceCallError("failed", "calendar.update: calendar is read-only")))
            return
        }
        let effectiveStart = patch.start ?? current.start
        let effectiveEnd = patch.end ?? current.end
        guard effectiveEnd >= effectiveStart else {
            done(.failure(DeviceCallError("failed", "calendar.update: end must not be before start")))
            return
        }
        if let calID = patch.calendar {
            guard let cal = calendarsList.first(where: { $0.id == calID }), !cal.readOnly else {
                done(.failure(DeviceCallError("failed", "calendar.update: there is no writable calendar \(calID)")))
                return
            }
            current.calendar = cal.id
        }
        if let title = patch.title { current.title = title }
        if let allDay = patch.allDay { current.allDay = allDay }
        if let start = patch.start { current.start = start }
        if let end = patch.end { current.end = end }
        switch patch.location {
        case .unchanged: break
        case let .set(value): current.location = value
        case .clear: current.location = nil
        }
        switch patch.notes {
        case .unchanged: break
        case let .set(value): current.notes = value
        case .clear: current.notes = nil
        }
        switch patch.url {
        case .unchanged: break
        case let .set(value): current.url = value
        case .clear: current.url = nil
        }
        stored[index] = current
        done(.success(current))
    }

    func delete(_ id: String, done: @escaping @MainActor (Result<Bool, DeviceCallError>) -> Void) {
        guard let index = stored.firstIndex(where: { $0.id == id }) else {
            done(.success(false))
            return
        }
        if calendarsList.first(where: { $0.id == stored[index].calendar })?.readOnly == true {
            done(.failure(DeviceCallError("failed", "calendar.delete: calendar is read-only")))
            return
        }
        stored.remove(at: index)
        done(.success(true))
    }
}

@MainActor
private final class CalendarAsking: LedgerPrompter {
    var answer: LedgerAnswer? = .always
    var asked = 0
    func askPermission(_ capability: String, notebook: String, id: Int, answer: @escaping @MainActor (LedgerAnswer?) -> Void) {
        asked += 1
        answer(self.answer)
    }

    func dismissPermission(_ id: Int) {}
}

@MainActor
final class CalendarTests: XCTestCase {
    private let prompter = CalendarAsking()
    private var nextID = 0

    private func bridge(_ store: FakeCalendar) -> DeviceBridge {
        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.ledgerPrompter = prompter
        bridge.setNotebook("plan.ipynb", for: 1)
        bridge.addCalendar(store)
        return bridge
    }

    private func call(_ bridge: DeviceBridge, _ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        nextID += 1
        var answer: [String: Any]?
        bridge.respond(to: ["id": nextID, "owner": 1, "method": method, "params": params]) { answer = $0 }
        return answer
    }

    private func errorCode(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    func testHelloListsTheNamespaceAndNeverOnRemote() {
        let b = bridge(FakeCalendar(.authorized))
        let capabilities = b.capabilities
        let methods = ["calendars", "events", "add", "update", "delete", "authorizationStatus", "requestAuthorization"]
        for method in methods {
            XCTAssertTrue(capabilities.contains("calendar.\(method)"), method)
            XCTAssertFalse(DeviceBridge.remoteMethods.contains("calendar.\(method)"), method)
        }
        var remoteReply: [String: Any]?
        b.respondRemote(to: ["id": 1, "owner": 1, "method": "calendar.calendars", "params": [:]]) { remoteReply = $0 }
        XCTAssertEqual(errorCode(remoteReply), "unavailable")
    }

    func testAuthorizationTrioAndLedgerGating() {
        let store = FakeCalendar(.notDetermined)
        let b = bridge(store)
        XCTAssertEqual(call(b, "calendar.authorizationStatus")?["result"] as? String, "notDetermined")
        XCTAssertEqual(call(b, "calendar.requestAuthorization")?["result"] as? String, "authorized")
        XCTAssertEqual(store.prompts, 1)
        XCTAssertEqual(prompter.asked, 1)
        XCTAssertEqual(call(b, "calendar.authorizationStatus")?["result"] as? String, "authorized")

        // Ledger denial reads as denied without prompting the system.
        prompter.answer = .deny
        let deniedStore = FakeCalendar(.notDetermined)
        let deniedBridge = bridge(deniedStore)
        XCTAssertEqual(call(deniedBridge, "calendar.requestAuthorization")?["result"] as? String, "denied")
        XCTAssertEqual(deniedStore.prompts, 0)
        XCTAssertEqual(call(deniedBridge, "calendar.authorizationStatus")?["result"] as? String, "denied")
    }

    func testCalendarsAddEventsUpdateAndDelete() throws {
        let store = FakeCalendar(.notDetermined)
        let b = bridge(store)

        let lists = try XCTUnwrap(call(b, "calendar.calendars")?["result"] as? [[String: Any]])
        XCTAssertEqual(lists.count, 3)
        XCTAssertEqual(lists[0]["id"] as? String, "work")
        XCTAssertEqual(lists[0]["color"] as? String, "#1E88E5")
        XCTAssertEqual(lists[0]["readOnly"] as? Bool, false)
        XCTAssertEqual(lists[0]["source"] as? String, "iCloud")
        XCTAssertEqual(lists[0]["isDefault"] as? Bool, true)
        XCTAssertEqual(lists[2]["readOnly"] as? Bool, true)
        XCTAssertNil(lists[2]["color"])
        XCTAssertNil(lists[2]["source"])
        XCTAssertEqual(store.prompts, 1)

        // Add timed event on default calendar and all-day event on home calendar.
        let added = try XCTUnwrap(call(b, "calendar.add", ["event": [
            "title": "Standup",
            "start": "2026-12-01T17:00:00Z",
            "end": "2026-12-01T17:30:00Z",
            "location": "Room 4",
            "notes": "Bring updates",
            "url": "https://example.com/standup",
        ]])?["result"] as? [String: Any])
        let id1 = try XCTUnwrap(added["id"] as? String)
        XCTAssertEqual(added["calendar"] as? String, "work")
        XCTAssertEqual(added["allDay"] as? Bool, false)
        XCTAssertEqual(added["location"] as? String, "Room 4")
        XCTAssertEqual(added["url"] as? String, "https://example.com/standup")

        _ = try XCTUnwrap(call(b, "calendar.add", ["event": [
            "title": "Offsite",
            "start": "2026-12-01T00:00:00Z",
            "end": "2026-12-01T00:00:00Z",
            "allDay": true,
            "calendar": "home",
        ]])?["result"] as? [String: Any])

        // Range query sorts by start time, applies calendar filter and limit.
        let all = try XCTUnwrap(call(b, "calendar.events", [
            "start": "2026-12-01T00:00:00Z",
            "end": "2026-12-02T00:00:00Z",
        ])?["result"] as? [[String: Any]])
        XCTAssertEqual(all.map { $0["title"] as? String }, ["Offsite", "Standup"])
        XCTAssertEqual(store.lastLimit, DeviceBridge.calendarDefaultLimit)

        let limited = try XCTUnwrap(call(b, "calendar.events", [
            "start": "2026-12-01T00:00:00Z",
            "end": "2026-12-02T00:00:00Z",
            "limit": 1,
        ])?["result"] as? [[String: Any]])
        XCTAssertEqual(limited.map { $0["title"] as? String }, ["Offsite"])

        let homeOnly = try XCTUnwrap(call(b, "calendar.events", [
            "start": "2026-12-01T00:00:00Z",
            "end": "2026-12-02T00:00:00Z",
            "calendar": "home",
        ])?["result"] as? [[String: Any]])
        XCTAssertEqual(homeOnly.map { $0["title"] as? String }, ["Offsite"])

        // Update title, move calendar, and clear optional fields with NSNull.
        let updated = try XCTUnwrap(call(b, "calendar.update", [
            "id": id1,
            "patch": [
                "title": "Weekly Standup",
                "calendar": "home",
                "location": NSNull(),
                "notes": "",
                "url": NSNull(),
            ],
        ])?["result"] as? [String: Any])
        XCTAssertEqual(updated["title"] as? String, "Weekly Standup")
        XCTAssertEqual(updated["calendar"] as? String, "home")
        XCTAssertNil(updated["location"])
        XCTAssertNil(updated["notes"])
        XCTAssertNil(updated["url"])

        // Updating only end to before existing start fails.
        XCTAssertEqual(
            errorCode(call(b, "calendar.update", ["id": id1, "patch": ["end": "2026-12-01T16:00:00Z"]])),
            "failed"
        )
        // Updating missing event fails.
        XCTAssertEqual(
            errorCode(call(b, "calendar.update", ["id": "missing", "patch": ["title": "Nope"]])),
            "failed"
        )
        // Adding to read-only calendar fails.
        XCTAssertEqual(
            errorCode(call(b, "calendar.add", ["event": [
                "title": "Nope",
                "start": "2026-12-01T09:00:00Z",
                "end": "2026-12-01T10:00:00Z",
                "calendar": "hols",
            ]])),
            "failed"
        )

        // Delete existing returns true; deleting again returns false.
        XCTAssertEqual(call(b, "calendar.delete", ["id": id1])?["result"] as? Bool, true)
        XCTAssertEqual(call(b, "calendar.delete", ["id": id1])?["result"] as? Bool, false)
    }

    func testWriteOnlyAddsButDoesntRead() {
        let store = FakeCalendar(.writeOnly)
        let b = bridge(store)
        XCTAssertNotNil(call(b, "calendar.add", ["event": [
            "title": "Quick note",
            "start": "2026-12-01T09:00:00Z",
            "end": "2026-12-01T10:00:00Z",
        ]])?["result"] as? [String: Any])
        XCTAssertEqual(errorCode(call(b, "calendar.calendars")), "denied")
        XCTAssertEqual(errorCode(call(b, "calendar.events", ["start": "2026-12-01T00:00:00Z", "end": "2026-12-02T00:00:00Z"])), "denied")
        XCTAssertEqual(errorCode(call(b, "calendar.update", ["id": "e1", "patch": ["title": "x"]])), "denied")
        XCTAssertEqual(errorCode(call(b, "calendar.delete", ["id": "e1"])), "denied")
        XCTAssertEqual(store.stored.count, 1)
    }

    func testBadCallsFailBeforeAnyPrompt() {
        let store = FakeCalendar(.notDetermined)
        let b = bridge(store)
        let validStart = "2026-12-01T09:00:00Z"
        let validEnd = "2026-12-01T10:00:00Z"
        for (method, params) in [
            ("calendar.events", [:]),
            ("calendar.events", ["start": "tomorrow", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01", "end": validEnd]),
            ("calendar.events", ["start": "2026-02-30T00:00:00Z", "end": validEnd]),
            ("calendar.events", ["start": validStart, "end": "2026-02-30T00:00:00Z"]),
            ("calendar.events", ["start": validStart, "end": "2026-12-01T09:00:00+00:60"]),
            ("calendar.events", ["start": "0000-01-01T00:00:00Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T24:00:00Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T25:00:00Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:60:00Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:60Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:00+25:00", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:00+00:60", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:00+0800", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:00.Z", "end": validEnd]),
            ("calendar.events", ["start": "2026-12-01T09:00:00Z extra", "end": validEnd]),
            ("calendar.events", ["start": validEnd, "end": validStart]),
            ("calendar.events", ["start": validStart, "end": validEnd, "calendar": ""]),
            ("calendar.events", ["start": validStart, "end": validEnd, "calendar": 3]),
            ("calendar.events", ["start": validStart, "end": validEnd, "limit": 0]),
            ("calendar.events", ["start": validStart, "end": validEnd, "limit": 1001]),
            ("calendar.events", ["start": validStart, "end": validEnd, "limit": 1.5]),
            ("calendar.events", ["start": validStart, "end": validEnd, "limit": true]),
            ("calendar.add", [:]),
            ("calendar.add", ["event": ["start": validStart, "end": validEnd]]),
            ("calendar.add", ["event": ["title": "   ", "start": validStart, "end": validEnd]]),
            ("calendar.add", ["event": ["title": "a", "start": "bad", "end": validEnd]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": "2026-02-30T00:00:00Z"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": "2026-12-01T09:00:00+00:60"]]),
            ("calendar.add", ["event": ["title": "a", "start": validEnd, "end": validStart]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "allDay": "yes"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "allDay": 1]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "allDay": 0]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "calendar": ""]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "location": 42]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "notes": 42]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": ""]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "https://"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "http:///path"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "https:///path"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "https:foo"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "javascript:alert(1)"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "file:///etc/passwd"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "https://example.com/a b"]]),
            ("calendar.add", ["event": ["title": "a", "start": validStart, "end": validEnd, "url": "https://example.com/a\u{0007}b"]]),
            ("calendar.update", [:]),
            ("calendar.update", ["id": "", "patch": ["title": "x"]]),
            ("calendar.update", ["id": "e1"]),
            ("calendar.update", ["id": "e1", "patch": ["title": " "]]),
            ("calendar.update", ["id": "e1", "patch": ["title": NSNull()]]),
            ("calendar.update", ["id": "e1", "patch": ["start": "2026-02-30T00:00:00Z"]]),
            ("calendar.update", ["id": "e1", "patch": ["end": "2026-02-30T00:00:00Z"]]),
            ("calendar.update", ["id": "e1", "patch": ["end": "2026-12-01T09:00:00+00:60"]]),
            ("calendar.update", ["id": "e1", "patch": ["start": validEnd, "end": validStart]]),
            ("calendar.update", ["id": "e1", "patch": ["allDay": "no"]]),
            ("calendar.update", ["id": "e1", "patch": ["allDay": 1]]),
            ("calendar.update", ["id": "e1", "patch": ["allDay": 0]]),
            ("calendar.update", ["id": "e1", "patch": ["calendar": ""]]),
            ("calendar.update", ["id": "e1", "patch": ["location": 1]]),
            ("calendar.update", ["id": "e1", "patch": ["notes": 1]]),
            ("calendar.update", ["id": "e1", "patch": ["url": "ftp://example.com"]]),
            ("calendar.update", ["id": "e1", "patch": ["url": "https:///path"]]),
            ("calendar.update", ["id": "e1", "patch": ["url": ""]]),
            ("calendar.delete", [:]),
            ("calendar.delete", ["id": ""]),
            ("calendar.delete", ["id": 1]),
        ] as [(String, [String: Any])] {
            XCTAssertEqual(errorCode(call(b, method, params)), "failed", "\(method) \(params)")
        }
        XCTAssertEqual(store.prompts, 0)
        XCTAssertEqual(prompter.asked, 0)
    }

    func testRefusals() {
        let store = FakeCalendar(.notDetermined)
        store.answer = .denied
        XCTAssertEqual(errorCode(call(bridge(store), "calendar.calendars")), "denied")
        prompter.answer = .deny
        let asked = FakeCalendar(.notDetermined)
        XCTAssertEqual(
            errorCode(call(bridge(asked), "calendar.add", ["event": [
                "title": "a", "start": "2026-12-01T09:00:00Z", "end": "2026-12-01T10:00:00Z",
            ]])),
            "denied"
        )
        XCTAssertEqual(asked.prompts, 0)
    }

    func testEventKitStatusesAndColorHex() {
        XCTAssertEqual(SystemCalendarStore.status(.fullAccess), .authorized)
        XCTAssertEqual(SystemCalendarStore.status(.writeOnly), .writeOnly)
        XCTAssertEqual(SystemCalendarStore.status(.denied), .denied)
        XCTAssertEqual(SystemCalendarStore.status(.restricted), .restricted)
        XCTAssertEqual(SystemCalendarStore.status(.notDetermined), .notDetermined)

        XCTAssertNil(SystemCalendarStore.colorHex(nil))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let blue = CGColor(colorSpace: srgb, components: [0.1176, 0.5333, 0.8980, 1.0])
        XCTAssertEqual(SystemCalendarStore.colorHex(blue), "#1E88E5")
        let gray = CGColor(colorSpace: CGColorSpaceCreateDeviceGray(), components: [0.5, 1.0])
        XCTAssertNotNil(SystemCalendarStore.colorHex(gray))
    }

    func testOffsetDateRoundTrips() throws {
        let store = FakeCalendar(.authorized)
        let b = bridge(store)
        let added = try XCTUnwrap(call(b, "calendar.add", ["event": [
            "title": "West coast",
            "start": "2026-12-01T09:00:00-08:00",
            "end": "2026-12-01T10:30:00.500-08:00",
        ]])?["result"] as? [String: Any])
        let start = try XCTUnwrap(added["start"] as? String)
        let end = try XCTUnwrap(added["end"] as? String)
        XCTAssertEqual(Dialog.parseDate(start), Dialog.parseDate("2026-12-01T17:00:00.000Z"))
        XCTAssertEqual(Dialog.parseDate(end), Dialog.parseDate("2026-12-01T18:30:00.500Z"))
    }

    func testLowercaseTZAndNonASCIIURLsRoundTrip() throws {
        let store = FakeCalendar(.authorized)
        let b = bridge(store)
        let added = try XCTUnwrap(call(b, "calendar.add", ["event": [
            "title": "Montréal",
            "start": "2026-12-01t09:00:00z",
            "end": "2026-12-01t10:30:00.250z",
            "url": "https://en.wikipedia.org/wiki/Montréal",
        ]])?["result"] as? [String: Any])
        let id = try XCTUnwrap(added["id"] as? String)
        XCTAssertEqual(Dialog.parseDate(try XCTUnwrap(added["start"] as? String)), Dialog.parseDate("2026-12-01T09:00:00.000Z"))
        XCTAssertEqual(Dialog.parseDate(try XCTUnwrap(added["end"] as? String)), Dialog.parseDate("2026-12-01T10:30:00.250Z"))
        XCTAssertEqual(added["url"] as? String, "https://en.wikipedia.org/wiki/Montr%C3%A9al")

        let found = try XCTUnwrap(call(b, "calendar.events", [
            "start": "2026-12-01t00:00:00z",
            "end": "2026-12-02t00:00:00z",
        ])?["result"] as? [[String: Any]])
        XCTAssertEqual(found.map { $0["id"] as? String }, [id])

        // Bracketed WHATWG-valid path and year 0050 also round-trip cleanly.
        let updated = try XCTUnwrap(call(b, "calendar.update", [
            "id": id,
            "patch": [
                "start": "0050-01-01t00:00:00z",
                "end": "0050-01-01t01:00:00z",
                "url": "https://example.com/a[1]",
            ],
        ])?["result"] as? [String: Any])
        XCTAssertEqual(updated["url"] as? String, "https://example.com/a%5B1%5D")
    }

    func testStoreResetTransitions() {
        XCTAssertTrue(SystemCalendarStore.needsReset(from: .notDetermined, to: .authorized))
        XCTAssertTrue(SystemCalendarStore.needsReset(from: .writeOnly, to: .authorized))
        XCTAssertTrue(SystemCalendarStore.needsReset(from: .denied, to: .authorized))
        XCTAssertFalse(SystemCalendarStore.needsReset(from: .authorized, to: .authorized))
        XCTAssertFalse(SystemCalendarStore.needsReset(from: .notDetermined, to: .writeOnly))
        XCTAssertFalse(SystemCalendarStore.needsReset(from: .notDetermined, to: .denied))
    }
}
