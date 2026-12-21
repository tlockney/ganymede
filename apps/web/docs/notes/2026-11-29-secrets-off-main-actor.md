## 2026-11-29, Off-main-actor secrets store (#574)

Moved `DeviceBridge`'s keychain-backed secrets I/O off the main actor so
`SecItem*` calls (including multi-call notebook renames) no longer block the
main thread.

- **Async `SecretStore` and background `KeychainSecretStore`.** Removed
  `@MainActor` from `SecretStore` and `KeychainSecretStore` in
  `packages/device/swift/Sources/DeviceBridge/Secrets.swift`, made `SecretStore`
  `Sendable` with `async throws` methods, and dispatched all `SecItem*` calls
  onto a shared serial background `DispatchQueue` (`ganymede.device.secrets`,
  `.userInitiated`). Added internal injectable `Operations` and a
  `DispatchSpecificKey` on `KeychainSecretStore` so tests verify both
  `!Thread.isMainThread` and execution/serialization on `defaultQueue`, query
  flags, and every `OSStatus` error path directly without a signed keychain
  entitlement.
- **Serialized `NotebookSecrets` and error propagation.** Made
  `NotebookSecrets`'s store-backed methods (`settle`, `all`, `names`, `value`,
  `save`, `delete`) `async throws` and serialized operations through a FIFO
  `SerialGate` shared per `pendingKey` (so separate `UserDefaults(suiteName:)`
  handles to the same App Group suite still share one gate and generation
  counter). `move` still records pending renames synchronously in `UserDefaults`
  before queuing its background settle; `settle` removes each move incrementally
  so renames appended mid-settle are never lost, and if `forgetPendingMoves()`
  bumps `generation` mid-apply, `settle` discards the pre-forget move and
  restarts from index 0 so any moves queued afterward still settle before the
  active caller touches the store. `all()` now propagates `SecretStoreLocked`
  and keychain errors rather than swallowing them with `try?`.
- **Bridge cancellation and notebook resolution.** `DeviceBridge.addSecrets`
  reserves a FIFO slot and returns a cancel action: cancelling a queued call
  removes it before it touches the store, cancelling an active call suppresses
  late replies and runs `settle` in an uncancelled task so a multi-secret
  rename finishes cleanly before skipping the cancelled operation, and queued
  calls re-read `ledger.notebook(for: owner)` both on start and after settling
  (looping to re-settle if a rename landed mid-settle, and failing `denied` if
  cleared or if the bridge was deallocated while waiting or settling).
