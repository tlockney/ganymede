import CoreGraphics
import EventKit
import Foundation

// `device.calendar` (docs/protocol.md, "Calendar"): the person's
// event calendars and events, over EventKit. Every method needs the
// calendar permission (and the ledger's grant). With write-only access,
// only `add` goes through. No recurrence, alarms or attendees. The app
// turns the namespace on with `DeviceBridge.addCalendar()`.

/// An event calendar.
public struct EventCalendar: Equatable, Sendable {
    public let id: String
    public let title: String
    /// The calendar's colour as `#RRGGBB`, when available.
    public let color: String?
    /// `true` when events can't be added, edited or deleted in this calendar.
    public let readOnly: Bool
    /// The account or source title (such as `"iCloud"`), when available.
    public let source: String?
    /// Where `add` puts an event without a calendar.
    public let isDefault: Bool

    public init(
        id: String, title: String, color: String? = nil, readOnly: Bool = false,
        source: String? = nil, isDefault: Bool = false
    ) {
        self.id = id
        self.title = title
        self.color = color
        self.readOnly = readOnly
        self.source = source
        self.isDefault = isDefault
    }
}

/// One calendar event, as cells see it.
public struct CalendarEventRecord: Equatable, Sendable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var calendar: String
    public var location: String?
    public var notes: String?
    public var url: URL?

    public init(
        id: String, title: String, start: Date, end: Date, allDay: Bool = false,
        calendar: String, location: String? = nil, notes: String? = nil, url: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.calendar = calendar
        self.location = location
        self.notes = notes
        self.url = url
    }
}

/// An event to add with `device.calendar.add`.
public struct CalendarEventInput: Equatable, Sendable {
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var calendar: String?
    public var location: String?
    public var notes: String?
    public var url: URL?

    public init(
        title: String, start: Date, end: Date, allDay: Bool = false,
        calendar: String? = nil, location: String? = nil, notes: String? = nil, url: URL? = nil
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.calendar = calendar
        self.location = location
        self.notes = notes
        self.url = url
    }
}

/// A clearable optional field in `CalendarEventPatch`.
public enum CalendarPatchValue<T: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case set(T)
    case clear
}

/// Fields to update on an existing event with `device.calendar.update`.
public struct CalendarEventPatch: Equatable, Sendable {
    public var title: String?
    public var start: Date?
    public var end: Date?
    public var allDay: Bool?
    public var calendar: String?
    public var location: CalendarPatchValue<String>
    public var notes: CalendarPatchValue<String>
    public var url: CalendarPatchValue<URL>

    public init(
        title: String? = nil, start: Date? = nil, end: Date? = nil, allDay: Bool? = nil,
        calendar: String? = nil, location: CalendarPatchValue<String> = .unchanged,
        notes: CalendarPatchValue<String> = .unchanged, url: CalendarPatchValue<URL> = .unchanged
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.calendar = calendar
        self.location = location
        self.notes = notes
        self.url = url
    }
}

/// The calendar store, and its permission, behind a protocol so tests
/// needn't touch the person's calendars. Each `done` gets the result or
/// the error for the cell.
@MainActor
public protocol CalendarStore: Permission {
    func calendars(_ done: @escaping @MainActor (Result<[EventCalendar], DeviceCallError>) -> Void)
    /// Events overlapping `start...end`, in `calendar` (every calendar when nil),
    /// sorted by start time and capped at `limit`.
    func events(
        start: Date, end: Date, calendar: String?, limit: Int,
        done: @escaping @MainActor (Result<[CalendarEventRecord], DeviceCallError>) -> Void
    )
    /// Adds `event` and answers the saved event record.
    func add(_ event: CalendarEventInput, done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void)
    /// Updates the event `id` with `patch` and answers the updated record.
    func update(_ id: String, _ patch: CalendarEventPatch, done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void)
    /// Deletes the event `id`: true, or false when there is none.
    func delete(_ id: String, done: @escaping @MainActor (Result<Bool, DeviceCallError>) -> Void)
}

