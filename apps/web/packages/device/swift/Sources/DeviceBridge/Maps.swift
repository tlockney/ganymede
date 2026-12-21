import CoreLocation
import Foundation
import MapKit

// `device.maps` (docs/protocol.md, "Maps"): local place search, directions,
// and travel-time estimates over Apple MapKit. Needs the network, not location
// permission or a ledger prompt: queries never read the device's own position
// unless the cell passes coordinates explicitly. Works in headless runs too.
// The app turns the namespace on with `DeviceBridge.addMaps()`.

/// Mode of travel for `device.maps.directions` and `device.maps.travelTime`.
public enum MapTransport: String, Sendable, CaseIterable {
    case driving
    case walking
    case transit

    /// MapKit's transport type for this mode.
    public var mkTransportType: MKDirectionsTransportType {
        switch self {
        case .driving: .automobile
        case .walking: .walking
        case .transit: .transit
        }
    }

    /// Maps a MapKit transport bitmask back to a `MapTransport`, falling back
    /// to `fallback` when MapKit reports `.any`, empty, or another type.
    public static func from(_ type: MKDirectionsTransportType, fallback: MapTransport) -> MapTransport {
        if type == .automobile { return .driving }
        if type == .walking { return .walking }
        if type == .transit { return .transit }
        if type == .any || type.isEmpty { return fallback }
        if type.contains(.transit), !type.contains(.automobile), !type.contains(.walking) { return .transit }
        if type.contains(.walking), !type.contains(.automobile), !type.contains(.transit) { return .walking }
        if type.contains(.automobile), !type.contains(.walking), !type.contains(.transit) { return .driving }
        return fallback
    }
}

/// A geographic coordinate in degrees.
public struct MapCoordinate: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var clLocation: CLLocation {
        CLLocation(latitude: latitude, longitude: longitude)
    }
}

/// A circular region biasing `device.maps.search`.
public struct MapSearchRegion: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var radiusMeters: Double

    public init(latitude: Double, longitude: Double, radiusMeters: Double) {
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = radiusMeters
    }
}

/// A place returned by `device.maps.search`.
public struct MapPlace: Sendable, Equatable {
    public var name: String?
    public var latitude: Double
    public var longitude: Double
    public var address: String?
    public var phone: String?
    public var url: String?
    public var category: String?

    public init(
        name: String? = nil,
        latitude: Double,
        longitude: Double,
        address: String? = nil,
        phone: String? = nil,
        url: String? = nil,
        category: String? = nil
    ) {
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
        self.phone = phone
        self.url = url
        self.category = category
    }
}

/// One turn-by-turn step along a `MapRoute`.
public struct MapRouteStep: Sendable, Equatable {
    public var instructions: String
    public var distanceMeters: Double

    public init(instructions: String, distanceMeters: Double) {
        self.instructions = instructions
        self.distanceMeters = distanceMeters
    }
}

/// A route returned by `device.maps.directions`.
public struct MapRoute: Sendable, Equatable {
    public var name: String
    public var distanceMeters: Double
    public var expectedTravelTimeSeconds: Double
    public var transport: MapTransport
    public var advisories: [String]
    public var steps: [MapRouteStep]

    public init(
        name: String,
        distanceMeters: Double,
        expectedTravelTimeSeconds: Double,
        transport: MapTransport,
        advisories: [String] = [],
        steps: [MapRouteStep] = []
    ) {
        self.name = name
        self.distanceMeters = distanceMeters
        self.expectedTravelTimeSeconds = expectedTravelTimeSeconds
        self.transport = transport
        self.advisories = advisories
        self.steps = steps
    }
}

/// A travel-time estimate returned by `device.maps.travelTime`.
public struct MapTravelTime: Sendable, Equatable {
    public var expectedTravelTimeSeconds: Double
    public var distanceMeters: Double
    public var expectedArrivalDate: Date?
    public var transport: MapTransport

    public init(
        expectedTravelTimeSeconds: Double,
        distanceMeters: Double,
        expectedArrivalDate: Date? = nil,
        transport: MapTransport
    ) {
        self.expectedTravelTimeSeconds = expectedTravelTimeSeconds
        self.distanceMeters = distanceMeters
        self.expectedArrivalDate = expectedArrivalDate
        self.transport = transport
    }
}

