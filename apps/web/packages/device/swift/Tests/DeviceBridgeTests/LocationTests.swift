import CoreLocation
@testable import DeviceBridge
import MapKit
import XCTest

/// A location provider in memory: fixes and places the test hands out.
@MainActor
private final class FakeLocation: LocationProvider {
    final class FakeWatch: StreamSource {
        let accuracy: LocationAccuracy
        let update: @MainActor (CLLocation) -> Void
        let failed: @MainActor (DeviceCallError) -> Void
        var stops = 0

        init(_ accuracy: LocationAccuracy, update: @escaping @MainActor (CLLocation) -> Void, failed: @escaping @MainActor (DeviceCallError) -> Void) {
            self.accuracy = accuracy
            self.update = update
            self.failed = failed
        }

        func stop() { stops += 1 }
    }

    var status: PermissionStatus
    var answer: PermissionStatus = .authorized
    var prompts = 0
    /// What `current` answers; nil holds the call until cancelled.
    var fix: Result<CLLocation, DeviceCallError>?
    var asked: [LocationAccuracy] = []
    var cancels = 0
    var watches: [FakeWatch] = []
    var places: [GeoPlace] = []
    var geocoded: [String] = []
    var reversed: [[Double]] = []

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

    func current(_ accuracy: LocationAccuracy, done: @escaping @MainActor (Result<CLLocation, DeviceCallError>) -> Void) -> () -> Void {
        asked.append(accuracy)
        if let fix { done(fix) }
        return { [weak self] in self?.cancels += 1 }
    }

    func watch(
        _ accuracy: LocationAccuracy, update: @escaping @MainActor (CLLocation) -> Void,
        failed: @escaping @MainActor (DeviceCallError) -> Void
    ) -> StreamSource {
        let watch = FakeWatch(accuracy, update: update, failed: failed)
        watches.append(watch)
        return watch
    }

    func geocode(_ address: String, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void) -> () -> Void {
        geocoded.append(address)
        done(.success(places))
        return {}
    }

    func reverseGeocode(
        latitude: Double, longitude: Double, done: @escaping @MainActor (Result<[GeoPlace], DeviceCallError>) -> Void
    ) -> () -> Void {
        reversed.append([latitude, longitude])
        done(.success(places))
        return {}
    }
}

/// The ledger's prompt, answering "always".
@MainActor
private final class Always: LedgerPrompter {
    func askPermission(_ capability: String, notebook: String, id: Int, answer: @escaping @MainActor (LedgerAnswer?) -> Void) {
        answer(.always)
    }

    func dismissPermission(_ id: Int) {}
}

@MainActor
final class LocationTests: XCTestCase {
    private lazy var always = Always()
    private var nextID = 0

    private let paris = CLLocation(
        coordinate: CLLocationCoordinate2D(latitude: 48.85, longitude: 2.35), altitude: 35,
        horizontalAccuracy: 5, verticalAccuracy: 3, course: -1, speed: 1.5,
        timestamp: Date(timeIntervalSince1970: 1_700_000_000))

    /// A bridge with location; kernel 1 runs a.ipynb, kernel 2 none.
    private func bridge(_ provider: FakeLocation) -> DeviceBridge {
        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.ledgerPrompter = always
        bridge.setNotebook("a.ipynb", for: 1)
        bridge.addLocation(provider)
        return bridge
    }

    private func call(_ bridge: DeviceBridge, _ method: String, _ params: [String: Any] = [:], owner: Int = 1, id: Int? = nil) -> [String: Any]? {
        nextID += 1
        var answer: [String: Any]?
        bridge.respond(to: ["id": id ?? nextID, "owner": owner, "method": method, "params": params]) { answer = $0 }
        return answer
    }