/// EventKit. Queries, writes and authorization resets run off the main thread on a serial queue.
@MainActor
public final class SystemCalendarStore: CalendarStore {
    /// Holds the `EKEventStore` and last observed authorization status; accessed
    /// exclusively on `queue` so EventKit I/O and `reset()` stay serialized.
    private final class QueueState: @unchecked Sendable {
        let store = EKEventStore()
        var lastStatus: PermissionStatus = .notDetermined
    }

    private let state = QueueState()
    private let queue = DispatchQueue(label: "ganymede.device.calendar")

    public init() {}

    public var status: PermissionStatus {
        Self.status(EKEventStore.authorizationStatus(for: .event))
    }

    nonisolated static func status(_ status: EKAuthorizationStatus) -> PermissionStatus {
        SystemReminderStore.status(status)
    }

    nonisolated static func needsReset(from previous: PermissionStatus, to current: PermissionStatus) -> Bool {
        current == .authorized && previous != .authorized
    }

    public func request(_ done: @escaping @MainActor (PermissionStatus) -> Void) {
        // Without the usage description the system ends the app instead
        // of asking: answer with the status as it is.
        guard status == .notDetermined,
              Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil
        else {
            done(status)
            return
        }
        let queue = self.queue
        let state = self.state
        queue.async {
            state.store.requestFullAccessToEvents { _, _ in
                queue.async {
                    let current = Self.status(EKEventStore.authorizationStatus(for: .event))
                    if Self.needsReset(from: state.lastStatus, to: current) {
                        state.store.reset()
                    }
                    state.lastStatus = current
                    Task { @MainActor in done(current) }
                }
            }
        }
    }

    public func calendars(_ done: @escaping @MainActor (Result<[EventCalendar], DeviceCallError>) -> Void) {
        run("calendar.calendars", done) { store in
            let fallback = store.defaultCalendarForNewEvents?.calendarIdentifier
            return store.calendars(for: .event).map { Self.calendar($0, defaultID: fallback) }
        }
    }

    public func events(
        start: Date, end: Date, calendar: String?, limit: Int,
        done: @escaping @MainActor (Result<[CalendarEventRecord], DeviceCallError>) -> Void
    ) {
        run("calendar.events", done) { store in
            var calendars: [EKCalendar]?
            if let calendar {
                guard let found = store.calendar(withIdentifier: calendar), found.allowedEntityTypes.contains(.event) else {
                    throw DeviceCallError("failed", "calendar.events: there is no event calendar \(calendar)")
                }
                calendars = [found]
            }
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            let sorted = store.events(matching: predicate)
                .map(Self.record)
                .sorted { lhs, rhs in
                    if lhs.start != rhs.start { return lhs.start < rhs.start }
                    if lhs.end != rhs.end { return lhs.end < rhs.end }
                    return lhs.id < rhs.id
                }
            return Array(sorted.prefix(limit))
        }
    }

    public func add(_ input: CalendarEventInput, done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void) {
        run("calendar.add", done) { store in
            let event = EKEvent(eventStore: store)
            event.title = input.title
            event.isAllDay = input.allDay
            event.startDate = input.start
            event.endDate = input.end
            event.location = input.location
            event.notes = input.notes
            event.url = input.url
            if let id = input.calendar {
                guard let cal = store.calendar(withIdentifier: id),
                      cal.allowedEntityTypes.contains(.event),
                      cal.allowsContentModifications
                else {
                    throw DeviceCallError("failed", "calendar.add: there is no writable calendar \(id)")
                }
                event.calendar = cal
            } else {
                guard let cal = store.defaultCalendarForNewEvents, cal.allowsContentModifications else {
                    throw DeviceCallError("failed", "calendar.add: there is no writable default calendar")
                }
                event.calendar = cal
            }
            try store.save(event, span: .thisEvent, commit: true)
            return Self.record(event)
        }
    }