/// Local search, directions, and travel time over MapKit, behind a protocol
/// so tests needn't hit Apple's routing servers.
@MainActor
public protocol MapsProvider: AnyObject {
    /// Searches for places matching `query`; calls `done` once unless cancelled first.
    func search(
        query: String,
        near: MapSearchRegion?,
        limit: Int,
        done: @escaping @MainActor (Result<[MapPlace], DeviceCallError>) -> Void
    ) -> () -> Void

    /// Calculates routes from `from` to `to`; calls `done` once unless cancelled first.
    func directions(
        from: MapCoordinate,
        to: MapCoordinate,
        transport: MapTransport,
        alternatives: Bool,
        done: @escaping @MainActor (Result<[MapRoute], DeviceCallError>) -> Void
    ) -> () -> Void

    /// Estimates travel time from `from` to `to`; calls `done` once unless cancelled first.
    func travelTime(
        from: MapCoordinate,
        to: MapCoordinate,
        transport: MapTransport,
        done: @escaping @MainActor (Result<MapTravelTime, DeviceCallError>) -> Void
    ) -> () -> Void
}

/// MapKit-backed `MapsProvider` using macOS/iOS 26 non-deprecated APIs
/// (`MKMapItem(location:address:)`, `MKMapItem.location`, `MKMapItem.address`).
@MainActor
public final class SystemMapsProvider: MapsProvider {
    /// Default search radius when `near` omits `radiusMeters` (10 km).
    public nonisolated static let defaultSearchRadiusMeters: Double = 10_000
    /// Upper bound on search radius to keep `MKCoordinateRegion` spans valid (500 km).
    public nonisolated static let maxSearchRadiusMeters: Double = 500_000
    /// Default maximum number of places returned by `search`.
    public nonisolated static let defaultSearchLimit: Int = 25
    /// Hard upper bound on `limit` for `search`.
    public nonisolated static let maxSearchLimit: Int = 50

    /// One in-flight MapKit request with idempotent settlement and cancellation.
    /// Kept independently of `SystemMapsProvider` inside the returned cancel
    /// closure so cancelling still stops the underlying MapKit request even if
    /// the provider was already deallocated.
    @MainActor
    private final class Flight {
        let id: UInt64
        private var settled = false
        private var cancelAction: (@MainActor () -> Void)?

        init(id: UInt64) {
            self.id = id
        }

        func attachCancel(_ action: @escaping @MainActor () -> Void) {
            guard !settled else { return }
            cancelAction = action
        }

        /// Claims settlement once; returns `true` only for the first caller.
        func settle() -> Bool {
            guard !settled else { return false }
            settled = true
            cancelAction = nil
            return true
        }

        /// Cancels the underlying MapKit request at most once.
        func cancel() {
            guard !settled else { return }
            settled = true
            let action = cancelAction
            cancelAction = nil
            action?()
        }
    }

    typealias SearchRunner = @MainActor (
        _ request: MKLocalSearch.Request,
        _ limit: Int,
        _ finish: @escaping @MainActor (Result<[MapPlace], DeviceCallError>) -> Void
    ) -> @MainActor () -> Void

    typealias DirectionsRunner = @MainActor (
        _ request: MKDirections.Request,
        _ transport: MapTransport,
        _ finish: @escaping @MainActor (Result<[MapRoute], DeviceCallError>) -> Void
    ) -> @MainActor () -> Void

    typealias TravelTimeRunner = @MainActor (
        _ request: MKDirections.Request,
        _ transport: MapTransport,
        _ finish: @escaping @MainActor (Result<MapTravelTime, DeviceCallError>) -> Void
    ) -> @MainActor () -> Void

    /// Monotonic token per request (never `ObjectIdentifier`) so late callbacks
    /// cannot evict newer calls across reused addresses.
    private var nextFlightID: UInt64 = 0
    /// Active requests kept alive until settled or cancelled.
    private var inFlight: [UInt64: Flight] = [:]

    private let runSearch: SearchRunner
    private let runDirections: DirectionsRunner
    private let runTravelTime: TravelTimeRunner

    /// Exposed for unit tests verifying clean flight cleanup.
    var inFlightCount: Int { inFlight.count }

    public convenience init() {
        self.init(
            runSearch: Self.liveSearch,
            runDirections: Self.liveDirections,
            runTravelTime: Self.liveTravelTime
        )
    }

    init(
        runSearch: @escaping SearchRunner,
        runDirections: @escaping DirectionsRunner,
        runTravelTime: @escaping TravelTimeRunner
    ) {
        self.runSearch = runSearch
        self.runDirections = runDirections
        self.runTravelTime = runTravelTime
    }

