## 2026-12-20, UI tests keep their WebKit data in a store of their own (#1499)

**Cause.** Each fresh `-UITesting` launch clears the test's defaults, so the
embedded server starts on a new port, which is a new origin to WebKit. The
service worker precaches the app again for it. The page used the default
persistent `WKWebsiteDataStore`, shared with the installed app, so the Mac
that runs the UI tests collected 600+ `127.0.0.1` origin folders (~9 GB) in
`~/Library/WebKit/com.ganymede-server.Ganymede/WebsiteData/Default`.

**Design.** Under `-UITesting` only, `UITestHarness.pageDataStore()` and
`UITestHarness.kernelDataStore()` return `WKWebsiteDataStore(forIdentifier:)`,
each made once per launch. Every page shares the page store, so they share the
server's login cookie and storage as they do through `.default()`. The kernel
page gets a second store, never the page store, so it still has no login
cookie (#557); the installed app's kernel store (`AppKernels.kernelStore`) is
the same cache problem, as the kernel page's subresources are cached under each
launch's new port. Outside `-UITesting` (and in release builds)
`pageDataStore()` returns `.default()` and `kernelDataStore()` returns
`WKWebsiteDataStore(forIdentifier: AppKernels.kernelStore)`, as before.

- Both identifiers are decided in one place, `launchStoreIdentifiers`, the
  first time either store is asked for, and kept in the test's isolated
  defaults (`uitest.pageDataStore`, `uitest.kernelDataStore`). A fresh launch
  makes two new ones; `--uitest-keep-state` reuses each saved one (or makes one
  if none is saved), so the pages keep local storage, cookies and the service
  worker across the relaunch.
- Identifiers are random UUIDs whose first 4 bytes are `474E5955` ("GNYU"), so
  they differ from `AppKernels.kernelStore` and anything else the app adds.
- Once per launch, right after both are decided, every marked store other than
  the two current ones is removed (`removeStaleStores`:
  `fetchAllDataStoreIdentifiers`, `remove(forIdentifier:)`; errors skipped, the
  next launch tries again). It runs on keep-state launches too: both current
  stores are kept, and a launch after a crashed run still cleans up. Unmarked
  stores are never removed. WebKit only checks the stores in the calling
  process, so two `-UITesting` runs at once on one Mac can remove each other's
  store; UI Tests runs one at a time.

**Web views.** Changed: `WebViewCoordinator.makeWebView` (macOS and iOS) and
`ShortcutsPane.makeView`, which load the app's own server, `AppKernels`
(the kernel page), and `APIReference.makeWebView` (its own `apiref` scheme,
not the server, but the page keeps `localStorage`, which would otherwise land
in the installed app's store). Left: `HubSignInView` (already
`.nonPersistent()`), the QuickLook preview (a separate extension). No popup web view is
made: `WebViewCoordinator.webView(_:createWebViewWith:…)` returns nil and
loads the target in place.

**Not done.** The issue's optional idea of removing old `127.0.0.1` port data
in normal use (the installed app's own stores) is not done here: #1523.

**Checks.** No Swift toolchain in the container, so the Swift was read, not
built. The unit tests cover the identifier decisions for both stores (fresh,
keep-state, a missing one), what is saved under which key, that the cleanup is
called with both ids, which stores it removes (stale marked ones only, never
either current one, `AppKernels.kernelStore` or an unmarked one), and a source
scan of the four sites. `run-uitests.sh` checks two things after the macOS
XCUITests, and prints both counts: the `127.0.0.1` origins in the app's default
`WebsiteData/Default` must not grow, and at most 4 test data stores (directories
named `474E5955-*` in `WebsiteDataStore`) may remain, the last two launches' page
and kernel stores. The test runner's sandbox can't read those folders, the
script can.
