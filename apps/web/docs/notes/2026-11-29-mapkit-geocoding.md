## 2026-11-29, MapKit geocoding (#572)

Moved `SystemLocationProvider.geocode` and `reverseGeocode` in
`packages/device/swift/Sources/DeviceBridge/Location.swift` off deprecated
`CLGeocoder` / `CLPlacemark` onto MapKit's macOS 26 / iOS 26 geocoding APIs
(`MKGeocodingRequest` and `MKReverseGeocodingRequest`).

What changed and what we learned:

- **Requests and cancellation**: Both `MKGeocodingRequest(addressString:)` and
  `MKReverseGeocodingRequest(location:)` have failable initializers (returning
  `nil` for an empty address string or invalid coordinates), which now answer
  `[]` immediately without leaving an entry in `inFlight`. Active requests are
  wrapped in an internal `GeocodingCall` so `geocode` and `reverseGeocode`
  share one lifecycle path. `SystemLocationProvider.inFlight` is now keyed by a
  monotonic `UInt64` token (for both `current` and geocoding calls) rather than
  `ObjectIdentifier`, preventing ABA address reuse where a cancelled call's
  late callback could evict a subsequent call allocated at the same address.
  `GeocodingCall` also tracks a `settled` flag so `cancel()` stays idempotent,
  drops late callbacks, and still cancels the underlying MapKit request even if
  `SystemLocationProvider` has already been deallocated.
- **Mapping `MKMapItem` to `GeoPlace` without deprecated `placemark`**:
  MapKit's iOS 26 / macOS 26 `MKMapItem` exposes `location`, `address`, and
  `addressRepresentations` instead of structured placemark fields.
  `MKAddressRepresentations.regionName` and `region?.identifier` carry the
  country name and ISO country code (not state/province), while `cityName`
  falls back to the state or country name with an empty
  `cityWithContext(.short)` for state-only and country-only results (such as
  `"Oregon"` or `"United States"`), unlike city-states (`"Singapore"`), which
  keep a non-empty `cityWithContext(.short)`. `SystemLocationProvider.place`
  uses `NSDataDetector` on the formatted address for `street`, `region`
  (state), `postalCode`, and fallback `city`/`country`, falls back to
  `cityWithContext(.short)` for state/province on city-only and borough-prefixed
  city results (for example `"Southwark, London"` against `"London, England"`),
  and validates coordinates with `CLLocationCoordinate2DIsValid`. Because
  MapKit's non-deprecated APIs do not expose `administrativeArea` separately,
  state-only queries (such as `"Oregon"`) and regions omitted from
  `cityWithContext(.short)` (such as `"Île-de-France"` for Paris) leave
  `region` unset, matching `GeoPlace`'s "every part only when known" contract.
- **Errors**: `MKError.placemarkNotFound` maps to `[]` (alongside
  `CLError.geocodeFoundNoResult` / `.geocodeFoundPartialResult` if bridged),
  while `MKError.loadingThrottled`, `MKError.serverFailure`, network errors,
  and other failures map to `DeviceCallError("failed", ...)`.
- **Linking and docs**: Importing `MapKit` auto-links cleanly across SwiftPM,
  macOS, and iOS Simulator targets with no `Package.swift` or
  `apple/project.yml` changes needed. Updated
  [packages/device/docs/protocol.md](../../packages/device/docs/protocol.md) to
  replace the `CLGeocoder` note with MapKit.