    public func update(
        _ id: String, _ patch: CalendarEventPatch,
        done: @escaping @MainActor (Result<CalendarEventRecord, DeviceCallError>) -> Void
    ) {
        run("calendar.update", done) { store in
            guard let event = store.event(withIdentifier: id) else {
                throw DeviceCallError("failed", "calendar.update: there is no event \(id)")
            }
            guard event.calendar?.allowsContentModifications ?? false else {
                throw DeviceCallError("failed", "calendar.update: calendar is read-only")
            }
            let effectiveStart = patch.start ?? event.startDate ?? Date()
            let effectiveEnd = patch.end ?? event.endDate ?? effectiveStart
            guard effectiveEnd >= effectiveStart else {
                throw DeviceCallError("failed", "calendar.update: end must not be before start")
            }
            if let calendarID = patch.calendar {
                guard let cal = store.calendar(withIdentifier: calendarID),
                      cal.allowedEntityTypes.contains(.event),
                      cal.allowsContentModifications
                else {
                    throw DeviceCallError("failed", "calendar.update: there is no writable calendar \(calendarID)")
                }
                event.calendar = cal
            }
            if let title = patch.title { event.title = title }
            if let allDay = patch.allDay { event.isAllDay = allDay }
            if let start = patch.start { event.startDate = start }
            if let end = patch.end { event.endDate = end }
            switch patch.location {
            case .unchanged: break
            case let .set(value): event.location = value
            case .clear: event.location = nil
            }
            switch patch.notes {
            case .unchanged: break
            case let .set(value): event.notes = value
            case .clear: event.notes = nil
            }
            switch patch.url {
            case .unchanged: break
            case let .set(value): event.url = value
            case .clear: event.url = nil
            }
            try store.save(event, span: .thisEvent, commit: true)
            return Self.record(event)
        }
    }

    public func delete(_ id: String, done: @escaping @MainActor (Result<Bool, DeviceCallError>) -> Void) {
        run("calendar.delete", done) { store in
            guard let event = store.event(withIdentifier: id) else {
                return false
            }
            guard event.calendar?.allowsContentModifications ?? false else {
                throw DeviceCallError("failed", "calendar.delete: calendar is read-only")
            }
            try store.remove(event, span: .thisEvent, commit: true)
            return true
        }
    }

    /// Runs `work` off the main thread on a serial queue, resetting the store
    /// whenever authorization transitions to `.authorized`, and answers on the main actor.
    private func run<T: Sendable>(
        _ method: String, _ done: @escaping @MainActor (Result<T, DeviceCallError>) -> Void,
        _ work: @escaping @Sendable (EKEventStore) throws -> T
    ) {
        let state = self.state
        queue.async {
            let current = Self.status(EKEventStore.authorizationStatus(for: .event))
            if Self.needsReset(from: state.lastStatus, to: current) {
                state.store.reset()
            }
            state.lastStatus = current
            let result: Result<T, DeviceCallError>
            do {
                result = .success(try work(state.store))
            } catch let error as DeviceCallError {
                result = .failure(error)
            } catch {
                result = .failure(DeviceCallError("failed", "\(method): \(error.localizedDescription)"))
            }
            Task { @MainActor in done(result) }
        }
    }

    nonisolated static func calendar(_ calendar: EKCalendar, defaultID: String?) -> EventCalendar {
        let sourceTitle = calendar.source?.title
        return EventCalendar(
            id: calendar.calendarIdentifier,
            title: calendar.title,
            color: colorHex(calendar.cgColor),
            readOnly: !calendar.allowsContentModifications,
            source: sourceTitle.flatMap { $0.isEmpty ? nil : $0 },
            isDefault: calendar.calendarIdentifier == defaultID
        )
    }