    public func search(
        query: String,
        near: MapSearchRegion?,
        limit: Int,
        done: @escaping @MainActor (Result<[MapPlace], DeviceCallError>) -> Void
    ) -> () -> Void {
        let request = Self.searchRequest(query: query, near: near)
        let cappedLimit = max(1, min(limit, Self.maxSearchLimit))
        return startFlight(
            start: { finish in self.runSearch(request, cappedLimit, finish) },
            done: done
        )
    }

    public func directions(
        from: MapCoordinate,
        to: MapCoordinate,
        transport: MapTransport,
        alternatives: Bool,
        done: @escaping @MainActor (Result<[MapRoute], DeviceCallError>) -> Void
    ) -> () -> Void {
        let request = Self.directionsRequest(from: from, to: to, transport: transport, alternatives: alternatives)
        return startFlight(
            start: { finish in self.runDirections(request, transport, finish) },
            done: done
        )
    }

    public func travelTime(
        from: MapCoordinate,
        to: MapCoordinate,
        transport: MapTransport,
        done: @escaping @MainActor (Result<MapTravelTime, DeviceCallError>) -> Void
    ) -> () -> Void {
        let request = Self.directionsRequest(from: from, to: to, transport: transport, alternatives: false)
        return startFlight(
            start: { finish in self.runTravelTime(request, transport, finish) },
            done: done
        )
    }

    private func startFlight<T>(
        start: (@escaping @MainActor (Result<T, DeviceCallError>) -> Void) -> @MainActor () -> Void,
        done: @escaping @MainActor (Result<T, DeviceCallError>) -> Void
    ) -> () -> Void {
        nextFlightID &+= 1
        let id = nextFlightID
        let flight = Flight(id: id)
        inFlight[id] = flight
        let cancelUnderlying = start { [weak self] result in
            self?.inFlight.removeValue(forKey: id)
            guard flight.settle() else { return }
            done(result)
        }
        flight.attachCancel(cancelUnderlying)
        return { [weak self] in
            self?.inFlight.removeValue(forKey: id)
            flight.cancel()
        }
    }

    // MARK: Request builders

