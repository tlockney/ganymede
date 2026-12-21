## 2026-12-15, Mute a remote host's device calls for the session (#1222)

Follow-up from Phase R (#568): the device plan promised that the person
"can mute a host for the session", and `answerDevice`'s `accept()` was
there for it, but nothing passed one. A cell on a server kernel that
loops on `device.ui.alert` could only be stopped by closing the notebook.

### What a host is

The server the kernel runs on, as the per-machine setting (#877) already
keys it. In the app that is the window's place: `Place.deviceMuteKey`,
`thisDevice` or `machine:<id>` (a this-Mac window shares its machine's
key). In a browser it is the server's base URL, resolved against the
page (`deviceHost` in `src/lib/device-mute.ts`), named by its host and
port. Two notebooks, or two kernels, on one server are muted together.

### Where the state lives

One list per runtime, never saved:

- **The app**: `RemoteMutes` in DeviceBridge, one for the app
  (`KernelHost.mutes`), set as every window's bridge's `mutes`. The app's
  remote dialogs are Swift's (`DialogQueue` and `SystemDialogPresenter`),
  so the mute button, the cancelling of the other windows' dialogs and
  the refusal all happen there: `respondRemote` answers a muted host's
  messages `unavailable`, `hello` included, so the page's `answerDevice`
  never opens a link for it, and calls on a link already open fail too.
  The page's TypeScript needs to know nothing, and there is no new bridge
  message. The toolbar's Unmute and Settings › Device are SwiftUI reading
  the same `@Observable` list, so the alternative (TS state per page plus
  a bridge message for Swift's UI) would have kept two lists in step
  across windows for no gain.
- **A browser**: `DeviceMutes` in `src/lib/device-mute.ts`, one per page.
  `attachDevice` takes the notebook's `host`, passes `answerDevice` an
  `accept()` that is false while it is muted, and on a mute calls the
  answerer's new `rejectPending`. Reloading the page clears it, as the
  issue asks.

### ganymede-device changes

- `accept()` is asked on each call as well as each announce: a call on a
  link already open fails `unavailable` at once, without reaching the
  host, and the link stays open, so unmuting answers again without the
  kernel re-announcing. Before, `accept()` only gated announces, and a
  muted host's open link kept getting dialogs.
- `DeviceAnswerer.rejectPending(code, message)` answers the calls
  waiting with that error and cancels each at the host (which closes a
  browser prompt or dialog through its abort signal). Public API: the
  page needs a way to fail the calls a mute catches mid-wait with
  `unavailable` rather than the `disconnected` a dropped link gives.
- Swift: `DialogResult.muted`; `DialogPresenter` gains
  `present(_:asker:mute:on:done:)` with a default that ignores `mute`, so
  existing presenters (tests, the ledger prompter) are unchanged;
  `RemoteOptions.host`; `DeviceBridge.mutes`. The Mac adds the button
  after an `NSAlert`'s own (a fourth button answers from the third's
  response up); iOS adds a default-style action, and a button under the
  date picker sheet. System pickers, the share sheet and the preview get
  none; a machine's are preceded by the consent confirm, which has it.

### Order of a mute in the queue

The dialog's call answers first, then the mute runs (which drops the
host's waiting dialogs here and closes its showing ones in other
windows), and only then does the queue show its next dialog, so the
host's next waiting dialog never flashes up.

### Tests

- ganymede-device: `rejectPending` answers and cancels on the host; a
  muted `accept()` refuses calls on an open link and turns away an
  announce; unmuted, both answer again.
- `src/lib/device-remote.test.ts`: the real `answerDevice` and
  `browserForward` behind `attachDevice`, two notebooks on one host and
  one on another: a mute from one dialog closes the other notebook's,
  fails both `unavailable`, leaves the other host's; the next call gets
  no dialog; a re-announce opens no link; unmute answers again.
- e2e (`device-remote.spec.ts`, Chromium): a cell calls `ui.alert`
  twice; Mute on the first; both fail `unavailable`, only one dialog
  ever showed, and after a page load a new notebook on the server is
  answered.
- XCTest: the DeviceBridge queue cases (mute from a dialog, across two
  bridges, the clipboard confirm and the consent, no offer without a
  list or host), and a `KernelHostTests` case through a real web view.
  Swift couldn't be built in the container that wrote this; CI's macOS
  jobs are the first build.

Fixes from the pre-push review:

- A window's attach and downgrade now take the app's names
  (`KernelHost.attach(to:place:settings:name:deviceName:)`), deriving
  both the asker and the mute host from the place, so
  `WindowWiringTests` covers what `WebView.swift` passes: a machine's,
  a downgraded and this device's window each mute their place's key and
  name.
- UI tests: `--uitest-mute-this-device <name>` (DEBUG, `-UITesting`
  only) starts with this Mac's server muted; `MacDeviceMuteUITests`
  unmutes it from the toolbar and from Settings › Device › Muted
  Servers. `MacRemoteAndIntegrationUITests` clicks the real alert's
  "Mute Lab Server for This Session" and the toolbar's Unmute.
- `AnswerOptions.mutedMessage`: a call turned away on a link already
  open says "reload the page to unmute" in a browser, as a waiting call
  a mute failed does. An e2e case mutes from a click-through prompt.
- iOS: no mute action on the folder consent flow's alert, whose own
  buttons lead to more of its alerts.
- Docs: in the app a mute reaches every window; in a browser, every
  notebook in that page. The Errors table's `unavailable` row is back
  as released, with an Unreleased note under it for muted servers.