    nonisolated static func colorHex(_ cgColor: CGColor?) -> String? {
        guard let cgColor,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let components = converted.components, components.count >= 3
        else { return nil }
        let r = Int((min(max(components[0], 0), 1) * 255).rounded())
        let g = Int((min(max(components[1], 0), 1) * 255).rounded())
        let b = Int((min(max(components[2], 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    nonisolated static func record(_ event: EKEvent) -> CalendarEventRecord {
        let start = event.startDate ?? Date(timeIntervalSince1970: 0)
        let end = event.endDate ?? start
        return CalendarEventRecord(
            id: event.eventIdentifier ?? "",
            title: event.title ?? "",
            start: start,
            end: end,
            allDay: event.isAllDay,
            calendar: event.calendar?.calendarIdentifier ?? "",
            location: event.location.flatMap { $0.isEmpty ? nil : $0 },
            notes: event.notes.flatMap { $0.isEmpty ? nil : $0 },
            url: event.url
        )
    }
}

extension DeviceBridge {
    static let calendarDefaultLimit = 200
    static let calendarMaxLimit = 1000

    /// Turns on `device.calendar` and the `calendar` trio. `store` is
    /// EventKit by default. The app needs
    /// `NSCalendarsFullAccessUsageDescription` in its Info.plist and, on a
    /// Mac with the hardened runtime or sandbox, the
    /// `com.apple.security.personal-information.calendars` entitlement.
    public func addCalendar(_ store: CalendarStore? = nil) {
        // Made here, not as the default argument: defaults are evaluated
        // outside the main actor.
        let store = store ?? SystemCalendarStore()
        addPermission("calendar", store)
        /// Write-only access may add events, not read, update or delete them.
        func reads(_ method: String, reply: MethodReply) -> Bool {
            guard store.status != .writeOnly else {
                reply(.failure(DeviceCallError("denied", "\(method): the app may only add calendar events (write-only access)")))
                return false
            }
            return true
        }
        addMethod("calendar.calendars", permission: "calendar") { _, reply in
            guard reads("calendar.calendars", reply: reply) else { return nil }
            store.calendars { result in
                reply(result.map { $0.map(Self.calendarReply) as Any })
            }
            return nil
        }
        addMethod("calendar.events", permission: "calendar", check: { _ = try Self.calendarEventsOptions($0) }) { params, reply in
            guard reads("calendar.events", reply: reply),
                  let options = try? Self.calendarEventsOptions(params) else { return nil }
            store.events(start: options.start, end: options.end, calendar: options.calendar, limit: options.limit) { result in
                reply(result.map { $0.map(Self.calendarEventReply) as Any })
            }
            return nil
        }
        addMethod("calendar.add", permission: "calendar", check: { _ = try Self.newCalendarEvent($0) }) { params, reply in
            do {
                store.add(try Self.newCalendarEvent(params)) { result in
                    reply(result.map { Self.calendarEventReply($0) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "\(error)")))
            }
            return nil
        }
        addMethod("calendar.update", permission: "calendar", check: { _ = try Self.calendarEventUpdate($0) }) { params, reply in
            guard reads("calendar.update", reply: reply) else { return nil }
            do {
                let (id, patch) = try Self.calendarEventUpdate(params)
                store.update(id, patch) { result in
                    reply(result.map { Self.calendarEventReply($0) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "\(error)")))
            }
            return nil
        }
        addMethod("calendar.delete", permission: "calendar", check: { _ = try Self.calendarEventID("calendar.delete", $0) }) { params, reply in
            guard reads("calendar.delete", reply: reply) else { return nil }
            store.delete((try? Self.calendarEventID("calendar.delete", params)) ?? "") { reply($0.map { $0 as Any }) }
            return nil
        }
    }

    static func calendarEventID(_ method: String, _ params: [String: Any]) throws -> String {
        guard let id = params["id"] as? String, !id.isEmpty else {
            throw DeviceCallError("failed", "\(method) needs an event id")
        }
        return id
    }

    static func calendarEventsOptions(
        _ params: [String: Any]
    ) throws -> (start: Date, end: Date, calendar: String?, limit: Int) {
        func fail(_ message: String) -> DeviceCallError { DeviceCallError("failed", "calendar.events: \(message)") }
        guard let startText = params["start"] as? String, let start = calendarDate(startText) else {
            throw fail("start must be an ISO 8601 date and time")
        }
        guard let endText = params["end"] as? String, let end = calendarDate(endText) else {
            throw fail("end must be an ISO 8601 date and time")
        }
        guard end >= start else {
            throw fail("end must not be before start")
        }
        var calendar: String?
        if let value = params["calendar"], !(value is NSNull) {
            guard let text = value as? String, !text.isEmpty else {
                throw fail("calendar must be a calendar id from calendars()")
            }
            calendar = text
        }
        var limit = calendarDefaultLimit
        if let value = params["limit"], !(value is NSNull) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let parsed = Int(exactly: number.doubleValue), (1...calendarMaxLimit).contains(parsed)
            else {
                throw fail("limit must be a whole number from 1 to \(calendarMaxLimit)")
            }
            limit = parsed
        }
        return (start, end, calendar, limit)
    }

    static func newCalendarEvent(_ params: [String: Any]) throws -> CalendarEventInput {
        func fail(_ message: String) -> DeviceCallError { DeviceCallError("failed", "calendar.add: \(message)") }
        guard let object = params["event"] as? [String: Any] else { throw fail("event must be an object") }
        guard let title = object["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fail("an event needs a non-empty title")
        }
        guard let startText = object["start"] as? String, let start = calendarDate(startText) else {
            throw fail("start must be an ISO 8601 date and time")
        }
        guard let endText = object["end"] as? String, let end = calendarDate(endText) else {
            throw fail("end must be an ISO 8601 date and time")
        }
        guard end >= start else {
            throw fail("end must not be before start")
        }
        var allDay = false
        if let value = object["allDay"], !(value is NSNull) {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw fail("allDay must be true or false")
            }
            allDay = number.boolValue
        }
        var calendar: String?
        if let value = object["calendar"], !(value is NSNull) {
            guard let text = value as? String, !text.isEmpty else {
                throw fail("calendar must be a calendar id from calendars()")
            }
            calendar = text
        }
        func optionalText(_ key: String) throws -> String? {
            guard let value = object[key], !(value is NSNull) else { return nil }
            guard let text = value as? String else { throw fail("\(key) must be a string") }
            return text.isEmpty ? nil : text
        }
        var url: URL?
        if let value = object["url"], !(value is NSNull) {
            guard let text = value as? String, let parsed = calendarURL(text) else {
                throw fail("url must be a valid http or https URL")
            }
            url = parsed
        }
        return CalendarEventInput(
            title: title, start: start, end: end, allDay: allDay,
            calendar: calendar, location: try optionalText("location"),
            notes: try optionalText("notes"), url: url
        )
    }

    static func calendarEventUpdate(_ params: [String: Any]) throws -> (String, CalendarEventPatch) {
        func fail(_ message: String) -> DeviceCallError { DeviceCallError("failed", "calendar.update: \(message)") }
        let id = try calendarEventID("calendar.update", params)
        guard let object = params["patch"] as? [String: Any] else { throw fail("patch must be an object") }
        var patch = CalendarEventPatch()
        if let value = object["title"] {
            guard let title = value as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw fail("title must be a non-empty string")
            }
            patch.title = title
        }
        if let value = object["start"] {
            guard let text = value as? String, let date = calendarDate(text) else {
                throw fail("start must be an ISO 8601 date and time")
            }
            patch.start = date
        }
        if let value = object["end"] {
            guard let text = value as? String, let date = calendarDate(text) else {
                throw fail("end must be an ISO 8601 date and time")
            }
            patch.end = date
        }
        if let start = patch.start, let end = patch.end, end < start {
            throw fail("end must not be before start")
        }
        if let value = object["allDay"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw fail("allDay must be true or false")
            }
            patch.allDay = number.boolValue
        }
        if let value = object["calendar"] {
            guard let text = value as? String, !text.isEmpty else {
                throw fail("calendar must be a calendar id from calendars()")
            }
            patch.calendar = text
        }
        func optionalPatchText(_ key: String) throws -> CalendarPatchValue<String> {
            guard let value = object[key] else { return .unchanged }
            if value is NSNull { return .clear }
            guard let text = value as? String else { throw fail("\(key) must be a string or null") }
            return text.isEmpty ? .clear : .set(text)
        }
        patch.location = try optionalPatchText("location")
        patch.notes = try optionalPatchText("notes")
        if let value = object["url"] {
            if value is NSNull {
                patch.url = .clear
            } else if let text = value as? String, let parsed = calendarURL(text) {
                patch.url = .set(parsed)
            } else {
                throw fail("url must be a valid http or https URL, or null")
            }
        }
        return (id, patch)
    }

    /// Strict RFC 3339 / ISO 8601 date-time with timezone (`Z` or `±HH:MM`),
    /// checking that the Gregorian calendar day is real and delegating to
    /// `Dialog.parseDate`.
    static func calendarDate(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        // Minimum length: "YYYY-MM-DDTHH:MM:SSZ" (20 ASCII bytes).
        guard bytes.count >= 20, bytes.allSatisfy({ $0 < 128 }) else { return nil }
        guard bytes[10] == UInt8(ascii: "T") || bytes[10] == UInt8(ascii: "t") else { return nil }
        // Real Gregorian date (catches e.g. 2026-02-30 which ISO8601DateFormatter rolls over).
        guard let day = birthdayParts(String(text.prefix(10))), day.year != nil else { return nil }
        // Time: HH:MM:SS
        func twoDigits(_ index: Int) -> Int? {
            let a = bytes[index], b = bytes[index + 1]
            guard a >= UInt8(ascii: "0"), a <= UInt8(ascii: "9"),
                  b >= UInt8(ascii: "0"), b <= UInt8(ascii: "9")
            else { return nil }
            return Int(a - UInt8(ascii: "0")) * 10 + Int(b - UInt8(ascii: "0"))
        }
        guard bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
              let hour = twoDigits(11), (0...23).contains(hour),
              let minute = twoDigits(14), (0...59).contains(minute),
              let second = twoDigits(17), (0...59).contains(second)
        else { return nil }
        var index = 19
        // Optional fractional seconds: .digits
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            let startFrac = index
            while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
                index += 1
            }
            guard index > startFrac else { return nil }
        }
        // Required timezone: Z/z or +/-HH:MM, with no trailing text.
        guard index < bytes.count else { return nil }
        if bytes[index] == UInt8(ascii: "Z") || bytes[index] == UInt8(ascii: "z") {
            guard index + 1 == bytes.count else { return nil }
        } else if bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
            guard index + 6 == bytes.count,
                  bytes[index + 3] == UInt8(ascii: ":"),
                  let tzHour = twoDigits(index + 1), (0...23).contains(tzHour),
                  let tzMinute = twoDigits(index + 4), (0...59).contains(tzMinute)
            else { return nil }
        } else {
            return nil
        }
        // `bytes` was verified ASCII above; ISO8601DateFormatter requires uppercase `T`/`Z`.
        return Dialog.parseDate(text.uppercased())
    }

    /// Valid `http` or `https` URL with a non-empty host and no whitespace or control characters.
    static func calendarURL(_ text: String) -> URL? {
        guard !text.isEmpty,
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    static func calendarReply(_ calendar: EventCalendar) -> [String: Any] {
        var reply: [String: Any] = [
            "id": calendar.id,
            "title": calendar.title,
            "readOnly": calendar.readOnly,
            "isDefault": calendar.isDefault,
        ]
        reply["color"] = calendar.color
        reply["source"] = calendar.source
        return reply
    }

    static func calendarEventReply(_ event: CalendarEventRecord) -> [String: Any] {
        var reply: [String: Any] = [
            "id": event.id,
            "title": event.title,
            "start": Dialog.formatDate(event.start),
            "end": Dialog.formatDate(event.end),
            "allDay": event.allDay,
            "calendar": event.calendar,
        ]
        reply["location"] = event.location
        reply["notes"] = event.notes
        reply["url"] = event.url?.absoluteString
        return reply
    }
}