    static func searchRequest(query: String, near: MapSearchRegion?) -> MKLocalSearch.Request {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let near {
            let clampedRadius = min(near.radiusMeters, maxSearchRadiusMeters)
            let diameter = clampedRadius * 2
            var region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: near.latitude, longitude: near.longitude),
                latitudinalMeters: diameter,
                longitudinalMeters: diameter
            )
            // Near ±90° latitude, MKCoordinateRegion(center:latitudinalMeters:longitudinalMeters:)
            // divides by cos(latitude), which can overflow longitudeDelta past 360° or to infinity.
            let latDelta = region.span.latitudeDelta
            let lonDelta = region.span.longitudeDelta
            region.span = MKCoordinateSpan(
                latitudeDelta: latDelta.isFinite ? min(max(latDelta, 0), 180) : 180,
                longitudeDelta: lonDelta.isFinite ? min(max(lonDelta, 0), 360) : 360
            )
            request.region = region
        }
        return request
    }

    static func directionsRequest(
        from: MapCoordinate,
        to: MapCoordinate,
        transport: MapTransport,
        alternatives: Bool
    ) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = MKMapItem(location: from.clLocation, address: nil)
        request.destination = MKMapItem(location: to.clLocation, address: nil)
        request.transportType = transport.mkTransportType
        request.requestsAlternateRoutes = alternatives
        return request
    }

    // MARK: Live MapKit runners

    private static func liveSearch(
        request: MKLocalSearch.Request,
        limit: Int,
        finish: @escaping @MainActor (Result<[MapPlace], DeviceCallError>) -> Void
    ) -> @MainActor () -> Void {
        let search = MKLocalSearch(request: request)
        search.start { response, error in
            finish(Self.searchResult(items: response?.mapItems, error: error, limit: limit))
        }
        return { search.cancel() }
    }

    private static func liveDirections(
        request: MKDirections.Request,
        transport: MapTransport,
        finish: @escaping @MainActor (Result<[MapRoute], DeviceCallError>) -> Void
    ) -> @MainActor () -> Void {
        let directions = MKDirections(request: request)
        directions.calculate { response, error in
            let routes = response?.routes.map { Self.mapRoute($0, requestedTransport: transport) }
            let result = Self.directionsResult(routes: routes, error: error)
            Self.onMain { finish(result) }
        }
        return { directions.cancel() }
    }

    private static func liveTravelTime(
        request: MKDirections.Request,
        transport: MapTransport,
        finish: @escaping @MainActor (Result<MapTravelTime, DeviceCallError>) -> Void
    ) -> @MainActor () -> Void {
        let directions = MKDirections(request: request)
        directions.calculateETA { response, error in
            let travelTime = response.map { Self.mapTravelTime($0, requestedTransport: transport) }
            let result = Self.travelTimeResult(travelTime: travelTime, error: error)
            Self.onMain { finish(result) }
        }
        return { directions.cancel() }
    }

    private nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            Task { @MainActor in work() }
        }
    }

    // MARK: MapKit mapping & error handling

    /// Maps an `MKMapItem` using macOS/iOS 26 APIs (`location`, `address`,
    /// `pointOfInterestCategory`, `phoneNumber`, `url`), returning `nil` if
    /// the item's coordinate is not finite or out of range.
    nonisolated static func mapPlace(_ item: MKMapItem) -> MapPlace? {
        let coordinate = item.location.coordinate
        guard coordinate.latitude.isFinite, (-90...90).contains(coordinate.latitude),
              coordinate.longitude.isFinite, (-180...180).contains(coordinate.longitude)
        else { return nil }
        let address = nonEmpty(item.address?.fullAddress) ?? nonEmpty(item.address?.shortAddress)
        return MapPlace(
            name: nonEmpty(item.name),
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            address: address,
            phone: nonEmpty(item.phoneNumber),
            url: nonEmpty(item.url?.absoluteString),
            category: nonEmpty(item.pointOfInterestCategory?.rawValue)
        )
    }

    nonisolated static func mapRoute(_ route: MKRoute, requestedTransport: MapTransport) -> MapRoute {
        MapRoute(
            name: route.name,
            distanceMeters: nonNegativeFinite(route.distance),
            expectedTravelTimeSeconds: nonNegativeFinite(route.expectedTravelTime),
            transport: MapTransport.from(route.transportType, fallback: requestedTransport),
            advisories: route.advisoryNotices,
            steps: route.steps.map { step in
                MapRouteStep(
                    instructions: step.instructions,
                    distanceMeters: nonNegativeFinite(step.distance)
                )
            }
        )
    }

    nonisolated static func mapTravelTime(_ response: MKDirections.ETAResponse, requestedTransport: MapTransport) -> MapTravelTime {
        let arrival = response.expectedArrivalDate.timeIntervalSince1970.isFinite ? response.expectedArrivalDate : nil
        return MapTravelTime(
            expectedTravelTimeSeconds: nonNegativeFinite(response.expectedTravelTime),
            distanceMeters: nonNegativeFinite(response.distance),
            expectedArrivalDate: arrival,
            transport: MapTransport.from(response.transportType, fallback: requestedTransport)
        )
    }

    /// Maps a local search callback to a `Result`. Checks `error` first so an
    /// empty `items: []` paired with a non-nil error (other than
    /// `MKError.placemarkNotFound`) is surfaced as a failure rather than `[]`.
    nonisolated static func searchResult(items: [MKMapItem]?, error: Error?, limit: Int) -> Result<[MapPlace], DeviceCallError> {
        if let error {
            if let mkError = error as? MKError, mkError.code == .placemarkNotFound {
                return .success([])
            }
            return .failure(mapError("maps.search", error))
        }
        let cappedLimit = max(1, min(limit, maxSearchLimit))
        let places = (items ?? []).compactMap(mapPlace)
        return .success(Array(places.prefix(cappedLimit)))
    }

    /// Maps a directions callback to a `Result`. `MKError.directionsNotFound`
    /// and all network/server errors fail cleanly with `code: "failed"`.
    nonisolated static func directionsResult(routes: [MapRoute]?, error: Error?) -> Result<[MapRoute], DeviceCallError> {
        if let error {
            return .failure(mapError("maps.directions", error))
        }
        return .success(routes ?? [])
    }

    /// Maps an ETA callback to a `Result`.
    nonisolated static func travelTimeResult(travelTime: MapTravelTime?, error: Error?) -> Result<MapTravelTime, DeviceCallError> {
        if let error {
            return .failure(mapError("maps.travelTime", error))
        }
        guard let travelTime else {
            return .failure(DeviceCallError("failed", "maps.travelTime: Apple Maps returned no travel time"))
        }
        return .success(travelTime)
    }

    nonisolated static func mapError(_ method: String, _ error: Error) -> DeviceCallError {
        if let mkError = error as? MKError {
            switch mkError.code {
            case .directionsNotFound:
                return DeviceCallError("failed", "\(method): no route found between the given coordinates")
            case .placemarkNotFound:
                return DeviceCallError("failed", "\(method): location could not be resolved")
            case .loadingThrottled:
                return DeviceCallError("failed", "\(method): too many requests, try again shortly")
            case .serverFailure:
                return DeviceCallError("failed", "\(method): Apple Maps server error")
            case .decodingFailed:
                return DeviceCallError("failed", "\(method): couldn't read the Apple Maps response")
            default:
                return DeviceCallError("failed", "\(method): \(mkError.localizedDescription)")
            }
        }
        if let urlError = error as? URLError {
            return DeviceCallError("failed", "\(method): network error (\(urlError.localizedDescription))")
        }
        return DeviceCallError("failed", "\(method): \(error.localizedDescription)")
    }

    private nonisolated static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    private nonisolated static func nonNegativeFinite(_ value: Double) -> Double {
        value.isFinite && value >= 0 ? value : 0
    }
}

