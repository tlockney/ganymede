## 2026-11-28, pass `gateway_name` to the embedded server (#851)

Follow-up to `#832`. `GANYMEDE_REF` in [ci.yml](../../.github/workflows/ci.yml)
is pinned to `80eb9aa1c83d7ac2500628aa5b3bd6ef6ebf5bf6` (past Ganymede v0.18.0,
which includes `tlockney/ganymede#969`), so the embedded server now accepts
`gateway_name` and reports remote kernel labels and reachability in
`/api/kernelspecs`.

- **macOS (`SharedConfig.launchConfig` + `AppModel.start()`)**: Added
  `gatewayName` beside `gatewayURL` and `gatewayToken` in
  [SharedConfig.swift](../../apple/Sources/Ganymede/SharedConfig.swift) and
  passed `kernelRemote?.title` from
  [AppModel.swift](../../apple/Sources/Ganymede/AppModel.swift). When a kernel
  remote is configured, its trimmed title is passed as `gateway_name`; when
  `gatewayURL` is set with an empty or nil `gatewayName`, any stale
  `gateway_name` from `ganymede.toml` is cleared; when no kernel remote is
  configured, `gateway_name` is omitted.
- **iOS/iPadOS (`Remote.gatewayServerConfig` + `AppModel.start()`)**: Added
  `Remote.gatewayServerConfig(for:token:)` in
  [Remote.swift](../../apple/Sources/Ganymede/Remote.swift) and used it in
  `AppModel.start()` so iOS and iPadOS also pass `gateway_name` = `remote.title`
  beside `gateway_url` and `gateway_token` when a kernel remote is configured,
  and omit all three when absent.
- **Tests**: Added unit tests in
  [RemoteStoreTests.swift](../../apple/Tests/GanymedeTests/RemoteStoreTests.swift)
  and
  [SharedConfigTests.swift](../../apple/Tests/GanymedeTests/SharedConfigTests.swift),
  and extended `ServerHostTests.testKernelServerConfigIsAccepted` in
  [ServerHostTests.swift](../../apple/Tests/GanymedeTests/ServerHostTests.swift)
  to verify `gateway_name` is accepted by the real embedded server and returned
  by `/api/kernelspecs`.
- **Docs**: Updated the two `**Unreleased.**` notes for `#832` in
  [docs/apps.md](../apps.md) to reflect Ganymede v0.18.0 and the updated
  `GANYMEDE_REF`.
