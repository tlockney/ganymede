## 2026-11-28, Pending write observer callbacks (#949)

Closed the rename-to-restamp stamp race on kept answers (`URLRunPermissions`,
`PermissionLedger`, and `FolderGrants`) by switching the Apple app from
`ganymede_server_set_write_observer` to `ganymede_server_set_write_callbacks`
from `tlockney/ganymede#942`.

- **Pinned `GANYMEDE_REF` to `196a6bfa21d23add3227684913afe695233f9e92`** in
  `../../.github/workflows/ci.yml` so macOS and iOS CI build the XCFramework
  with `GanymedeWriteCallbacks` and `ganymede_server_set_write_callbacks`.
- **`ServerHost.setWriteCallbacks`**: replaced `setWriteObserver` in
  `../../apple/Sources/Ganymede/ServerHost.swift` with
  `setWriteCallbacks(pending:wrote:cancelled:)`, passing `nil` directly when
  all three closures are omitted (so no context is leaked) and retaining the
  callback box via `Unmanaged` until `release` (or releasing immediately when
  the server has already stopped).
- **Pending write tracking in `ServerWriteLog` and `FileStamp.verdict`**:
  added `begin(path:before:after:)`, `cancel(path:before:after:)`, and an
  atomic single-lock `explain(path:from:to:)` (`.completed`, `.pending`,
  `.unexplained`) to
  `../../packages/device/swift/Sources/DeviceBridge/ServerWriteLog.swift`.
  Pending entries are stored separately from completed transitions so LRU
  eviction of completed paths cannot drop an in-flight write.
  `FileStamp.verdict` returns `.keep` for `.pending` (including in-place
  chunk appends with `after == nil` and unstamped answers) so kept answers
  hold through the rename window without moving before `wrote`, and
  `allowUnlessChanged` / `unlessChangedSince` preserve `seen` during a
  pending write rather than freezing a mid-write or uncommitted stamp.
- **`KeptAnswers.watch(_:)`**: wired `pending` -> `log.begin`, `wrote` ->
  `log.record` + main-actor `serverWrote`, and `cancelled` -> `log.cancel`
  in `../../apple/Sources/Ganymede/AppURL.swift`.
- **Tests**: added unit tests in `ServerWriteLogTests`, `FileStampTests`,
  `LedgerTests`, `FolderStampTests`, `AppURLTests`, and `ServerHostTests`
  covering checks between `pending` and `wrote`, in-progress chunk appends
  (`after == nil`), `cancelled` rollbacks, concurrent pending writes,
  callback context release, and concurrent `FileStamp.verdict` polling
  against live server saves.