extension DeviceBridge {
    /// Turns on `device.maps`: `hello` lists `maps.search`, `maps.directions`,
    /// and `maps.travelTime`. Needs no permission or ledger prompt and works in
    /// headless runs too. `provider` is Apple MapKit by default.
    public func addMaps(_ provider: MapsProvider? = nil) {
        let provider = provider ?? SystemMapsProvider()
        addMethod("maps.search") { params, reply in
            do {
                let (query, near, limit) = try Self.parseMapSearch(params)
                return provider.search(query: query, near: near, limit: limit) { result in
                    reply(result.map { $0.map(Self.mapPlaceReply) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "maps.search: \(error)")))
                return nil
            }
        }
        addMethod("maps.directions") { params, reply in
            do {
                let (from, to, transport, alternatives) = try Self.parseMapDirections(params)
                return provider.directions(from: from, to: to, transport: transport, alternatives: alternatives) { result in
                    reply(result.map { $0.map(Self.mapRouteReply) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "maps.directions: \(error)")))
                return nil
            }
        }
        addMethod("maps.travelTime") { params, reply in
            do {
                let (from, to, transport) = try Self.parseMapTravelTime(params)
                return provider.travelTime(from: from, to: to, transport: transport) { result in
                    reply(result.map { Self.mapTravelTimeReply($0) as Any })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "maps.travelTime: \(error)")))
                return nil
            }
        }
    }

    // MARK: Parameter parsing

    private static func parseMapSearch(_ params: [String: Any]) throws -> (String, MapSearchRegion?, Int) {
        guard let rawQuery = params["query"] as? String else {
            throw DeviceCallError("failed", "maps.search needs a query")
        }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw DeviceCallError("failed", "maps.search needs a query")
        }

        var near: MapSearchRegion?
        if let rawNear = params["near"] {
            guard let dict = rawNear as? [String: Any],
                  let coordinate = parseCoordinate(dict)
            else {
                throw DeviceCallError("failed", "maps.search: near needs a latitude (-90 to 90) and longitude (-180 to 180)")
            }
            let radius: Double
            if let rawRadius = dict["radiusMeters"] {
                guard let parsed = strictDouble(rawRadius), parsed > 0 else {
                    throw DeviceCallError("failed", "maps.search: near.radiusMeters must be a positive number")
                }
                radius = min(parsed, SystemMapsProvider.maxSearchRadiusMeters)
            } else {
                radius = SystemMapsProvider.defaultSearchRadiusMeters
            }
            near = MapSearchRegion(latitude: coordinate.latitude, longitude: coordinate.longitude, radiusMeters: radius)
        }

        let limit: Int
        if let rawLimit = params["limit"] {
            guard let parsed = strictInt(rawLimit), (1...SystemMapsProvider.maxSearchLimit).contains(parsed) else {
                throw DeviceCallError("failed", "maps.search: limit must be a whole number from 1 to \(SystemMapsProvider.maxSearchLimit)")
            }
            limit = parsed
        } else {
            limit = SystemMapsProvider.defaultSearchLimit
        }

        return (query, near, limit)
    }

    private static func parseMapDirections(_ params: [String: Any]) throws -> (MapCoordinate, MapCoordinate, MapTransport, Bool) {
        let from = try requireCoordinate(params["from"], method: "maps.directions", label: "from")
        let to = try requireCoordinate(params["to"], method: "maps.directions", label: "to")
        let transport = try parseTransport(params["transport"], method: "maps.directions")
        let alternatives: Bool
        if let rawAlternatives = params["alternatives"] {
            guard let parsed = strictBool(rawAlternatives) else {
                throw DeviceCallError("failed", "maps.directions: alternatives must be true or false")
            }
            alternatives = parsed
        } else {
            alternatives = false
        }
        return (from, to, transport, alternatives)
    }

    private static func parseMapTravelTime(_ params: [String: Any]) throws -> (MapCoordinate, MapCoordinate, MapTransport) {
        let from = try requireCoordinate(params["from"], method: "maps.travelTime", label: "from")
        let to = try requireCoordinate(params["to"], method: "maps.travelTime", label: "to")
        let transport = try parseTransport(params["transport"], method: "maps.travelTime")
        return (from, to, transport)
    }

    private static func requireCoordinate(_ value: Any?, method: String, label: String) throws -> MapCoordinate {
        guard let dict = value as? [String: Any], let coordinate = parseCoordinate(dict) else {
            throw DeviceCallError("failed", "\(method): \(label) needs a latitude (-90 to 90) and longitude (-180 to 180)")
        }
        return coordinate
    }

    private static func parseCoordinate(_ dict: [String: Any]) -> MapCoordinate? {
        guard let latitude = strictDouble(dict["latitude"]), (-90...90).contains(latitude),
              let longitude = strictDouble(dict["longitude"]), (-180...180).contains(longitude)
        else { return nil }
        return MapCoordinate(latitude: latitude, longitude: longitude)
    }

    private static func parseTransport(_ value: Any?, method: String) throws -> MapTransport {
        guard let value else { return .driving }
        guard let name = value as? String, let transport = MapTransport(rawValue: name) else {
            throw DeviceCallError("failed", "\(method): transport must be \"driving\", \"walking\" or \"transit\"")
        }
        return transport
    }

    private static func isStrictBool(_ value: Any) -> Bool {
        if type(of: value) == Bool.self { return true }
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func strictBool(_ value: Any) -> Bool? {
        guard isStrictBool(value) else { return nil }
        return value as? Bool
    }

    private static func strictDouble(_ value: Any?) -> Double? {
        guard let value, !isStrictBool(value) else { return nil }
        let number: Double
        if let d = value as? Double {
            number = d
        } else if let i = value as? Int {
            number = Double(i)
        } else if let n = value as? NSNumber {
            number = n.doubleValue
        } else {
            return nil
        }
        return number.isFinite ? number : nil
    }

    private static func strictInt(_ value: Any?) -> Int? {
        guard let value, !isStrictBool(value) else { return nil }
        if let i = value as? Int { return i }
        if let d = strictDouble(value), d.rounded() == d { return Int(exactly: d) }
        return nil
    }

    // MARK: Wire serialization

    static func mapPlaceReply(_ place: MapPlace) -> [String: Any] {
        var reply: [String: Any] = [
            "latitude": place.latitude,
            "longitude": place.longitude,
        ]
        let fields: [(String, String?)] = [
            ("name", place.name),
            ("address", place.address),
            ("phone", place.phone),
            ("url", place.url),
            ("category", place.category),
        ]
        for (key, value) in fields {
            if let value, !value.isEmpty { reply[key] = value }
        }
        return reply
    }

    static func mapRouteReply(_ route: MapRoute) -> [String: Any] {
        [
            "name": route.name,
            "distanceMeters": route.distanceMeters,
            "expectedTravelTimeSeconds": route.expectedTravelTimeSeconds,
            "transport": route.transport.rawValue,
            "advisories": route.advisories,
            "steps": route.steps.map { step -> [String: Any] in
                [
                    "instructions": step.instructions,
                    "distanceMeters": step.distanceMeters,
                ]
            },
        ]
    }

    static func mapTravelTimeReply(_ eta: MapTravelTime) -> [String: Any] {
        var reply: [String: Any] = [
            "expectedTravelTimeSeconds": eta.expectedTravelTimeSeconds,
            "distanceMeters": eta.distanceMeters,
            "transport": eta.transport.rawValue,
        ]
        if let arrival = eta.expectedArrivalDate, arrival.timeIntervalSince1970.isFinite {
            reply["expectedArrivalDate"] = Dialog.formatDate(arrival)
        }
        return reply
    }
}
