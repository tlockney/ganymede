## 2026-12-07, API Reference tab remembers the page you browsed to (#1180)

Follow-up from the second review of #1179. `ReferenceTabState` (Mac) and `IPadReferenceTabState` kept `page`/`anchor` only from `retarget()`, which a sidebar pick calls. Browsing inside the reference (its outline, links, the page switcher) never wrote back, so detaching the tab, dragging or merging it into a window that has a reference tab, and quit and relaunch all brought back the last pick instead of what the tab showed.

### What changed

- `APIReferenceResources.location(of:)` is the inverse of `pageURL(page:anchor:)`: the `?page=` query and the `#anchor` fragment of a URL on the bundled `reference.html`, as an `APIReferenceResources.Location`. A missing or blank part is nil, the fragment and query are percent-decoded, and a URL that is not the bundled reference page (`isBundledReferencePage`) gives nil.
- `APIReferenceWebCoordinator` observes the web view's `url` with KVO (`NSKeyValueObservation`, invalidated in `teardown()`). WebKit updates `url` for `pushState`, `replaceState` and hash changes as well as full loads, which a navigation delegate callback would miss. Each change goes to `reportLocation(of:)`, which ignores anything `location(of:)` rejects.
- `onLocationChange: ((String?, String?) -> Void)?` is the hook (nil by default), passed through `APIReferenceView` and both representables. `WorkspaceTabHost` and `IPadTabHost` wire it to the new `recordLocation(page:anchor:)` on `ReferenceTabState` and `IPadReferenceTabState`. It sets `page` and `anchor` (only when they differ) and does not touch `requestToken`.

### Why the page is not reloaded

Recording a location changes the tab's state, so SwiftUI re-renders with `url = pageURL(newPage, newAnchor)` and the unchanged token. `load(_:token:in:)` reloads when `loadedURL` or the token differs, so `reportLocation(of:)` first sets `loadedURL` to `pageURL(page:anchor:)` of the reported page and anchor, built the same way the host builds it, and only then calls the hook. The re-render then finds nothing to do. A sidebar pick bumps the token, so it still navigates, including a pick of the page and anchor the tab now shows.

### Saving and moving

`restorableTabSet` (Mac and iPad) read `page`/`anchor` from the tab state, so they save the recorded location with no change. Moving a reference tab into a window that already has one retargets that tab from the incoming tab's state, so it lands on the browsed page and bumps the token. The existing rule stays: an incoming tab with no page and no anchor (one Help opened and nothing browsed) leaves the receiving tab alone. That also covers a tab browsed back to the reference's start page, which looks the same.

### Also

- `testActivePlaceResolvesPageEditorTerminalAndBackgroundServerSidebar`: the New Tab assertion goes through `resolveNewNotebookDestination`. Without the `activeReference?.sidebarRoot` fallback the machine case keeps its target but loses its `serverFolder` ("Notebooks"), and a local-subfolder reference gets the default root as target and folder; both are asserted.
- `docs/notes/2026-12-03-reference-tab-mac.md`: Help selects the tab or opens it at the first page and never retargets; `APIReferenceOpener` runs whenever the focused value is nil and routes to the front notebook window first; page rows are keyed on `page.id` and entries on `entry.id` within each page, with the `page.id#anchor` identity set explicitly on entry rows.
- `ReferenceNavigator`: the index comment no longer says "read once"; the `@State` is rebuilt when the sidebar switches tabs, so the index is read again each time. Caching it higher up is not part of this change.
- `docs/apps-mac.md` and `docs/apps-ipad-iphone.md` say what the tab restores, each with an Unreleased note.

### Tests

- `APIReferenceTests.testLocationOfAReferenceURLReadsPageAndAnchor`: start page, page only, page and anchor, anchor only, percent-encoded values, empty parts, builder round trip, and non-reference URLs ignored.
- `testCoordinatorReportsALocationWithoutReloadingForTheRerender`: the hook gets the location, the re-render with the same token does not load, a new token does, and a non-reference URL is not reported.
- `testCoordinatorReportsThePagesOwnNavigationAndDoesNotReloadIt` (macOS, real `WKWebView`): `history.pushState` and a hash change reach the hook, the document survives the re-render, and `teardown()` stops reports.
- `WorkspaceTabStoreTests` and `IPadTabStoreTests`: `recordLocation` changes `page`/`anchor` and not `requestToken`, and a later pick still bumps it; save and restore carry the recorded location, not the last pick.
- `TabParityTests.testTransferringABrowsedReferenceTabCarriesItsCurrentLocation`: the receiving tab takes the browsed page and anchor.

### Pre-push review fixes

- Re-render reloads (high): `onLocationChange` is optional on the coordinator, the representables and `APIReferenceView`. Views that pass none (the Mac dedicated window, iPhone screens, the iOS secondary-scene screen) report nothing and leave `loadedURL` as the requested URL, so a re-render after browsing no longer reloads the start page. Only an owner that records locations lets `reportLocation` move `loadedURL`. Test: `testCoordinatorWithoutAHookDoesNotReloadAfterBrowsing`; the with-hook test stays.
- New Tab test: asserts `serverFolder` and adds a local-subfolder reference case, and its comment is now true.
- Wiring: `testReferenceExampleWiringReachesTheCoordinator` also checks both hosts' `onLocationChange: { tab.recordLocation(` closures, the pass-through in `APIReferenceView`, and four `coordinator.onLocationChange = onLocationChange` assignments.
- iOS proof: tried making `loadStubPage` and the real-WebKit navigation test cross-platform, but on the iOS simulator a web view with no window never loaded the stub page (CI timed out), so both are macOS-only again and the iPad path is a by-hand line in #1206.
- `recordLocation` (both stores) comments why its `!=` guards exist (`reportLocation` can run inside `updateNSView`/`updateUIView`); the iPad doc says relaunch only.

### Not checked here

This was written on a machine with no Swift toolchain; the macOS and iOS CI jobs compile and run the Swift. Nothing was run in the apps.
