## 2026-11-29, browser device.ui dialogs (#568)

Implemented the Phase R browser fallback for all five `device.ui.*` dialogs
(`ui.alert`, `ui.confirm`, `ui.prompt`, `ui.actionSheet`, `ui.pickDate`) so a
remote kernel driven from `ganymede-ui` in a browser can prompt the user without
falling back to `window.alert`, `window.confirm`, or `window.prompt`.

- **`@tlockney/ganymede-device/browser`**
  ([`packages/device/src/browser.ts`](../../packages/device/src/browser.ts),
  [`packages/device/src/mod.ts`](../../packages/device/src/mod.ts)): added an
  optional `dialog?: DialogHandler` option (and exported `DialogRequest`,
  `DialogResult`, and `DialogHandler` types) to `browserForward()`. When
  `dialog` is provided, `browserCapabilities()` includes all five `ui.*`
  methods without requiring `click`; existing callers that omit `dialog` (or
  call `browserCapabilities(env)` / `browserCapabilities(env, false)`) still
  omit `ui.*` for backward compatibility. Parameter validation runs before
  entering the shared prompt/dialog queue and matches Swift's `Dialogs.swift`
  wire contract, including strict ISO 8601 date parsing/formatting for
  `ui.pickDate`. Cancelling a call via `{ id, cancel: true }` aborts its
  `AbortSignal` and answers `cancelled` even if a handler resolves or never
  settles, without unblocking out-of-order waiters or leaking unhandled
  rejections.
- **Accessible modal UI**
  ([`src/components/DeviceDialog.tsx`](../../src/components/DeviceDialog.tsx),
  [`src/lib/device-remote.ts`](../../src/lib/device-remote.ts),
  [`src/components/NotebookPane.tsx`](../../src/components/NotebookPane.tsx),
  [`src/styles/app.css`](../../src/styles/app.css)): added `promptDialog()` and
  `DeviceDialog` using `.sheet-backdrop`/`.sheet`, `role="dialog"`,
  `aria-modal="true"`, `useModalFocus`, Escape-to-cancel with capture-phase
  isolation, `type="password"` for `secure: true`, safe Cancel-first focus and
  WCAG AA destructive button styling for destructive confirmations and
  destructive-first action sheets (guarded in
  [`src/styles/contrast.test.ts`](../../src/styles/contrast.test.ts)), arrow-key
  navigation for action sheets, asker attribution naming the notebook and
  kernel, and local-time `<input type="date"|"time"|"datetime-local">` handling
  with `min`/`max` bounds (same-day scoped in `time` mode) and initial clamping.
  `NotebookPane` disposes its `attachDevice` handle immediately on unmount or
  notebook switch so open dialogs close even while an async save is in flight.
- **Support matrix and docs**: marked `ui.*` as `browser: "yes"` in
  [`packages/device/src/support.ts`](../../packages/device/src/support.ts),
  rebuilt `packages/device/dist/`, regenerated
  [`packages/device/docs/reference.md`](../../packages/device/docs/reference.md)
  and [`docs/device.md`](../device.md) (with an `**Unreleased.**` note), and
  updated [`packages/device/README.md`](../../packages/device/README.md),
  [`packages/device/docs/protocol.md`](../../packages/device/docs/protocol.md),
  and [`packages/device/docs/plan.md`](../../packages/device/docs/plan.md).