    private func errorCode(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    func testHelloListsTheNamespace() {
        let capabilities = bridge(FakeLocation(.authorized)).capabilities
        for method in [
            "location.authorizationStatus", "location.requestAuthorization", "location.current",
            "location.watch", "location.geocode", "location.reverseGeocode",
        ] {
            XCTAssertTrue(capabilities.contains(method), method)
        }
        let bare = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        XCTAssertFalse(bare.capabilities.contains { $0.hasPrefix("location.") })
    }

    func testCurrentAsksThenAnswersTheFix() throws {
        let provider = FakeLocation(.notDetermined)
        provider.fix = .success(paris)
        let reply = call(bridge(provider), "location.current", ["accuracy": "city"])
        let fix = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertEqual(provider.prompts, 1)
        XCTAssertEqual(provider.asked, [.city])
        XCTAssertEqual(fix["latitude"] as? Double, 48.85)
        XCTAssertEqual(fix["longitude"] as? Double, 2.35)
        XCTAssertEqual(fix["accuracy"] as? Double, 5)
        XCTAssertEqual(fix["altitude"] as? Double, 35)
        XCTAssertEqual(fix["altitudeAccuracy"] as? Double, 3)
        XCTAssertEqual(fix["speed"] as? Double, 1.5)
        XCTAssertNil(fix["course"], "an unknown course is left out")
        XCTAssertEqual(fix["timestamp"] as? Double, 1_700_000_000_000)
    }

    func testDefaultsToBestAndRejectsAnUnknownAccuracy() {
        let provider = FakeLocation(.authorized)
        provider.fix = .success(paris)
        let bridge = bridge(provider)
        XCTAssertNotNil(call(bridge, "location.current")?["result"])
        XCTAssertEqual(errorCode(call(bridge, "location.current", ["accuracy": "street"])), "failed")
        XCTAssertEqual(provider.asked, [.best])
    }

    func testABadAccuracyFailsBeforeAnyPrompt() {
        let provider = FakeLocation(.notDetermined)
        let bridge = bridge(provider)
        XCTAssertEqual(errorCode(call(bridge, "location.current", ["accuracy": 3])), "failed")
        XCTAssertEqual(errorCode(call(bridge, "location.watch", ["accuracy": "street"])), "failed")
        XCTAssertEqual(provider.prompts, 0, "the system prompt never showed")
        XCTAssertEqual(provider.status, .notDetermined)
    }

    func testAnAltitudeKnownExactlyIsKept() {
        let exact = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 2), altitude: 10,
            horizontalAccuracy: 5, verticalAccuracy: 0, timestamp: Date())
        XCTAssertEqual(DeviceBridge.fixReply(exact)["altitude"] as? Double, 10)
        let unknown = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 2), altitude: 10,
            horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: Date())
        XCTAssertNil(DeviceBridge.fixReply(unknown)["altitude"])
    }

    func testRefusalsRejectDenied() {
        let provider = FakeLocation(.notDetermined)
        provider.answer = .denied
        provider.fix = .success(paris)
        let bridge = bridge(provider)
        XCTAssertEqual(errorCode(call(bridge, "location.current")), "denied")
        XCTAssertEqual(errorCode(call(bridge, "location.current", owner: 2)), "denied", "no notebook")
        XCTAssertTrue(provider.asked.isEmpty)
    }

    func testReducedAccuracyReadsAsSuchAndStillAnswers() {
        let provider = FakeLocation(.reducedAccuracy)
        provider.fix = .success(paris)
        let bridge = bridge(provider)
        XCTAssertEqual(call(bridge, "location.authorizationStatus")?["result"] as? String, "reducedAccuracy")
        XCTAssertNotNil(call(bridge, "location.current")?["result"])
    }

    func testAFailedFixAnswersItsCode() {
        let provider = FakeLocation(.authorized)
        provider.fix = .failure(DeviceCallError("failed", "no fix"))
        XCTAssertEqual(errorCode(call(bridge(provider), "location.current")), "failed")
    }

    func testCancellingCurrentStopsTheSearch() {
        let provider = FakeLocation(.authorized)
        let bridge = bridge(provider)
        var answer: [String: Any]?
        bridge.respond(to: ["id": 7, "owner": 1, "method": "location.current", "params": [:]]) { answer = $0 }
        XCTAssertNil(answer)
        _ = bridge.handle(["id": 7, "cancel": true])
        XCTAssertEqual(provider.cancels, 1)
        XCTAssertEqual(errorCode(answer), "cancelled")
    }

    func testWatchStreamsFixesUntilClosed() throws {
        let provider = FakeLocation(.authorized)
        let bridge = bridge(provider)
        let opened = call(bridge, "location.watch", ["accuracy": "block"], id: 1)
        let stream = try XCTUnwrap((opened?["result"] as? [String: Any])?["stream"] as? Int)
        let watch = try XCTUnwrap(provider.watches.first)
        XCTAssertEqual(watch.accuracy, .block)
        watch.update(paris)
        let next = call(bridge, "stream.next", ["stream": stream])
        let values = try XCTUnwrap((next?["result"] as? [String: Any])?["values"] as? [[String: Any]])
        XCTAssertEqual(values.first?["latitude"] as? Double, 48.85)

        _ = call(bridge, "stream.close", ["stream": stream])
        XCTAssertEqual(watch.stops, 1)
    }

    func testAWatchThatFailsEndsWithTheError() throws {
        let provider = FakeLocation(.authorized)
        let bridge = bridge(provider)
        let opened = call(bridge, "location.watch", id: 1)
        let stream = try XCTUnwrap((opened?["result"] as? [String: Any])?["stream"] as? Int)
        provider.watches[0].failed(DeviceCallError("denied", "turned off"))
        XCTAssertEqual(errorCode(call(bridge, "stream.next", ["stream": stream])), "denied")
    }

    func testAReleaseStopsTheWatch() throws {
        let provider = FakeLocation(.authorized)
        let bridge = bridge(provider)
        _ = call(bridge, "location.watch", id: 1)
        bridge.dropPage()
        XCTAssertEqual(provider.watches.first?.stops, 1)
    }

    func testWatchNeedsThePermission() {
        let provider = FakeLocation(.denied)
        XCTAssertEqual(errorCode(call(bridge(provider), "location.watch")), "denied")
        XCTAssertTrue(provider.watches.isEmpty)
    }

    func testGeocodingNeedsNoPermissionAndAnswersPlaces() throws {
        let provider = FakeLocation(.denied)
        provider.places = [GeoPlace(name: "Eiffel Tower", street: "", city: "Paris", countryCode: "FR", latitude: 48.86, longitude: 2.29)]
        let bridge = bridge(provider)
        let found = try XCTUnwrap(call(bridge, "location.geocode", ["address": "Champ de Mars"])?["result"] as? [[String: Any]])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0]["name"] as? String, "Eiffel Tower")
        XCTAssertEqual(found[0]["city"] as? String, "Paris")
        XCTAssertNil(found[0]["street"], "empty parts are left out")
        XCTAssertEqual(found[0]["latitude"] as? Double, 48.86)
        XCTAssertNotNil(call(bridge, "location.reverseGeocode", ["latitude": 48.85, "longitude": 2.35], owner: 2)?["result"])
        XCTAssertEqual(provider.geocoded, ["Champ de Mars"])
        XCTAssertEqual(provider.reversed, [[48.85, 2.35]])
    }

    func testGeocodingChecksItsArguments() {
        let provider = FakeLocation(.authorized)
        let bridge = bridge(provider)
        XCTAssertEqual(errorCode(call(bridge, "location.geocode", ["address": " "])), "failed")
        XCTAssertEqual(errorCode(call(bridge, "location.reverseGeocode", ["latitude": 91, "longitude": 0])), "failed")
        XCTAssertEqual(errorCode(call(bridge, "location.reverseGeocode", ["latitude": 0])), "failed")
        XCTAssertTrue(provider.geocoded.isEmpty && provider.reversed.isEmpty)
    }

    func testCoreLocationStatusesMap() {
        XCTAssertEqual(SystemLocationProvider.status(.notDetermined, .fullAccuracy), .notDetermined)
        XCTAssertEqual(SystemLocationProvider.status(.denied, .fullAccuracy), .denied)
        XCTAssertEqual(SystemLocationProvider.status(.restricted, .fullAccuracy), .restricted)
        XCTAssertEqual(SystemLocationProvider.status(.authorizedAlways, .fullAccuracy), .authorized)
        XCTAssertEqual(SystemLocationProvider.status(.authorizedAlways, .reducedAccuracy), .reducedAccuracy)
    }

    func testMapItemWithFullAddressMapsEveryField() {
        let item = MKMapItem(
            location: CLLocation(latitude: 37.3346, longitude: -122.0090),
            address: MKAddress(
                fullAddress: "1 Apple Park Way, Cupertino, CA 95014, United States",
                shortAddress: "1 Apple Park Way, Cupertino"))
        item.name = "Apple Park"

        let place = SystemLocationProvider.place(item)
        XCTAssertEqual(place.name, "Apple Park")
        XCTAssertEqual(place.street, "1 Apple Park Way")
        XCTAssertEqual(place.city, "Cupertino")
        XCTAssertEqual(place.region, "CA")
        XCTAssertEqual(place.postalCode, "95014")
        XCTAssertEqual(place.country, "United States")
        XCTAssertNil(place.countryCode, "manual MKMapItem has no addressRepresentations")
        XCTAssertEqual(place.latitude, 37.3346)
        XCTAssertEqual(place.longitude, -122.0090)

        let reply = DeviceBridge.placeReply(place)
        XCTAssertEqual(reply["name"] as? String, "Apple Park")
        XCTAssertEqual(reply["street"] as? String, "1 Apple Park Way")
        XCTAssertEqual(reply["city"] as? String, "Cupertino")
        XCTAssertEqual(reply["region"] as? String, "CA")
        XCTAssertEqual(reply["postalCode"] as? String, "95014")
        XCTAssertEqual(reply["country"] as? String, "United States")
        XCTAssertNil(reply["countryCode"])
        XCTAssertEqual(reply["latitude"] as? Double, 37.3346)
        XCTAssertEqual(reply["longitude"] as? Double, -122.0090)
    }

    func testMapItemWithNilAddressAndInvalidCoordinatesMapsCleanly() {
        let bare = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        bare.name = ""
        let barePlace = SystemLocationProvider.place(bare)
        XCTAssertEqual(barePlace, GeoPlace(latitude: 48.85, longitude: 2.35))

        let namedOnly = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        namedOnly.name = "Unnamed Point"
        let namedOnlyPlace = SystemLocationProvider.place(namedOnly)
        XCTAssertEqual(namedOnlyPlace, GeoPlace(name: "Unnamed Point", latitude: 48.85, longitude: 2.35))

        let invalid = MKMapItem(
            location: CLLocation(
                latitude: kCLLocationCoordinate2DInvalid.latitude,
                longitude: kCLLocationCoordinate2DInvalid.longitude),
            address: nil)
        invalid.name = "   "
        let invalidPlace = SystemLocationProvider.place(invalid)
        XCTAssertEqual(invalidPlace, GeoPlace())
    }

    func testMapItemAddressRepresentationsMapInternationalAndNonCityPlaces() {
        // US street address with full representations.
        let applePark = SystemLocationProvider.place(
            name: "Apple Park",
            fullAddress: "Apple Park\n1 Apple Park Way\nCupertino, CA  95014\nUnited States",
            cityName: "Cupertino",
            cityWithContext: "Cupertino, CA",
            countryName: "United States",
            countryCode: "US",
            latitude: 37.3349,
            longitude: -122.0090)
        XCTAssertEqual(
            applePark,
            GeoPlace(
                name: "Apple Park", street: "1 Apple Park Way", city: "Cupertino", region: "CA",
                postalCode: "95014", country: "United States", countryCode: "US",
                latitude: 37.3349, longitude: -122.0090))

        // City-only result without a street: region comes from cityWithContext(.short).
        let portland = SystemLocationProvider.place(
            name: "Portland",
            fullAddress: "Portland, OR\nUnited States",
            cityName: "Portland",
            cityWithContext: "Portland, OR",
            countryName: "United States",
            countryCode: "US",
            latitude: 45.5151,
            longitude: -122.6795)
        XCTAssertEqual(
            portland,
            GeoPlace(
                name: "Portland", city: "Portland", region: "OR",
                country: "United States", countryCode: "US",
                latitude: 45.5151, longitude: -122.6795))

        // Space-separated city/province context (Canada).
        let toronto = SystemLocationProvider.place(
            name: "Toronto",
            fullAddress: "Toronto ON\nCanada",
            cityName: "Toronto",
            cityWithContext: "Toronto ON",
            countryName: "Canada",
            countryCode: "CA",
            latitude: 43.6532,
            longitude: -79.3832)
        XCTAssertEqual(toronto.city, "Toronto")
        XCTAssertEqual(toronto.region, "ON")
        XCTAssertEqual(toronto.country, "Canada")
        XCTAssertEqual(toronto.countryCode, "CA")

        // UK address: country comes from regionName ("United Kingdom") and region from cityWithContext.
        let london = SystemLocationProvider.place(
            name: "10 Downing Street",
            fullAddress: "10 Downing Street\nLondon\nSW1A 2AA\nEngland",
            cityName: "City of Westminster, London",
            cityWithContext: "London, England",
            countryName: "United Kingdom",
            countryCode: "GB",
            latitude: 51.5035,
            longitude: -0.1277)
        XCTAssertEqual(london.street, "10 Downing Street")
        XCTAssertEqual(london.city, "City of Westminster, London")
        XCTAssertEqual(london.region, "England")
        XCTAssertEqual(london.postalCode, "SW1A 2AA")
        XCTAssertEqual(london.country, "United Kingdom")
        XCTAssertEqual(london.countryCode, "GB")

        // Japan: multi-line street from NSDataDetector is joined into one line.
        let tokyo = SystemLocationProvider.place(
            name: "2-8, Shibakoen 4-Chōme",
            fullAddress: "2-8, Shibakoen 4-Chōme\nMinato, Tokyo\nJapan 105-0011",
            cityName: "Minato",
            cityWithContext: "Minato, Tokyo",
            countryName: "Japan",
            countryCode: "JP",
            latitude: 35.6586,
            longitude: 139.7454)
        XCTAssertEqual(tokyo.street?.contains("\n"), false)
        XCTAssertEqual(tokyo.city, "Minato")
        XCTAssertEqual(tokyo.region, "Tokyo")
        XCTAssertEqual(tokyo.postalCode, "105-0011")
        XCTAssertEqual(tokyo.country, "Japan")
        XCTAssertEqual(tokyo.countryCode, "JP")

        // Country-only and state-only results have empty cityWithContext(.short): do not report them as a city.
        let countryOnly = SystemLocationProvider.place(
            name: "United States", fullAddress: "United States",
            cityName: "United States", cityWithContext: "",
            countryName: "United States", countryCode: "US",
            latitude: 39.9997, longitude: -98.6785)
        XCTAssertNil(countryOnly.city)
        XCTAssertNil(countryOnly.region)
        XCTAssertEqual(countryOnly.country, "United States")
        XCTAssertEqual(countryOnly.countryCode, "US")

        let stateOnly = SystemLocationProvider.place(
            name: "Oregon", fullAddress: "Oregon\nUnited States",
            cityName: "Oregon", cityWithContext: "",
            countryName: "United States", countryCode: "US",
            latitude: 44.0, longitude: -120.5)
        XCTAssertNil(stateOnly.city)
        XCTAssertEqual(stateOnly.country, "United States")

        // City-state keeps a non-empty cityWithContext(.short), so city is preserved and region stays nil.
        let singapore = SystemLocationProvider.place(
            name: "Singapore", fullAddress: "Singapore",
            cityName: "Singapore", cityWithContext: "Singapore",
            countryName: "Singapore", countryCode: "SG",
            latitude: 1.3521, longitude: 103.8198)
        XCTAssertEqual(singapore.city, "Singapore")
        XCTAssertNil(singapore.region)
        XCTAssertEqual(singapore.country, "Singapore")
        XCTAssertEqual(singapore.countryCode, "SG")

        // Street-level borough with empty cityWithContext still resolves city from the address.
        let brooklyn = SystemLocationProvider.place(
            name: "350 5th Ave",
            fullAddress: "350 5th Ave\nBrooklyn, NY  11215\nUnited States",
            cityName: "Brooklyn",
            cityWithContext: "",
            countryName: "United States",
            countryCode: "US",
            latitude: 40.672,
            longitude: -73.984)
        XCTAssertEqual(brooklyn.street, "350 5th Ave")
        XCTAssertEqual(brooklyn.city, "Brooklyn")
        XCTAssertEqual(brooklyn.region, "NY")
        XCTAssertEqual(brooklyn.postalCode, "11215")

        // Borough-prefixed city-only result (London): trailing city component matches cityWithContext.
        let londonCity = SystemLocationProvider.place(
            name: "London",
            fullAddress: "London\nEngland",
            cityName: "Southwark, London",
            cityWithContext: "London, England",
            countryName: "United Kingdom",
            countryCode: "GB",
            latitude: 51.5072,
            longitude: -0.1276)
        XCTAssertEqual(londonCity.city, "Southwark, London")
        XCTAssertEqual(londonCity.region, "England")
        XCTAssertEqual(londonCity.country, "United Kingdom")
        XCTAssertEqual(londonCity.countryCode, "GB")

        // Negative guards in regionFromContext: country suffix is never treated as region,
        // and a city prefix without a comma/whitespace delimiter is never stripped.
        let parisWithCountry = SystemLocationProvider.place(
            name: "Paris",
            fullAddress: "Paris\nFrance",
            cityName: "Paris",
            cityWithContext: "Paris, France",
            countryName: "France",
            countryCode: "FR",
            latitude: 48.8566,
            longitude: 2.3522)
        XCTAssertEqual(parisWithCountry.city, "Paris")
        XCTAssertNil(parisWithCountry.region)

        let partialPrefix = SystemLocationProvider.place(
            name: "Port",
            fullAddress: "Port\nUnited States",
            cityName: "Port",
            cityWithContext: "Portland",
            countryName: "United States",
            countryCode: "US",
            latitude: 45.5,
            longitude: -122.6)
        XCTAssertEqual(partialPrefix.city, "Port")
        XCTAssertNil(partialPrefix.region)

        // Ocean has neither city nor country.
        let ocean = SystemLocationProvider.place(
            name: "North Pacific Ocean", fullAddress: "North Pacific Ocean",
            cityName: "", cityWithContext: nil,
            countryName: nil, countryCode: nil,
            latitude: 21.95, longitude: -140.17)
        XCTAssertEqual(ocean, GeoPlace(name: "North Pacific Ocean", latitude: 21.95, longitude: -140.17))
    }

    func testMapKitAndCoreLocationErrorsMap() throws {
        // Not found errors map to an empty list, matching CLGeocoder behaviour.
        XCTAssertEqual(try SystemLocationProvider.places("location.geocode", nil, MKError(.placemarkNotFound)).get(), [])
        XCTAssertEqual(try SystemLocationProvider.places("location.geocode", nil, CLError(.geocodeFoundNoResult)).get(), [])
        XCTAssertEqual(try SystemLocationProvider.places("location.geocode", nil, CLError(.geocodeFoundPartialResult)).get(), [])
        XCTAssertEqual(try SystemLocationProvider.places("location.geocode", nil, nil).get(), [])
        XCTAssertEqual(try SystemLocationProvider.places("location.geocode", [], nil).get(), [])

        // Non-empty results win over an accompanying error.
        let item = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        item.name = "Paris"
        let recovered = try SystemLocationProvider.places("location.geocode", [item], MKError(.unknown)).get()
        XCTAssertEqual(recovered, [GeoPlace(name: "Paris", latitude: 48.85, longitude: 2.35)])

        // An empty array accompanied by an error must still report the error, not `[]`.
        let emptyWithError = SystemLocationProvider.places("location.geocode", [], MKError(.serverFailure))
        guard case .failure(let emptyCallError) = emptyWithError else {
            XCTFail("expected failure when items is empty and error is non-nil")
            return
        }
        XCTAssertEqual(emptyCallError.code, "failed")
        XCTAssertEqual(emptyCallError.message, "location.geocode: no network, or server error")

        // Network, throttle, server and other errors map to `failed`.
        let failureCases: [(String, Error, String?)] = [
            ("location.geocode", MKError(.loadingThrottled), "too many requests"),
            ("location.reverseGeocode", MKError(.serverFailure), "no network, or server error"),
            ("location.geocode", MKError(.unknown), nil),
            ("location.geocode", MKError(.decodingFailed), nil),
            ("location.geocode", CLError(.network), "no network, or too many requests"),
            ("location.reverseGeocode", URLError(.notConnectedToInternet), nil),
        ]
        for (method, error, detail) in failureCases {
            for items in [nil, []] as [[MKMapItem]?] {
                let result = SystemLocationProvider.places(method, items, error)
                guard case .failure(let callError) = result else {
                    XCTFail("expected failure for \(error)")
                    continue
                }
                XCTAssertEqual(callError.code, "failed")
                XCTAssertTrue(callError.message.hasPrefix("\(method): "), callError.message)
                if let detail {
                    XCTAssertTrue(callError.message.contains(detail), callError.message)
                }
            }
        }
    }

    func testSystemProviderGeocodeAndReverseGeocodeLifecycleAndCancel() throws {
        var capturedAddress: String?
        var capturedLocation: CLLocation?
        var finishGeocode: (@MainActor ([MKMapItem]?, Error?) -> Void)?
        var finishReverse: (@MainActor ([MKMapItem]?, Error?) -> Void)?
        var geocodeCancels = 0
        var reverseCancels = 0

        let provider = SystemLocationProvider(
            geocode: { address in
                capturedAddress = address
                return GeocodingCall(
                    start: { finishGeocode = $0 },
                    cancel: { geocodeCancels += 1 })
            },
            reverseGeocode: { location in
                capturedLocation = location
                return GeocodingCall(
                    start: { finishReverse = $0 },
                    cancel: { reverseCancels += 1 })
            })

        let item = MKMapItem(
            location: CLLocation(latitude: 37.3346, longitude: -122.0090),
            address: MKAddress(
                fullAddress: "1 Apple Park Way, Cupertino, CA 95014, United States",
                shortAddress: "1 Apple Park Way, Cupertino"))
        item.name = "Apple Park"

        // Normal geocode completion delivers mapped places, clears inFlight, and ignores a post-completion cancel.
        var geocodeResult: Result<[GeoPlace], DeviceCallError>?
        let cancelAfterGeocode = provider.geocode("1 Apple Park Way") { geocodeResult = $0 }
        XCTAssertEqual(capturedAddress, "1 Apple Park Way")
        XCTAssertEqual(provider.inFlightCount, 1)

        finishGeocode?([item], nil)
        XCTAssertEqual(provider.inFlightCount, 0)
        let places = try XCTUnwrap(geocodeResult).get()
        XCTAssertEqual(places.first?.name, "Apple Park")
        XCTAssertEqual(places.first?.street, "1 Apple Park Way")
        cancelAfterGeocode()
        XCTAssertEqual(geocodeCancels, 0, "cancelling after completion does not cancel the request")

        // Geocode error propagation preserves the `location.geocode:` prefix and clears inFlight.
        var geocodeErrorResult: Result<[GeoPlace], DeviceCallError>?
        _ = provider.geocode("1 Apple Park Way") { geocodeErrorResult = $0 }
        XCTAssertEqual(provider.inFlightCount, 1)
        finishGeocode?(nil, MKError(.serverFailure))
        XCTAssertEqual(provider.inFlightCount, 0)
        guard case .failure(let geocodeError) = try XCTUnwrap(geocodeErrorResult) else {
            return XCTFail("expected geocode failure")
        }
        XCTAssertEqual(geocodeError.code, "failed")
        XCTAssertTrue(geocodeError.message.hasPrefix("location.geocode: "), geocodeError.message)

        // Normal reverseGeocode completion passes coordinates, delivers mapped places, and ignores post-completion cancel.
        var reverseResult: Result<[GeoPlace], DeviceCallError>?
        let cancelAfterReverse = provider.reverseGeocode(latitude: 37.3346, longitude: -122.0090) { reverseResult = $0 }
        XCTAssertEqual(capturedLocation?.coordinate.latitude, 37.3346)
        XCTAssertEqual(capturedLocation?.coordinate.longitude, -122.0090)
        XCTAssertEqual(provider.inFlightCount, 1)

        finishReverse?([item], nil)
        XCTAssertEqual(provider.inFlightCount, 0)
        let reversedPlaces = try XCTUnwrap(reverseResult).get()
        XCTAssertEqual(reversedPlaces.first?.name, "Apple Park")
        XCTAssertEqual(reversedPlaces.first?.city, "Cupertino")
        cancelAfterReverse()
        XCTAssertEqual(reverseCancels, 0, "cancelling after reverseGeocode completion does not cancel the request")

        // ReverseGeocode error propagation preserves the `location.reverseGeocode:` prefix and clears inFlight.
        var reverseErrorResult: Result<[GeoPlace], DeviceCallError>?
        _ = provider.reverseGeocode(latitude: 48.85, longitude: 2.35) { reverseErrorResult = $0 }
        XCTAssertEqual(provider.inFlightCount, 1)
        finishReverse?(nil, MKError(.loadingThrottled))
        XCTAssertEqual(provider.inFlightCount, 0)
        guard case .failure(let reverseError) = try XCTUnwrap(reverseErrorResult) else {
            return XCTFail("expected reverseGeocode failure")
        }
        XCTAssertEqual(reverseError.code, "failed")
        XCTAssertTrue(reverseError.message.hasPrefix("location.reverseGeocode: "), reverseError.message)

        // Cancelling an in-flight reverse geocode cancels the request once, clears inFlight,
        // and drops any late completion (items or error).
        var reverseCalls = 0
        let cancelReverse = provider.reverseGeocode(latitude: 48.85, longitude: 2.35) { _ in reverseCalls += 1 }
        XCTAssertEqual(capturedLocation?.coordinate.latitude, 48.85)
        XCTAssertEqual(capturedLocation?.coordinate.longitude, 2.35)
        XCTAssertEqual(provider.inFlightCount, 1)

        cancelReverse()
        cancelReverse()
        XCTAssertEqual(reverseCancels, 1, "cancel is idempotent")
        XCTAssertEqual(provider.inFlightCount, 0)

        finishReverse?([item], nil)
        finishReverse?(nil, MKError(.serverFailure))
        XCTAssertEqual(reverseCalls, 0, "done is never called after cancel")
    }

    func testSystemProviderNilMapKitRequestsAnswerEmpty() throws {
        // Real MapKit request factories return nil for an empty address or invalid coordinates.
        let provider = SystemLocationProvider()

        var geocodeResult: Result<[GeoPlace], DeviceCallError>?
        let cancelEmpty = provider.geocode("") { geocodeResult = $0 }
        XCTAssertEqual(try XCTUnwrap(geocodeResult).get(), [])
        XCTAssertEqual(provider.inFlightCount, 0)
        cancelEmpty()

        var reverseResult: Result<[GeoPlace], DeviceCallError>?
        let cancelInvalid = provider.reverseGeocode(latitude: 999, longitude: 999) { reverseResult = $0 }
        XCTAssertEqual(try XCTUnwrap(reverseResult).get(), [])
        XCTAssertEqual(provider.inFlightCount, 0)
        cancelInvalid()
    }

    func testCancellingGeocodeThroughBridgeCancelsRequestAndSuppressesLateReply() {
        var finish: (@MainActor ([MKMapItem]?, Error?) -> Void)?
        var cancels = 0
        let provider = SystemLocationProvider(
            geocode: { _ in
                GeocodingCall(start: { finish = $0 }, cancel: { cancels += 1 })
            },
            reverseGeocode: { _ in nil })

        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addLocation(provider)

        var replies: [[String: Any]] = []
        bridge.respond(to: ["id": 42, "owner": 1, "method": "location.geocode", "params": ["address": "Paris"]]) {
            replies.append($0)
        }
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(provider.inFlightCount, 1)

        _ = bridge.handle(["id": 42, "cancel": true])
        XCTAssertEqual(cancels, 1)
        XCTAssertEqual(provider.inFlightCount, 0)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(errorCode(replies.first), "cancelled")

        let item = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        finish?([item], nil)
        XCTAssertEqual(replies.count, 1, "a late MapKit callback never answers twice")
    }

    func testLateCallbackFromCancelledGeocodeNeverEvictsSubsequentCall() throws {
        var completions: [@MainActor ([MKMapItem]?, Error?) -> Void] = []
        var cancels: [Int] = []
        let provider = SystemLocationProvider(
            geocode: { _ in
                let index = cancels.count
                cancels.append(0)
                return GeocodingCall(
                    start: { completions.append($0) },
                    cancel: { cancels[index] += 1 })
            },
            reverseGeocode: { _ in nil })

        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addLocation(provider)

        let item = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        item.name = "Paris"

        // Run several rounds so the allocator reuses freed GeocodingCall storage
        // between a cancelled call and the next call (regression for ObjectIdentifier ABA).
        for round in 0..<10 {
            let id1 = round * 4 + 1
            let id2 = round * 4 + 2
            var reply1: [[String: Any]] = []
            var reply2: [[String: Any]] = []

            bridge.respond(to: ["id": id1, "owner": 1, "method": "location.geocode", "params": ["address": "First"]]) {
                reply1.append($0)
            }
            let finish1 = completions.last
            let cancelIndex1 = cancels.count - 1

            _ = bridge.handle(["id": id1, "cancel": true])
            XCTAssertEqual(cancels[cancelIndex1], 1)
            XCTAssertEqual(errorCode(reply1.first), "cancelled")
            XCTAssertEqual(provider.inFlightCount, 0)

            bridge.respond(to: ["id": id2, "owner": 1, "method": "location.geocode", "params": ["address": "Second"]]) {
                reply2.append($0)
            }
            let finish2 = completions.last
            XCTAssertEqual(provider.inFlightCount, 1)

            // Late callback from cancelled call 1 must neither fire reply1 again nor evict call 2.
            finish1?([item], nil)
            XCTAssertEqual(reply1.count, 1)
            XCTAssertTrue(reply2.isEmpty)
            XCTAssertEqual(provider.inFlightCount, 1, "late callback from cancelled call must not evict call 2")

            // Call 2 still completes normally.
            finish2?([item], nil)
            XCTAssertEqual(provider.inFlightCount, 0)
            let places = try XCTUnwrap(reply2.first?["result"] as? [[String: Any]])
            XCTAssertEqual(places.first?["name"] as? String, "Paris")

            // Verify call 2 also remains cancellable after a late callback from call 1.
            let id3 = round * 4 + 3
            let id4 = round * 4 + 4
            var reply4: [[String: Any]] = []
            bridge.respond(to: ["id": id3, "owner": 1, "method": "location.geocode", "params": ["address": "Third"]]) { _ in }
            let finish3 = completions.last
            _ = bridge.handle(["id": id3, "cancel": true])

            bridge.respond(to: ["id": id4, "owner": 1, "method": "location.geocode", "params": ["address": "Fourth"]]) {
                reply4.append($0)
            }
            let cancelIndex4 = cancels.count - 1
            finish3?([item], nil)
            XCTAssertEqual(provider.inFlightCount, 1)

            _ = bridge.handle(["id": id4, "cancel": true])
            XCTAssertEqual(cancels[cancelIndex4], 1, "subsequent call must remain cancellable")
            XCTAssertEqual(errorCode(reply4.first), "cancelled")
            XCTAssertEqual(provider.inFlightCount, 0)
        }
    }

    func testCancellingAfterProviderDeallocationStillCancelsOnce() {
        var finish: (@MainActor ([MKMapItem]?, Error?) -> Void)?
        var cancels = 0
        var doneCalls = 0
        var weakProvider: () -> SystemLocationProvider? = { nil }
        let cancel: () -> Void
        do {
            let provider = SystemLocationProvider(
                geocode: { _ in
                    GeocodingCall(start: { finish = $0 }, cancel: { cancels += 1 })
                },
                reverseGeocode: { _ in nil })
            weakProvider = { [weak provider] in provider }
            cancel = provider.geocode("Paris") { _ in doneCalls += 1 }
        }
        XCTAssertNil(weakProvider())

        cancel()
        cancel()
        XCTAssertEqual(cancels, 1, "cancel still cancels the underlying request once even after provider deinit")

        let item = MKMapItem(location: CLLocation(latitude: 48.85, longitude: 2.35), address: nil)
        finish?([item], nil)
        XCTAssertEqual(doneCalls, 0)

        // A request that already completed before provider deallocation is not cancelled later.
        var completedCancels = 0
        var finishCompleted: (@MainActor ([MKMapItem]?, Error?) -> Void)?
        var completedCalls = 0
        let cancelCompleted: () -> Void
        do {
            let provider = SystemLocationProvider(
                geocode: { _ in
                    GeocodingCall(start: { finishCompleted = $0 }, cancel: { completedCancels += 1 })
                },
                reverseGeocode: { _ in nil })
            cancelCompleted = provider.geocode("Paris") { _ in completedCalls += 1 }
            finishCompleted?([item], nil)
        }
        XCTAssertEqual(completedCalls, 1)
        cancelCompleted()
        XCTAssertEqual(completedCancels, 0, "settled request is not cancelled after provider deinit")
    }
}
