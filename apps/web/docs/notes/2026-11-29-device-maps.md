## 2026-11-29, device.maps search, directions and travel time (#1014)

Added the `device.maps` namespace (Device API Phase 5.3, #1014, Refs #575) for
on-device and headless notebooks on Mac, iPad, and iPhone, backed by Apple
MapKit (`MKLocalSearch`, `MKDirections`, `MKDirections.calculateETA`):

- **TypeScript API (`packages/device/src/device.ts`, `support.ts`, `mod.ts`)**:
  Added `device.maps.search(query, options?)`,
  `device.maps.directions(from, to, options?)`, and
  `device.maps.travelTime(from, to, options?)` along with `MapCoordinate`,
  `MapTransport`, `MapSearchOptions`, `MapPlace`, `MapDirectionsOptions`,
  `MapRouteStep`, `MapRoute`, `MapTravelTimeOptions`, `MapTravelTime`, and
  `Maps`, plus TSDoc and generated `packages/device/docs/reference.md`,
  `packages/device/docs/protocol.md`, and `docs/device.md`. Marked on-device and
  headless (`remote: "no"`, `browser: "no"`) with no system permission or ledger
  prompt because MapKit queries are stateless and never read the device's own
  location unless coordinates are passed explicitly.
- **Swift `DeviceBridge` (`packages/device/swift/Sources/DeviceBridge/Maps.swift`)**:
  Implemented `MapsProvider`, `SystemMapsProvider`, and `DeviceBridge.addMaps()`
  using non-deprecated macOS/iOS 26 MapKit APIs (`MKMapItem(location:address:)`,
  `MKMapItem.location`, `MKMapItem.address?.fullAddress` / `shortAddress`,
  `MKMapItem.pointOfInterestCategory?.rawValue`, `phoneNumber`, `url`). Tracked
  in-flight requests with monotonic `UInt64` flight tokens and per-flight
  `settled` flags instead of `ObjectIdentifier`, ensuring idempotent
  cancellation (including after `SystemMapsProvider` deallocation), ABA safety,
  and single delivery. Verified `searchResult` checks errors before empty
  item arrays so `items: []` paired with throttling/server/network errors fails
  cleanly instead of returning `[]`.
- **App wiring (`apple/Sources/Ganymede/KernelHost.swift`, `apple/Sources/Share/ShareBridge.swift`)**:
  Registered `bridge.addMaps()` in `KernelHost.systemBridge` (covering Mac,
  iPad, iPhone kernels and Shortcuts headless runs) and `ShareBridge.make`
  (used by `ShareModel.bridge` in the Share extension), keeping `deviceRemote`
  strictly excluded.
- **Tests**: Added `packages/device/test/maps.test.ts`,
  `packages/device/swift/Tests/DeviceBridgeTests/MapsTests.swift`,
  `KernelHostTests.testSystemBridgeExposesMapsAndRemoteExcludesIt`, and
  `ShareNotebooksTests.testShareBridgeExposesMapsForHeadlessRuns`.
