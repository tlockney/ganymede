import CoreLocation
import Foundation
import MapKit

// `device.location` (docs/protocol.md, "Location"): a fix and a stream of
// fixes over Core Location, and geocoding over MapKit. When-in-use
// authorization only. `current` and `watch` need the location permission
// (and the ledger's grant); geocoding needs neither. The app turns the
// namespace on with `DeviceBridge.addLocation()`.

/// How close a fix must be, as the cell asked.
public enum LocationAccuracy: String, Sendable, CaseIterable {
    /// Within metres.
    case best
    /// Within about a hundred metres.
    case block
    /// Within a few kilometres.
    case city

    /// Core Location's desired accuracy for it.
    public var desired: CLLocationAccuracy {
        switch self {
        case .best: kCLLocationAccuracyBest
        case .block: kCLLocationAccuracyHundredMeters
        case .city: kCLLocationAccuracyThreeKilometers
        }
    }
}

/// A place a geocode found; every part only when known.
public struct GeoPlace: Sendable, Equatable {
    public var name: String?
    public var street: String?
    public var city: String?
    public var region: String?
    public var postalCode: String?
    public var country: String?
    public var countryCode: String?
    public var latitude: Double?
    public var longitude: Double?

    public init(
        name: String? = nil, street: String? = nil, city: String? = nil, region: String? = nil,
        postalCode: String? = nil, country: String? = nil, countryCode: String? = nil,
        latitude: Double? = nil, longitude: Double? = nil
    ) {
        self.name = name
        self.street = street
        self.city = city
        self.region = region
        self.postalCode = postalCode
        self.country = country
        self.countryCode = countryCode
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Where fixes and places come from, and the location permission, behind
/// a protocol so tests needn't use Core Location.
@MainActor
public protocol LocationProvider: Permission {
    /// One fix; `done` once, unless the returned cancel runs first.
    func current(_ accuracy: LocationAccuracy, done: @escaping @MainActor (Result<CLLocation, DeviceCallError>) -> Void) -> () -> Void
    /// Fixes until the source is stopped, or `failed` ends it.
    func watch(
        _ accuracy: LocationAccuracy, update: @escaping @MainActor (CLLocation) -> Void,
        failed: @escaping @MainActor (DeviceCallError) -> Void
    ) -> StreamSource
    /// The places `address` may be; `[]` when none.
    func geocode(_ address: String, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void) -> () -> Void
    /// What is at a position; `[]` when nothing.
    func reverseGeocode(
        latitude: Double, longitude: Double, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void
    ) -> () -> Void
}

/// Core Location for fixes and watches, and MapKit for geocoding. Each fix
/// and watch has a manager of its own, so their accuracies don't mix and
/// stopping one leaves the others running.
@MainActor
public final class SystemLocationProvider: NSObject, LocationProvider, CLLocationManagerDelegate {
    /// For the status and the authorization prompt.
    private let manager = CLLocationManager()
    private var waiting: [@MainActor (PermissionStatus) -> Void] = []
    /// One-shot fixes and geocodes in flight, kept until they answer.
    /// Keyed by a monotonic id (not `ObjectIdentifier`) so a freed call's
    /// late callback can never collide with a newer call at the same address.
    private var nextFlightID: UInt64 = 0
    private var inFlight: [UInt64: AnyObject] = [:]
    private let makeGeocode: @MainActor (String) -> GeocodingCall?
    private let makeReverseGeocode: @MainActor (CLLocation) -> GeocodingCall?

    var inFlightCount: Int { inFlight.count }

    private func track(_ call: AnyObject) -> UInt64 {
        nextFlightID += 1
        let id = nextFlightID
        inFlight[id] = call
        return id
    }

    override public init() {
        self.makeGeocode = Self.mapKitGeocode
        self.makeReverseGeocode = Self.mapKitReverseGeocode
        super.init()
        manager.delegate = self
    }

    init(
        geocode: @escaping @MainActor (String) -> GeocodingCall?,
        reverseGeocode: @escaping @MainActor (CLLocation) -> GeocodingCall?
    ) {
        self.makeGeocode = geocode
        self.makeReverseGeocode = reverseGeocode
        super.init()
        manager.delegate = self
    }

    public var status: PermissionStatus {
        Self.status(manager.authorizationStatus, manager.accuracyAuthorization)
    }

    static func status(_ status: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization) -> PermissionStatus {
        switch status {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        // When in use or always (and the Mac's older `authorized`).
        default: accuracy == .reducedAccuracy ? .reducedAccuracy : .authorized
        }
    }

    public func request(_ done: @escaping @MainActor (PermissionStatus) -> Void) {
        // Without a usage description the system shows nothing and never
        // calls back: answer with the status as it is.
        // iOS asks only with the when-in-use key; the Mac takes the older
        // key too.
        #if os(macOS)
        let keys = ["NSLocationWhenInUseUsageDescription", "NSLocationUsageDescription"]
        #else
        let keys = ["NSLocationWhenInUseUsageDescription"]
        #endif
        guard status == .notDetermined,
              keys.contains(where: { Bundle.main.object(forInfoDictionaryKey: $0) != nil })
        else {
            done(status)
            return
        }
        waiting.append(done)
        if waiting.count == 1 { manager.requestWhenInUseAuthorization() }
    }

    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            let status = self.status
            guard status != .notDetermined, !waiting.isEmpty else { return }
            let done = waiting
            waiting = []
            for answer in done { answer(status) }
        }
    }

