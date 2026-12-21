## 2026-12-01, authenticated App Group bridge for embedded-server kernels (#1093)

Added a same-team code-signature-verified Unix domain socket bridge
(`EmbeddedKernelBridge.swift`, `#if os(macOS)`) so the standalone
`GanymedeMenuBar.app` helper can monitor and control non-in-app OS kernels
hosted on `Ganymede.app`'s foreground embedded server (when the background
server is off or bypassed) without writing or transmitting the full embedded
session token (Phase 3 of #1089):

- **Shared `CodeSigningIdentity` & `sun_path`-safe socket path.** Extracted
  `CodeSigningIdentity` (deduplicated with `KernelProviderReservation`) and
  deterministic `EmbeddedKernelBridgePath.socketURL` inside the shared App
  Group container (`ganymede-app-bridge.sock`, compact `bridge.sock` when a
  longer macOS username would push past `sun_path`'s 103-byte limit, with a
  verified private runtime-dir fallback).
- **Atomic mode-`0600` socket & `LOCAL_PEERTOKEN` verification.**
  `EmbeddedKernelBridgeServer` stages the socket inside a private `0700` temp
  subdirectory, `chmod 0600`s it, and renames it atomically into place,
  unlinking it cleanly on embedded server stop/restart/quit. Every accepted
  peer is checked via `getpeereid` (same UID) + `LOCAL_PEERTOKEN`
  (`audit_token_t`) + `SecCodeCopyGuestWithAttributes` +
  `SecCodeCheckValidity` against `Ganymede.app`'s Team ID and
  `com.ganymede-server.Ganymede.MenuBar` before reading a single byte
  (disabled on unsigned/ad-hoc builds and under `-UITesting`).
- **Bounded JSON-lines protocol & menu bar integration.** Supports `list`
  (returning non-in-app OS kernels via `MenuBarKernelFilter`, stripping
  endpoints/tokens) and `action` (`interrupt`, `restart`, `shut_down`) routed
  internally inside `Ganymede.app`. `GanymedeMenuBar.app` displays **Ganymede
  App (Embedded)** under **Other Servers (N)** only when ≥ 1 non-in-app OS
  kernel is running (omitting **Stop Server** and **Open in Browser**).
