## 2026-11-30, update widget refresh and device.output docs (#1042)

Follow-up from Round 6 review of #1005 (#494):

- Updated [`packages/device/src/support.ts`](../../packages/device/src/support.ts),
  [`packages/device/src/device.ts`](../../packages/device/src/device.ts),
  [`packages/device/scripts/reference.ts`](../../packages/device/scripts/reference.ts),
  [`packages/device/src/host.ts`](../../packages/device/src/host.ts),
  [`packages/device/docs/protocol.md`](../../packages/device/docs/protocol.md),
  [`packages/device/docs/phase-4.md`](../../packages/device/docs/phase-4.md),
  and [`packages/device/swift/Sources/DeviceBridge/Widgets.swift`](../../packages/device/swift/Sources/DeviceBridge/Widgets.swift)
  so `device.widget` docs reflect opt-in headless background refresh inside the
  widget extension (`WidgetRefresher`, `reloadsTimelines: false`) instead of
  stating that a widget can't run a script itself.
- Reconciled `device.output` / `device.input` wording across
  [`packages/device/src/support.ts`](../../packages/device/src/support.ts),
  [`packages/device/src/device.ts`](../../packages/device/src/device.ts),
  [`packages/device/docs/protocol.md`](../../packages/device/docs/protocol.md),
  [`packages/device/swift/Sources/DeviceBridge/Engine.swift`](../../packages/device/swift/Sources/DeviceBridge/Engine.swift),
  and [`docs/device.md`](../device.md): `device.output` hands results back to
  the share sheet or Shortcuts, while widget background refreshes publish
  through `device.widget.update` (`ScriptRunner` still calls `attachRun` with
  an empty `RunInput()`, so `hello` lists `input`/`output`, `device.input` is
  `{ files: [] }`, and `WidgetRefresher` ignores `result.output`).
- Regenerated [`packages/device/docs/reference.md`](../../packages/device/docs/reference.md),
  rebuilt `@tlockney/ganymede-device`, regenerated the
  [`docs/device.md`](../device.md) method table, and added the standard
  `**Unreleased.**` note in [`docs/device.md`](../device.md) for opt-in
  background widget refresh.