    public func current(_ accuracy: LocationAccuracy, done: @escaping @MainActor (Result<CLLocation, DeviceCallError>) -> Void) -> () -> Void {
        let fix = OneFix(accuracy)
        let id = track(fix)
        fix.start { [weak self] result in
            self?.inFlight[id] = nil
            done(result)
        }
        return { [weak self] in
            fix.stop()
            self?.inFlight[id] = nil
        }
    }

    public func watch(
        _ accuracy: LocationAccuracy, update: @escaping @MainActor (CLLocation) -> Void,
        failed: @escaping @MainActor (DeviceCallError) -> Void
    ) -> StreamSource {
        Watch(accuracy, update: update, failed: failed)
    }

    public func geocode(_ address: String, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void) -> () -> Void {
        runGeocode("location.geocode", request: makeGeocode(address), done: done)
    }

    public func reverseGeocode(
        latitude: Double, longitude: Double, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void
    ) -> () -> Void {
        let location = CLLocation(latitude: latitude, longitude: longitude)
        return runGeocode("location.reverseGeocode", request: makeReverseGeocode(location), done: done)
    }

    private func runGeocode(
        _ method: String, request: GeocodingCall?,
        done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void
    ) -> () -> Void {
        guard let request else {
            done(.success([]))
            return {}
        }
        let id = track(request)
        request.start { [weak self] items, error in
            guard self?.inFlight.removeValue(forKey: id) != nil else { return }
            done(Self.places(method, items, error))
        }
        return { [weak self] in
            self?.inFlight[id] = nil
            request.cancel()
        }
    }

    private static func mapKitGeocode(_ address: String) -> GeocodingCall? {
        guard let request = MKGeocodingRequest(addressString: address) else { return nil }
        return GeocodingCall(
            start: { completion in
                request.getMapItems { items, error in
                    completion(items, error)
                }
            },
            cancel: { request.cancel() }
        )
    }

    private static func mapKitReverseGeocode(_ location: CLLocation) -> GeocodingCall? {
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return GeocodingCall(
            start: { completion in
                request.getMapItems { items, error in
                    completion(items, error)
                }
            },
            cancel: { request.cancel() }
        )
    }

    static func places(_ method: String, _ items: [MKMapItem]?, _ error: Error?) -> Result<[GeoPlace], DeviceCallError> {
        if let items, !items.isEmpty { return .success(items.map(place)) }
        if let error = error as? MKError {
            switch error.code {
            case .placemarkNotFound: return .success([])
            case .loadingThrottled: return .failure(DeviceCallError("failed", "\(method): too many requests"))
            case .serverFailure: return .failure(DeviceCallError("failed", "\(method): no network, or server error"))
            default: return .failure(DeviceCallError("failed", "\(method): \(error.localizedDescription)"))
            }
        }
        if let error = error as? CLError {
            switch error.code {
            case .geocodeFoundNoResult, .geocodeFoundPartialResult: return .success([])
            case .network: return .failure(DeviceCallError("failed", "\(method): no network, or too many requests"))
            default: return .failure(DeviceCallError("failed", "\(method): \(error.localizedDescription)"))
            }
        }
        if let error { return .failure(DeviceCallError("failed", "\(method): \(error.localizedDescription)")) }
        return .success([])
    }

    private static let addressDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue)

    static func place(_ item: MKMapItem) -> GeoPlace {
        let reps = item.addressRepresentations
        let coordinate = item.location.coordinate
        let hasCoord = CLLocationCoordinate2DIsValid(coordinate)
        return place(
            name: item.name,
            fullAddress: nonEmpty(reps?.fullAddress(includingRegion: true, singleLine: false)) ?? nonEmpty(item.address?.fullAddress),
            cityName: reps?.cityName,
            cityWithContext: reps?.cityWithContext(.short),
            countryName: reps?.regionName,
            countryCode: reps?.region?.identifier,
            latitude: hasCoord ? coordinate.latitude : nil,
            longitude: hasCoord ? coordinate.longitude : nil
        )
    }

    static func place(
        name: String?, fullAddress: String?, cityName: String?, cityWithContext: String?,
        countryName: String?, countryCode: String?, latitude: Double?, longitude: Double?
    ) -> GeoPlace {
        let detected = fullAddress.flatMap(detectAddress)
        let country = nonEmpty(countryName) ?? nonEmpty(detected?[.country])
        let detectedCity = nonEmpty(detected?[.city])
        // MapKit puts state and country names in `cityName` with an empty
        // `cityWithContext(.short)` when a place has no city; city-states
        // keep a non-empty `cityWithContext(.short)` and street-level
        // boroughs still resolve via `detectedCity`. State-only queries and
        // regions that `cityWithContext(.short)` omits (such as French
        // administrative regions) leave `region` nil because MapKit's
        // non-deprecated address APIs don't expose them separately.
        let repCity = cityWithContext == "" ? nil : nonEmpty(cityName)
        let city = repCity ?? detectedCity
        let region = nonEmpty(detected?[.state])
            ?? regionFromContext(cityWithContext, city: city, detectedCity: detectedCity, country: country)
        return GeoPlace(
            name: nonEmpty(name),
            street: detected?[.street].flatMap(singleLine),
            city: city,
            region: region,
            postalCode: nonEmpty(detected?[.zip]),
            country: country,
            countryCode: nonEmpty(countryCode),
            latitude: latitude,
            longitude: longitude
        )
    }

    private static func detectAddress(_ text: String) -> [NSTextCheckingKey: String]? {
        guard let addressDetector else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return addressDetector.firstMatch(in: text, range: range)?.addressComponents
    }

    private static func regionFromContext(
        _ context: String?, city: String?, detectedCity: String?, country: String?
    ) -> String? {
        guard let context = nonEmpty(context) else { return nil }
        var prefixes = [city, detectedCity].compactMap { $0 }
        // Borough-prefixed city names (for example "Southwark, London")
        // may omit the borough in `cityWithContext(.short)` ("London, England").
        if let city, let comma = city.lastIndex(of: ","),
           let trailing = nonEmpty(String(city[city.index(after: comma)...]))
        {
            prefixes.append(trailing)
        }
        for prefix in prefixes where context.hasPrefix(prefix) {
            let tail = context.dropFirst(prefix.count)
            guard let first = tail.first, first == "," || first.isWhitespace else { continue }
            let remainder = tail.trimmingCharacters(in: CharacterSet(charactersIn: ",").union(.whitespacesAndNewlines))
            if !remainder.isEmpty, remainder != country { return remainder }
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func singleLine(_ value: String) -> String? {
        let parts = value
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Why a fix failed, for the cell.
    nonisolated static func error(_ method: String, _ error: Error) -> DeviceCallError {
        switch (error as? CLError)?.code {
        case .denied: DeviceCallError("denied", "\(method): location isn't allowed for this app")
        case .locationUnknown: DeviceCallError("failed", "\(method): the device couldn't find where it is")
        default: DeviceCallError("failed", "\(method): \(error.localizedDescription)")
        }
    }
}

/// An in-flight MapKit geocoding request, wrapped so `geocode` and
/// `reverseGeocode` share one path and tests can drive completions and
/// cancels without touching the network. Tracks `settled` so cancellation
/// stays idempotent and still cancels the underlying request even if the
/// provider has already been deallocated.
@MainActor
final class GeocodingCall {
    private let startRequest: (@escaping @MainActor ([MKMapItem]?, Error?) -> Void) -> Void
    private let cancelRequest: () -> Void
    private var settled = false

    init(
        start: @escaping (@escaping @MainActor ([MKMapItem]?, Error?) -> Void) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.startRequest = start
        self.cancelRequest = cancel
    }

    func start(_ done: @escaping @MainActor ([MKMapItem]?, Error?) -> Void) {
        startRequest { [weak self] items, error in
            guard let self, !self.settled else { return }
            self.settled = true
            done(items, error)
        }
    }

    func cancel() {
        guard !settled else { return }
        settled = true
        cancelRequest()
    }
}

/// A fix Core Location reports as valid.
private func valid(_ location: CLLocation) -> Bool {
    location.horizontalAccuracy >= 0
}

/// One `requestLocation()`.
@MainActor
private final class OneFix: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var done: (@MainActor (Result<CLLocation, DeviceCallError>) -> Void)?

    init(_ accuracy: LocationAccuracy) {
        super.init()
        manager.desiredAccuracy = accuracy.desired
    }

    func start(_ done: @escaping @MainActor (Result<CLLocation, DeviceCallError>) -> Void) {
        self.done = done
        manager.delegate = self
        manager.requestLocation()
    }

    func stop() {
        done = nil
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    private func finish(_ result: Result<CLLocation, DeviceCallError>) {
        let done = self.done
        stop()
        done?(result)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            // `requestLocation` delivers once: no valid fix is a failure,
            // or the call would wait for good.
            guard let location = locations.last(where: valid) else {
                return finish(.failure(DeviceCallError("failed", "location.current: the device couldn't find where it is")))
            }
            finish(.success(location))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            finish(.failure(SystemLocationProvider.error("location.current", error)))
        }
    }
}

/// `startUpdatingLocation()` until stopped.
@MainActor
private final class Watch: NSObject, CLLocationManagerDelegate, StreamSource {
    private let manager = CLLocationManager()
    private let update: @MainActor (CLLocation) -> Void
    private let failed: @MainActor (DeviceCallError) -> Void

    init(_ accuracy: LocationAccuracy, update: @escaping @MainActor (CLLocation) -> Void, failed: @escaping @MainActor (DeviceCallError) -> Void) {
        self.update = update
        self.failed = failed
        super.init()
        manager.desiredAccuracy = accuracy.desired
        manager.delegate = self
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            for location in locations where valid(location) { update(location) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            // Not found yet: Core Location keeps trying.
            if (error as? CLError)?.code == .locationUnknown { return }
            stop()
            failed(SystemLocationProvider.error("location.watch", error))
        }
    }
}

extension DeviceBridge {
    /// Turns on `device.location`: `hello` lists the trio and
    /// `location.current`, `watch`, `geocode` and `reverseGeocode`.
    /// `provider` is Core Location and MapKit by default. The app needs
    /// `NSLocationWhenInUseUsageDescription` in its Info.plist, and on the
    /// Mac with the hardened runtime, the location entitlement.
    public func addLocation(_ provider: LocationProvider? = nil) {
        // Made here, not as the default argument: defaults are evaluated
        // outside the main actor.
        let provider = provider ?? SystemLocationProvider()
        addPermission("location", provider)
        // A bad `accuracy` fails before the permission prompt.
        let checkAccuracy: ParamsCheck = { _ = try Self.accuracy($0, "location.current") }
        addMethod("location.current", permission: "location", check: checkAccuracy) { params, reply in
            do {
                let accuracy = try Self.accuracy(params, "location.current")
                return provider.current(accuracy) { result in
                    reply(result.map { Self.fixReply($0) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "\(error)")))
                return nil
            }
        }
        addStream("location.watch", capacity: 16, permission: "location", check: { _ = try Self.accuracy($0, "location.watch") }) { params, sink in
            let accuracy = try Self.accuracy(params, "location.watch")
            return provider.watch(accuracy, update: { sink.send(Self.fixReply($0)) }, failed: { sink.finish($0) })
        }
        addMethod("location.geocode") { params, reply in
            guard let address = params["address"] as? String, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                reply(.failure(DeviceCallError("failed", "location.geocode needs an address")))
                return nil
            }
            return provider.geocode(address) { result in reply(result.map { $0.map(Self.placeReply) as Any }) }
        }
        addMethod("location.reverseGeocode") { params, reply in
            guard let latitude = (params["latitude"] as? NSNumber)?.doubleValue, (-90...90).contains(latitude),
                  let longitude = (params["longitude"] as? NSNumber)?.doubleValue, (-180...180).contains(longitude)
            else {
                reply(.failure(DeviceCallError(
                    "failed", "location.reverseGeocode needs a latitude (-90 to 90) and longitude (-180 to 180)")))
                return nil
            }
            return provider.reverseGeocode(latitude: latitude, longitude: longitude) { result in
                reply(result.map { $0.map(Self.placeReply) as Any })
            }
        }
    }

    private static func accuracy(_ params: [String: Any], _ method: String) throws -> LocationAccuracy {
        guard let value = params["accuracy"] else { return .best }
        guard let name = value as? String, let accuracy = LocationAccuracy(rawValue: name) else {
            throw DeviceCallError("failed", "\(method): accuracy must be \"best\", \"block\" or \"city\"")
        }
        return accuracy
    }

    /// A fix as the cell reads it (src/device.ts `LocationFix`): the
    /// optional parts only when Core Location knows them.
    static func fixReply(_ location: CLLocation) -> [String: Any] {
        var reply: [String: Any] = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "timestamp": (location.timestamp.timeIntervalSince1970 * 1000).rounded(),
        ]
        if location.verticalAccuracy >= 0 {
            reply["altitude"] = location.altitude
            reply["altitudeAccuracy"] = location.verticalAccuracy
        }
        if location.speed >= 0 { reply["speed"] = location.speed }
        if location.course >= 0 { reply["course"] = location.course }
        return reply
    }

    static func placeReply(_ place: GeoPlace) -> [String: Any] {
        var reply: [String: Any] = [:]
        let parts: [(String, String?)] = [
            ("name", place.name), ("street", place.street), ("city", place.city), ("region", place.region),
            ("postalCode", place.postalCode), ("country", place.country), ("countryCode", place.countryCode),
        ]
        for (key, value) in parts { if let value, !value.isEmpty { reply[key] = value } }
        if let latitude = place.latitude, let longitude = place.longitude {
            reply["latitude"] = latitude
            reply["longitude"] = longitude
        }
        return reply
    }
}
