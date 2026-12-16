# Device API

TypeScript cells in the Mac, iPad and iPhone apps can use native
features of the device through a global named `device`. A cell calls a
method, and the app answers it from Swift:

```ts
await device?.clipboard.writeText('hello from a cell');
```

The API comes from the device package,
[`packages/device`](https://github.com/tlockney/ganymede-ui/tree/main/packages/device), which has
the TypeScript package, the app's Swift side, the
[`device` reference](https://ganymede-server.com/docs/cell-api/device), and the
[design and phases](https://github.com/tlockney/ganymede-ui/blob/main/packages/device/docs/plan.md).
Today it covers device details, the clipboard (text and images), haptics,
opening URLs, dialogs, share, Quick Look, file and photo pickers, saving
files and photos, sounds, notifications, location, maps, motion, contacts,
camera, reminders, calendar, Bluetooth LE, Vision (OCR and barcodes),
persistent folders, widgets, Shortcuts, shared named secrets, and host
events ([`device.on`](https://ganymede-server.com/docs/cell-api/device#device-on-event-handler-options)).

> [!IMPORTANT]
> **macOS and iOS only, for now.** Only Ganymede's Mac, iPad and iPhone
> apps answer `device`. There is no Windows, Linux or Android app. In
> any browser, the notebook page answers a few methods that need no
> permission with web APIs ([In a browser](#in-a-browser)); everything
> else needs one of the apps.

## Where `device` exists

The `device` global exists only in a kernel that the app runs itself:
cdp-kernel's TypeScript kernel, which the app runs in a hidden web view.
Other kernels in the app can ask for part of it. In practice that means:

- **iPad and iPhone.** With no kernel server set, it is the only kernel.
  With one set, it is listed beside the server's kernels as "TypeScript
  (cdp-kernel, in app)".
- **Mac.** Pick "TypeScript (cdp-kernel, in app)" in the kernel menu. The
  Mac's own kernelspecs run as processes, so they have no global `device`.
- **A server kernel, in the app.** A kernel the app's server runs, or a
  remote server's, gets the methods that need no permission, by asking
  for them; see [From a server kernel](#from-a-server-kernel).

- **A server kernel, in a browser.** The notebook page answers the same
  calls with the browser's own APIs, behind a click; see
  [In a browser](#in-a-browser). JupyterLab does too, with an
  extension; see [In JupyterLab](#in-jupyterlab).

Everywhere else, `device` is `undefined`, so check for it before using
it. [`device.has()`](https://ganymede-server.com/docs/cell-api/device#device-has-method) says whether this app answers a method:

```ts
if (device?.has('clipboard.readText')) {
  const text = await device.clipboard.readText();
}
```

For editor types, add this line once to a cell or a project file:

```ts
/// <reference types="@tlockney/ganymede-device/globals" />
```

## From a server kernel

A kernel that runs as a process, on the Mac or on a remote server, isn't
in the app, so it has no `device` global. A cell asks the notebook page
for one instead, over a Jupyter comm, and the app answers it for the
notebook window that ran the cell:

```ts
import { connectDevice } from 'https://raw.githubusercontent.com/tlockney/ganymede-ui/main/packages/device/src/comm.ts';
const device = await connectDevice(jupyter.comm);
await device.clipboard.writeText('from the server');
```

That import works in cdp-kernel on Deno; Node needs the published
package, which isn't out yet
([#567](https://github.com/tlockney/ganymede-ui/issues/567)).

- It needs cdp-kernel 0.8.0 or later, which reads comm messages while a
  cell runs.
- Only the methods marked "yes" under "Remote kernel" below: those that
  need no permission, where the person sees and confirms the action or
  nothing goes back to the kernel. Anything picked or read goes to the
  machine the kernel runs on.
- Clipboard reads are the exception, and it is the window that decides,
  not where the kernel runs: a kernel on a remote server, run from this
  device's own window, still reads the clipboard with no dialog (iPadOS
  can show its paste prompt). Connect only to servers you trust. Only a
  connected machine's window asks first
  ([below](#from-a-connected-machine)).
- In JupyterLab nothing answers unless the
  [JupyterLab extension](#in-jupyterlab) is installed: `connectDevice`
  gives a `device` whose calls fail `unavailable`. Another client on
  the same kernel never answers for the one that ran the cell.
- An interrupt doesn't end a call by itself; pass the cell's signal:
  [`device.ui.prompt('Name?', { signal: jupyter.signal })`](https://ganymede-server.com/docs/cell-api/device#device-ui-prompt-message-options).
- If the app goes away (the iPad suspends it, the window closes), calls
  in flight fail `disconnected`, and the next call asks again.

### From a connected machine

A notebook open in a connected machine's window ([the apps](apps-machines.md))
runs its kernels on that machine, and the window is still this app's, so
a cell there can ask for `device` as above. It is off by default: "Let
this machine's notebooks use this device", in that machine's editor
(Settings › Remotes, Edit), turns it on, and the change applies to the
machine's windows opened after it.

With it on, a cell there gets the same remote methods, answered by this
device over the comm above, and every dialog it raises says where the
cell runs: "A cell on m4mini asks to use this device.", above the cell's
own words. A picker, the share sheet, a saved file or a preview asks
first, since what it picks or writes goes to the other computer: "A
cell on m4mini asks to use this device. It wants to pick files.", with
Continue and Cancel, and the Mac's open and save panels keep the line
above their file list. A clipboard read asks every time — "m4mini asks
to read your clipboard.", with Allow and Don't Allow — because what it
reads goes to the other computer, whose notebook other people and
agents can write. Don't Allow fails the call `denied`.

A machine's notebooks never get this device's permission ledger or
Shortcuts: the ledger keeps notebooks by their absolute path on this
device, and a machine's paths aren't this device's.

### In a browser

In a browser, the notebook page answers `connectDevice` itself, with web
APIs, and only for the methods marked "yes" or "after a click" under
"Browser" below. A browser lets a page use the clipboard, open a tab,
share, pick or save a file only right after a click, so the page shows a
prompt above the notebook, such as "Copy to clipboard", and runs the call
when you click it. The prompt names the notebook and kernel asking, such
as "A cell in Io.ipynb (Python 3) asks to use this device.", and for a
clipboard copy or a share it shows the text (or the shared URL) on one
line, shortened to 80 characters. Dismiss turns it down: the call answers
as a cancel does in the app (`[]` for a picker, `false` for share and
export) or fails `cancelled`.

The `ui` dialogs (`alert`, `confirm`, `prompt`, `actionSheet`,
`pickDate`) show as modal dialogs over the notebook — never the browser's
`window.alert` or `window.prompt` — naming the asking notebook and kernel
and taking turns in the same one-at-a-time queue as click prompts. Escape
or Cancel dismisses a dialog (`false` for `confirm`, `null` for the rest)
and interrupting the cell closes it with `cancelled`.

### In JupyterLab

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

JupyterLab answers the same browser methods once the extension in
[`packages/jupyterlab-device`](https://github.com/tlockney/ganymede-ui/tree/main/packages/jupyterlab-device)
is installed (JupyterLab 4.6 or later). Calls that need a click show a
JupyterLab dialog with the call's button, such as "Copy to clipboard",
and Dismiss; the `ui` dialogs are JupyterLab dialogs too. Each names the
notebook that asks, and each comes down when the call is cancelled.

Each open notebook answers only a cell it ran, so another JupyterLab
tab on the same kernel doesn't answer for it. The link is the kernel's,
as in the app: once a notebook answers, later cells on that kernel use
it, whoever runs them. Consoles don't answer.

It isn't published yet. Build it from a checkout, with Node and no
Python, and copy it into Ganymede's `labextensions` folder, which
`ganymede info` prints and `ganymede serve` always searches:

```sh
npm ci                                   # builds packages/device, which it bundles
cd packages/jupyterlab-device
npm ci && npm run build                  # writes labextension/
dir="$HOME/.local/share/ganymede/labextensions/@tlockney"   # on Linux
mkdir -p "$dir" && cp -R labextension "$dir/jupyterlab-ganymede-device"
```

For Jupyter Server, copy it to
`$(jupyter --data-dir)/labextensions/@tlockney/jupyterlab-ganymede-device`
instead. Reload JupyterLab, and the Extension Manager lists it; delete
the folder to remove it. Its
[README](https://github.com/tlockney/ganymede-ui/tree/main/packages/jupyterlab-device#readme)
has the details.

### Muting a server

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

A cell on a server kernel that keeps asking, such as one that calls
[`device.ui.alert`](https://ganymede-server.com/docs/cell-api/device#device-ui-alert-message-options)
in a loop, can be stopped without closing the notebook. Every dialog a
server kernel raises, and every click prompt in
a browser, has "Mute `<server>` for this session". It mutes the server the
kernel runs on, not just the notebook: every notebook of that server at
once. In the app that is every window; in a browser, every notebook in
that page (another tab or a reloaded page has its own, unmuted).

- The call whose dialog you muted from, and every other call of that
  server still waiting, fails `unavailable`; their dialogs and prompts
  close.
- Later calls from that server's kernels fail `unavailable` at once, with
  no dialog, and a kernel that connects again gets no answer, so its
  `connectDevice` gives a `device` whose calls fail `unavailable`.
  Other servers, and the app's own kernels, are answered as before.
- In the app, the notebook's toolbar shows Unmute while its server is
  muted (on the iPhone, in the More menu), and Settings › Device lists
  the muted servers, each with Unmute. Unmuted, the server's kernels are
  answered again from their next call. Quitting the app unmutes them all.
- In a browser, reloading the page unmutes. JupyterLab's dialogs (see
  above) have no mute.
- In the app, the mute button is on the app's own dialogs and on the
  confirm a connected machine's picker, share sheet, saved file or
  preview shows first. The system's pickers and share sheet themselves
  have none.

The app keys a server by the window's place: this device's own server,
or a connected machine. A browser keys it by the server's base URL.

## Methods

> [!NOTE]
> The table's "In the app" column says what the device package supports.
> `device.widget` works once Settings › Device › Notebook Widgets is on,
> and answers `unavailable` until then (see below); [`device.output`](https://ganymede-server.com/docs/cell-api/device#device-output-result-options) hands
> a result back only in a run with no window, such as Shortcuts' Run
> Script on Device or the share sheet.

<!-- device-table:start (generated: node scripts/device-table.mjs --write) -->

| Method                                                                                                                                                                          | Returns                                                    | In the app   | Permission    | Remote kernel | Browser       |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------- | ------------ | ------------- | ------------- | ------------- |
| [`device.info()`](https://ganymede-server.com/docs/cell-api/device#device-info-options)                                                                                         | platform, version, methods, and the device's current state | yes          | none          | yes           | yes           |
| [`device.clipboard.readText()`](https://ganymede-server.com/docs/cell-api/device#device-clipboard-readtext-options)                                                             | `string`, or `null`                                        | yes          | none          | yes           | after a click |
| [`device.clipboard.writeText(text)`](https://ganymede-server.com/docs/cell-api/device#device-clipboard-writetext-text-options)                                                  | nothing                                                    | yes          | none          | yes           | after a click |
| [`device.clipboard.readImage()`](https://ganymede-server.com/docs/cell-api/device#device-clipboard-readimage-options)                                                           | PNG bytes, or `null`                                       | yes          | none          | yes           | after a click |
| [`device.clipboard.writeImage(image)`](https://ganymede-server.com/docs/cell-api/device#device-clipboard-writeimage-image-options)                                              | nothing                                                    | yes          | none          | yes           | after a click |
| [`device.haptics.impact(style)`](https://ganymede-server.com/docs/cell-api/device#device-haptics-impact-style-options)                                                          | nothing                                                    | iPhone       | none          | yes           | no            |
| [`device.haptics.notification(type)`](https://ganymede-server.com/docs/cell-api/device#device-haptics-notification-type-options)                                                | nothing                                                    | iPhone       | none          | yes           | no            |
| [`device.haptics.selection()`](https://ganymede-server.com/docs/cell-api/device#device-haptics-selection-options)                                                               | nothing                                                    | iPhone       | none          | yes           | no            |
| [`device.openURL(url, { inApp })`](https://ganymede-server.com/docs/cell-api/device#device-openurl-url-options)                                                                 | nothing                                                    | yes          | none          | yes           | after a click |
| [`device.ui.alert(message, { title })`](https://ganymede-server.com/docs/cell-api/device#device-ui-alert-message-options)                                                       | nothing, once closed                                       | yes          | none          | yes           | yes           |
| [`device.ui.confirm(message, { title, destructive, okLabel })`](https://ganymede-server.com/docs/cell-api/device#device-ui-confirm-message-options)                             | `boolean`                                                  | yes          | none          | yes           | yes           |
| [`device.ui.prompt(message, { title, placeholder, defaultValue, secure })`](https://ganymede-server.com/docs/cell-api/device#device-ui-prompt-message-options)                  | `string`, or `null`                                        | yes          | none          | yes           | yes           |
| [`device.ui.actionSheet(title, options, { message, cancel, destructive })`](https://ganymede-server.com/docs/cell-api/device#device-ui-actionsheet-title-options-sheetoptions)  | the option's index, or `null`                              | yes          | none          | yes           | yes           |
| [`device.ui.pickDate({ mode, title, value, min, max })`](https://ganymede-server.com/docs/cell-api/device#device-ui-pickdate-options)                                           | `Date`, or `null`                                          | yes          | none          | yes           | yes           |
| [`device.share({ text, url, files })`](https://ganymede-server.com/docs/cell-api/device#device-share-options)                                                                   | `true` when sent, `false` when dismissed                   | yes          | none          | yes           | after a click |
| [`device.preview(files)`](https://ganymede-server.com/docs/cell-api/device#device-preview-files-options)                                                                        | nothing, once closed                                       | yes          | none          | yes           | no            |
| [`device.files.pick({ types, multiple })`](https://ganymede-server.com/docs/cell-api/device#device-files-pick-options)                                                          | `File[]`, `[]` when cancelled                              | yes          | none          | yes           | after a click |
| [`device.files.export(data, { name })`](https://ganymede-server.com/docs/cell-api/device#device-files-export-data-options)                                                      | `true` when saved, `false` when cancelled                  | yes          | none          | yes           | after a click |
| [`device.sound.play(data, { volume })`](https://ganymede-server.com/docs/cell-api/device#device-sound-play-data-options)                                                        | nothing, once it starts                                    | yes          | none          | yes           | after a click |
| [`device.sound.player(data)`](https://ganymede-server.com/docs/cell-api/device#device-sound-player-data-options)                                                                | a `SoundPlayer`                                            | yes          | none          | no            | no            |
| [`device.photos.pick({ limit })`](https://ganymede-server.com/docs/cell-api/device#device-photos-pick-options)                                                                  | `File[]`, `[]` when cancelled                              | yes          | none          | yes           | after a click |
| [`device.photos.save(image)`](https://ganymede-server.com/docs/cell-api/device#device-photos-save-image-options)                                                                | nothing                                                    | yes          | photos        | no            | no            |
| [`device.notifications.schedule(body, { delay, title })`](https://ganymede-server.com/docs/cell-api/device#device-notifications-schedule-body-options)                          | the notification's id                                      | yes          | notifications | no            | no            |
| [`device.notifications.pending()`](https://ganymede-server.com/docs/cell-api/device#device-notifications-pending-options)                                                       | this notebook's `PendingNotification[]`                    | yes          | none          | no            | no            |
| [`device.notifications.cancel(id)`](https://ganymede-server.com/docs/cell-api/device#device-notifications-cancel-id-options)                                                    | nothing                                                    | yes          | none          | no            | no            |
| [`device.notifications.cancelAll()`](https://ganymede-server.com/docs/cell-api/device#device-notifications-cancelall-options)                                                   | nothing                                                    | yes          | none          | no            | no            |
| [`device.location.current({ accuracy })`](https://ganymede-server.com/docs/cell-api/device#device-location-current-options)                                                     | a `LocationFix`                                            | yes          | location      | no            | no            |
| [`device.location.watch({ accuracy })`](https://ganymede-server.com/docs/cell-api/device#device-location-watch-options)                                                         | a stream of `LocationFix`                                  | yes          | location      | no            | no            |
| [`device.location.geocode(address)`](https://ganymede-server.com/docs/cell-api/device#device-location-geocode-address-options)                                                  | `Place[]`                                                  | yes          | none          | no            | no            |
| [`device.location.reverseGeocode({ latitude, longitude })`](https://ganymede-server.com/docs/cell-api/device#device-location-reversegeocode-position-options)                   | `Place[]`                                                  | yes          | none          | no            | no            |
| [`device.maps.search(query, { near, limit })`](https://ganymede-server.com/docs/cell-api/device#device-maps-search-query-options)                                               | `MapPlace[]`                                               | yes          | none          | no            | no            |
| [`device.maps.directions(from, to, { transport, alternatives })`](https://ganymede-server.com/docs/cell-api/device#device-maps-directions-from-to-options)                      | `MapRoute[]`                                               | yes          | none          | no            | no            |
| [`device.maps.travelTime(from, to, { transport })`](https://ganymede-server.com/docs/cell-api/device#device-maps-traveltime-from-to-options)                                    | a `MapTravelTime`                                          | yes          | none          | no            | no            |
| [`device.motion.watch({ interval })`](https://ganymede-server.com/docs/cell-api/device#device-motion-watch-options)                                                             | a stream of `MotionSample`                                 | iPad, iPhone | motion        | no            | no            |
| [`device.motion.latest()`](https://ganymede-server.com/docs/cell-api/device#device-motion-latest-options)                                                                       | the newest `MotionSample`                                  | iPad, iPhone | motion        | no            | no            |
| [`device.contacts.search(query)`](https://ganymede-server.com/docs/cell-api/device#device-contacts-search-query-options)                                                        | `Contact[]`                                                | yes          | contacts      | no            | no            |
| [`device.contacts.get(id)`](https://ganymede-server.com/docs/cell-api/device#device-contacts-get-id-options)                                                                    | a `Contact`, or `null`                                     | yes          | contacts      | no            | no            |
| [`device.contacts.all()`](https://ganymede-server.com/docs/cell-api/device#device-contacts-all-options)                                                                         | `Contact[]`                                                | yes          | contacts      | no            | no            |
| [`device.contacts.add(contact)`](https://ganymede-server.com/docs/cell-api/device#device-contacts-add-contact-options)                                                          | the new contact's id                                       | yes          | contacts      | no            | no            |
| [`device.contacts.delete(id)`](https://ganymede-server.com/docs/cell-api/device#device-contacts-delete-id-options)                                                              | `true`, or `false` when there was none                     | yes          | contacts      | no            | no            |
| [`device.camera.capture()`](https://ganymede-server.com/docs/cell-api/device#device-camera-capture-options)                                                                     | JPEG bytes, or `null` when cancelled                       | iPad, iPhone | camera        | no            | no            |
| [`device.reminders.calendars()`](https://ganymede-server.com/docs/cell-api/device#device-reminders-calendars-options)                                                           | `ReminderCalendar[]`                                       | yes          | reminders     | no            | no            |
| [`device.reminders.list({ calendar, completed })`](https://ganymede-server.com/docs/cell-api/device#device-reminders-list-options)                                              | `Reminder[]`                                               | yes          | reminders     | no            | no            |
| [`device.reminders.add(reminder)`](https://ganymede-server.com/docs/cell-api/device#device-reminders-add-reminder-options)                                                      | the new reminder's id                                      | yes          | reminders     | no            | no            |
| [`device.reminders.complete(id)`](https://ganymede-server.com/docs/cell-api/device#device-reminders-complete-id-options)                                                        | `true`, or `false` when there was none                     | yes          | reminders     | no            | no            |
| [`device.reminders.uncomplete(id)`](https://ganymede-server.com/docs/cell-api/device#device-reminders-uncomplete-id-options)                                                    | `true`, or `false` when there was none                     | yes          | reminders     | no            | no            |
| [`device.reminders.delete(id)`](https://ganymede-server.com/docs/cell-api/device#device-reminders-delete-id-options)                                                            | `true`, or `false` when there was none                     | yes          | reminders     | no            | no            |
| [`device.calendar.calendars()`](https://ganymede-server.com/docs/cell-api/device#device-calendar-calendars-options)                                                             | `EventCalendar[]`                                          | yes          | calendar      | no            | no            |
| [`device.calendar.events({ start, end, calendar, limit })`](https://ganymede-server.com/docs/cell-api/device#device-calendar-events-options)                                    | `CalendarEvent[]`                                          | yes          | calendar      | no            | no            |
| [`device.calendar.add(event)`](https://ganymede-server.com/docs/cell-api/device#device-calendar-add-event-options)                                                              | the new `CalendarEvent`                                    | yes          | calendar      | no            | no            |
| [`device.calendar.update(id, patch)`](https://ganymede-server.com/docs/cell-api/device#device-calendar-update-id-patch-options)                                                 | the updated `CalendarEvent`                                | yes          | calendar      | no            | no            |
| [`device.calendar.delete(id)`](https://ganymede-server.com/docs/cell-api/device#device-calendar-delete-id-options)                                                              | `true`, or `false` when there was none                     | yes          | calendar      | no            | no            |
| [`device.bluetooth.scan({ services, allowDuplicates })`](https://ganymede-server.com/docs/cell-api/device#device-bluetooth-scan-options)                                        | a stream of `Advertisement`s                               | yes          | bluetooth     | no            | no            |
| [`device.bluetooth.known(ids)`](https://ganymede-server.com/docs/cell-api/device#device-bluetooth-known-ids-options)                                                            | `KnownPeripheral[]`                                        | yes          | bluetooth     | no            | no            |
| [`device.bluetooth.connect(id, { timeout })`](https://ganymede-server.com/docs/cell-api/device#device-bluetooth-connect-id-options)                                             | a `Peripheral`                                             | yes          | bluetooth     | no            | no            |
| [`device.folders.pick({ write })`](https://ganymede-server.com/docs/cell-api/device#device-folders-pick-options)                                                                | a `Folder`, or `null` when cancelled                       | yes          | none          | no            | no            |
| [`device.folders.list()`](https://ganymede-server.com/docs/cell-api/device#device-folders-list-options)                                                                         | `Folder[]`                                                 | yes          | none          | no            | no            |
| [`device.output({ text, url, files })`](https://ganymede-server.com/docs/cell-api/device#device-output-result-options)                                                          | nothing                                                    | no           | none          | no            | no            |
| [`device.widget.update(kind, content)`](https://ganymede-server.com/docs/cell-api/device#device-widget-update-kind-content-options)                                             | nothing                                                    | yes          | none          | no            | no            |
| [`device.shortcuts.run(name, { input })`](https://ganymede-server.com/docs/cell-api/device#device-shortcuts-run-name-options)                                                   | the Shortcut's text output, or `null`                      | yes          | shortcuts     | no            | no            |
| [`device.secrets.get(name)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-get-name-options)                                                                  | the value, or `null`                                       | yes          | secrets       | no            | no            |
| [`device.secrets.set(name, value)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-set-name-value-options)                                                     | nothing                                                    | yes          | secrets       | no            | no            |
| [`device.secrets.delete(name)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-delete-name-options)                                                            | `true`, or `false` when there was none                     | yes          | secrets       | no            | no            |
| [`device.secrets.list()`](https://ganymede-server.com/docs/cell-api/device#device-secrets-list-options)                                                                         | `string[]`, names only                                     | yes          | secrets       | no            | no            |
| [`device.vision.recognizeText(image, { languages, accurate, languageCorrection })`](https://ganymede-server.com/docs/cell-api/device#device-vision-recognizetext-image-options) | a `VisionTextResult`                                       | yes          | none          | no            | no            |
| [`device.vision.barcodes(image, { symbologies })`](https://ganymede-server.com/docs/cell-api/device#device-vision-barcodes-image-options)                                       | `VisionBarcode[]`                                          | yes          | none          | no            | no            |
| [`device.on(event, handler)`](https://ganymede-server.com/docs/cell-api/device#device-on-event-handler-options)                                                                 | a function that removes the handler                        | yes          | none          | no            | no            |

- `device.info()`: A browser has no model or battery.
- `device.clipboard.readText()`: iPadOS shows its paste prompt; a browser needs a click for the Clipboard API.
- `device.clipboard.writeText(text)`: A browser needs a click for the Clipboard API.
- `device.clipboard.readImage()`: PNG. iPadOS shows its paste prompt; a browser needs a click for the Clipboard API.
- `device.clipboard.writeImage(image)`: A browser needs a click for the Clipboard API, and takes PNG only.
- `device.haptics.impact(style)`: iPhone only: iPads and Macs have no Taptic Engine. A browser has no haptics API Safari supports.
- `device.haptics.notification(type)`: iPhone only: iPads and Macs have no Taptic Engine.
- `device.haptics.selection()`: iPhone only: iPads and Macs have no Taptic Engine.
- `device.openURL(url, { inApp })`: http, https and mailto only. `inApp` works on iPhone and iPad, not the Mac; a browser opens a tab after a click, and ignores `inApp`.
- `device.ui.alert(message, { title })`: A sheet on the Mac, an alert on iPhone and iPad; a browser shows a modal dialog over the notebook.
- `device.share({ text, url, files })`: The share sheet; `NSSharingServicePicker` on the Mac. A browser uses the Web Share API, after a click, and shares files only where it can.
- `device.preview(files)`: Quick Look, which picks the viewer from each file name's extension. A browser has no Quick Look.
- `device.files.pick({ types, multiple })`: The open panel on the Mac, the document picker on iPad and iPhone. Files are copied in; no access to where they came from is kept. A browser can't filter by a type identifier such as `public.json`, so with one it allows any file.
- `device.files.export(data, { name })`: The save panel on the Mac, the document picker on iPad and iPhone. A browser downloads it after a click, and answers `true` then, since it can't tell whether it was saved.
- `device.sound.play(data, { volume })`: A browser asks for a click only until the page has had one.
- `device.sound.player(data)`: Play, pause, stop, seek and volume; close it, or hold it with `await using`. Remote kernels and browsers: a handle wouldn't survive a disconnect.
- `device.photos.pick({ limit })`: The system photo picker, which needs no photo library permission. A browser shows a file picker for images, and keeps the first `limit` picked.
- `device.photos.save(image)`: Add-only access: the app may add photos, never read the library.
- `device.notifications.schedule(body, { delay, title })`: After `delay` seconds, even when the notebook is closed. iOS and iPadOS keep at most 64 per app.
- `device.notifications.pending()`: Only the calling notebook's.
- `device.notifications.cancel(id)`: Only the calling notebook's.
- `device.notifications.cancelAll()`: Only the calling notebook's.
- `device.location.current({ accuracy })`: While the app is in use only. With precise location off, within a few kilometres.
- `device.location.watch({ accuracy })`: Until the loop ends or the cell is interrupted; keeps the newest 16.
- `device.location.geocode(address)`: Needs the network, not the location permission.
- `device.location.reverseGeocode({ latitude, longitude })`: Needs the network, not the location permission.
- `device.maps.search(query, { near, limit })`: MapKit local search. Needs the network, not location permission; never reads the device's location unless coordinates are passed.
- `device.maps.directions(from, to, { transport, alternatives })`: MapKit route calculation. Needs the network, not location permission; transit is generally supported only by `travelTime()`.
- `device.maps.travelTime(from, to, { transport })`: MapKit ETA calculation. Needs the network, not location permission.
- `device.motion.watch({ interval })`: Attitude, rotation rate, gravity and acceleration every `interval` seconds (0.01 to 1); keeps the newest 64. A Mac has no motion sensors.
- `device.motion.latest()`: Starts the sensors and keeps them running while calls keep coming; they stop about 10 seconds after the last.
- `device.contacts.search(query)`: By name, or by email or phone number when the query is one. With limited access, only the contacts shared with the app.
- `device.contacts.add(contact)`: To the default account; groups and accounts aren't wrapped.
- `device.camera.capture()`: The system camera screen. A Mac has none in the app; a browser would need its own camera view.
- `device.reminders.add(reminder)`: No recurrence or alarms.
- `device.calendar.events({ start, end, calendar, limit })`: ISO 8601 date range; EventKit returns at most four years per query. At most 1,000 events (200 by default).
- `device.calendar.add(event)`: No recurrence, alarms or attendees.
- `device.bluetooth.scan({ services, allowDuplicates })`: Bluetooth LE only. A browser would need Web Bluetooth, which Safari doesn't have.
- `device.bluetooth.connect(id, { timeout })`: Services, read, write, notify and RSSI; close it, or hold it with `await using`. At most 8 per kernel.
- `device.folders.pick({ write })`: The system folder picker, which is the consent; the folder stays the notebook's until revoked in Settings. A browser would need the File System Access API, which Safari doesn't have.
- `device.folders.list()`: A `Folder` lists, reads, writes and removes inside the folder only; reads up to 16 MiB.
- `device.output({ text, url, files })`: Hands a result back to the share sheet or Shortcuts, which also supply `device.input`; a notebook has nothing to hand a result to, and widgets publish through `device.widget.update`.
- `device.widget.update(kind, content)`: Stored in the app's App Group for its widgets. By default a widget shows only what a run last published; opt-in background refresh can rerun an added notebook copy headless in the widget extension.
- `device.shortcuts.run(name, { input })`: Through the Shortcuts app, which comes forward while it runs. On iPad and iPhone the kernel stops about 30 seconds after the app leaves the screen, so keep the Shortcut short.
- `device.secrets.get(name)`: Shared named secrets in the keychain, this device only and never synced. Read access is granted per notebook and per name (`secrets:<name>`); names are 1 to 64 ASCII letters, digits, `.`, `_` or `-`, matched case-insensitively. Headless runs answer only with a kept read grant.
- `device.secrets.set(name, value)`: Replaces an existing secret for every notebook that reads it; never creates a new name (only the person creates names, in Settings or `get`'s prompt). Needs separate per-name change access (`secrets.set:<name>`), which may be kept for unattended token refreshes, including headless runs. Values up to 64 KiB as UTF-8.
- `device.secrets.delete(name)`: Deletes the shared secret for every notebook. Always asks (`secrets.delete:<name>`) and is never kept, so headless runs always fail `denied`.
- `device.secrets.list()`: Sorted names of existing secrets this notebook has a kept read grant for; never prompts and never lists other names. Works the same in headless runs.
- `device.vision.recognizeText(image, { languages, accurate, languageCorrection })`: On-device Vision OCR with top-left normalized bounding boxes; image bytes at most 16 MiB.
- `device.vision.barcodes(image, { symbologies })`: On-device Vision barcode and QR detection with top-left normalized bounding boxes; image bytes at most 16 MiB.
- `device.on(event, handler)`: Appearance, foreground, background, battery and locale changes; an interrupt doesn't remove a handler.

<!-- device-table:end -->

`device.has('widget.update')` stays true while Settings › Device ›
Notebook Widgets is off, and
[`device.widget.update`](https://ganymede-server.com/docs/cell-api/device#device-widget-update-kind-content-options)
then fails
`unavailable`: catch that error rather than testing `has`.

Turning the switch off also clears everything notebooks published.

> [!NOTE]
> **Unreleased.** Clearing on switch-off comes only from a build of `main`
> (HEAD); the latest release keeps what was published. The rest of this
> section is in the latest release.

`writeImage` takes PNG, JPEG, GIF, HEIC or TIFF bytes (a `Uint8Array`,
`ArrayBuffer` or `Blob`). Haptics are there only on an iPhone: iPads and
Macs have no Taptic Engine, so [`device.has('haptics.impact')`](https://ganymede-server.com/docs/cell-api/device#device-has-method) is false
on them. `impact` takes `light`, `medium` (the default), `heavy`,
`soft` or `rigid`; `notification` takes `success`, `warning` or
`error`. `openURL` opens `http`, `https` and `mailto` URLs only; with
`inApp: true` an iPhone or iPad shows a web page in a Safari view
instead of switching to Safari, and a Mac ignores it.

A browser lets a page use the clipboard only after a click, so there the
page shows a prompt to click first. On iPadOS, reading the clipboard
can show the system's paste prompt (Settings › Ganymede › Paste from
Other Apps sets whether it asks).

[`device.info()`](https://ganymede-server.com/docs/cell-api/device#device-info-options) returns the app's answer from when the kernel started:

```ts
await device.info();
// { platform: "ipados", appVersion: "0.3.0", osVersion: "26.1.0", capabilities: ["clipboard.readText", "clipboard.writeText"] }
```

`platform` is `"ipados"` on an iPad and `"ios"` on an iPhone.

`info()` also reads the device's state when it is called: the hardware
`model` (such as `"iPad13,4"`), `isPad`, `screen` (`width` and `height`
in points, and `scale`), `battery` (`level` from 0 to 1, or `null` when
unknown, and `charging`; absent on a Mac without one), `darkMode` and
`locale` (such as `"en-US"`).

The `ui` dialogs (alert, confirm, prompt, action sheet, date picker)
show as a sheet over the notebook on the Mac, as an alert on iPhone and
iPad, and as a modal dialog over the notebook in a browser. One shows at
a time; a second call waits for the first to close. Dismissing one is not
an error: it returns `null` or `false`. Interrupting the kernel closes it
and rejects `cancelled`.

```ts
if (await device?.ui.confirm('Delete the scratch files?', { destructive: true })) {
  // ...
}
```

Share, Quick Look and the file and photo pickers take turns with the
dialogs the same way, and an interrupt closes them. Picked files come in
by value, as `File`s, with no access kept to where they came from;
together they are at most 16 MiB. `share` takes `http`, `https` and
`mailto` URLs only. A sound player stays open until it is closed (or
leaves an `await using` block) or its kernel restarts or shuts down; a
kernel has at most 32 open.

```ts
const [file] = await device.files.pick({ types: ['audio/*'] });
if (file) {
  await using player = await device.sound.player(file);
  await player.play();
  // Leaving the block closes the player, which stops it: wait for the end.
  await new Promise(done => setTimeout(done, player.duration * 1000));
}
```

Each method in the table above links to its entry in the
[`device` reference](https://ganymede-server.com/docs/cell-api/device)
for its arguments, return type, errors and an example, and the sections
below cover the ones that need more than a call. The
[phases](https://github.com/tlockney/ganymede-ui/blob/main/packages/device/docs/plan.md#phases)
list what comes next.

### Methods behind a permission

These need your permission ("Permissions and the ledger" below), and
work only in kernels in the app:

- `device.notifications`: schedule a notification after a delay, list
  and cancel this notebook's pending ones.
- `device.location`: the current position, a stream of positions, and
  geocoding.
- `device.motion` (iPad and iPhone): a stream of motion samples, or the
  latest one.
- [`device.photos.save`](https://ganymede-server.com/docs/cell-api/device#device-photos-save-image-options): add an image to Photos. It can't read the
  library.
- [`device.camera.capture`](https://ganymede-server.com/docs/cell-api/device#device-camera-capture-options) (iPad and iPhone): take a photo with the
  system camera.
- `device.contacts`: search, read, add and delete contacts.
- `device.reminders`: your reminder lists; list, add, complete and
  delete reminders.
- `device.calendar`: your calendars; list events in a date range, add,
  update and delete events.
- `device.bluetooth`: scan for Bluetooth LE peripherals, connect to
  one, and read, write and subscribe to its characteristics.

### Maps

`device.maps` runs local place search (`search`), route calculation
(`directions`), and travel-time estimates (`travelTime`) over Apple
MapKit on Mac, iPad and iPhone. Queries need the network but need no
location permission and no notebook permission prompt: MapKit never reads
the device's own position unless the cell passes coordinates explicitly.
It works in kernels in the app and in headless runs (Shortcuts and the
share sheet), not from a remote kernel or browser. Note that MapKit
generally supports `"transit"` only for `travelTime()`.

```ts
const [cafe] = await device.maps.search('coffee', {
  near: { latitude: 45.5231, longitude: -122.6765, radiusMeters: 2000 },
  limit: 5,
});
if (cafe) {
  const eta = await device.maps.travelTime({ latitude: 45.5231, longitude: -122.6765 }, cafe, {
    transport: 'walking',
  });
  console.log(cafe.name, Math.round(eta.expectedTravelTimeSeconds / 60), 'min walk');
}
```

### Host events

[`device.on(event, handler)`](https://ganymede-server.com/docs/cell-api/device#device-on-event-handler-options) calls `handler` when the app changes:
`appearance` (`"light"` or `"dark"`), `foreground`, `background`,
`battery` (`{ level, charging }`) and `locale`. It needs no permission
and works only in kernels in the app. On a Mac, `background` means the
app lost focus to another app, and `foreground` that it got it back. It
returns a function that removes the handler; a `signal` option removes it
too, but an interrupt doesn't.

```ts
const off = device.on('appearance', mode => console.log('now', mode));
// later
off();
```

### Folders

[`device.folders.pick({ write })`](https://ganymede-server.com/docs/cell-api/device#device-folders-pick-options) shows the system folder picker and
keeps the folder you pick for this notebook, across kernel and app
restarts; [`device.folders.list()`](https://ganymede-server.com/docs/cell-api/device#device-folders-list-options) gives them back. A `Folder` lists,
reads, writes and removes inside that folder only: a path that leads
outside it, through `..` or a symlink, is refused. Writing and removing
need `write: true` at the pick, and the picker then says the notebook
may change and delete files there (on iPad and iPhone, an alert before
it). The picker is your consent, so there is no permission prompt; Settings › Device lists each notebook's folders
with Revoke. It works only in kernels in the app. A notebook changed
outside the app loses its folders (see Permissions and the ledger, below).

```ts
const folder = await device.folders.pick({ write: true });
if (folder) {
  for (const entry of await folder.entries()) console.log(entry.kind, entry.name);
  await folder.write('notes/today.txt', 'Written from a notebook');
}
```

### Running a Shortcut

[`device.shortcuts.run(name, { input })`](https://ganymede-server.com/docs/cell-api/device#device-shortcuts-run-name-options) runs one of your Shortcuts and
resolves with its output as text, or `null` when it gives none. The
Shortcuts app comes forward while it runs and hands the result back to
Ganymede when it is done. The first call from a notebook for each
Shortcut asks, naming it, with "Always allow" for that Shortcut only,
since a Shortcut does whatever you set it up to do. Settings › Device
lists each allowed Shortcut, with Revoke.
`input` is passed to the Shortcut as text. Interrupting the cell rejects
the call `cancelled`; the Shortcut may still finish. On iPad and iPhone
the kernel stops about 30 seconds after Ganymede leaves the screen, so
keep the Shortcut short. It works only in kernels in the app, not in a
run Shortcuts or the share sheet started.

```ts
const summary = await device.shortcuts.run('Summarize Text', { input: 'Notes from today' });
```

### Vision (OCR and barcodes)

[`device.vision.recognizeText(image, options?)`](https://ganymede-server.com/docs/cell-api/device#device-vision-recognizetext-image-options) and
[`device.vision.barcodes(image, options?)`](https://ganymede-server.com/docs/cell-api/device#device-vision-barcodes-image-options) run Apple's Vision framework on
image bytes you already hold (such as bytes from [`device.camera.capture()`](https://ganymede-server.com/docs/cell-api/device#device-camera-capture-options),
[`device.photos.pick()`](https://ganymede-server.com/docs/cell-api/device#device-photos-pick-options), [`device.clipboard.readImage()`](https://ganymede-server.com/docs/cell-api/device#device-clipboard-readimage-options), or a picked file,
up to 16 MiB). They need no system permission and no app prompt, run off
the main thread on Mac, iPad and iPhone, and work in headless runs (Share
Sheet and Shortcuts) too. Bounding boxes are normalized to `[0, 1]` with
their origin at the top-left of the image so they match canvas and CSS
coordinates.

```ts
const [photo] = await device.photos.pick();
if (photo) {
  const { text, blocks } = await device.vision.recognizeText(photo, { languages: ['en-US'] });
  const codes = await device.vision.barcodes(photo, { symbologies: ['qr'] });
  console.log(text, blocks.length, codes);
}
```

### Secrets

`device.secrets` keeps named credentials (such as API tokens) in this
device's keychain, never synced to iCloud. Secrets are shared by name
across notebooks, with read and change access granted separately per
notebook and per name:

- **Names and values.** A name is 1 to 64 ASCII letters, digits, `.`, `_`
  and `-`, matched without regard to case (`"GitHub"` and `"github"` are
  one secret; the first-saved spelling is kept as the display label).
  Values are strings up to 64 KiB as UTF-8.
- **Reading ([`device.secrets.get(name)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-get-name-options)).** Asks for read access on first
  use (**Allow Once**, **Always Allow**, **Don’t Allow**, or **Don’t
  Allow Any Secrets**). When the name isn't saved yet and the call runs
  in a window, the prompt also offers a secure field so you can enter and
  save the credential directly into the keychain without putting it in
  cell source or output.
- **Replacing ([`device.secrets.set(name, value)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-set-name-value-options)).** Only replaces an
  existing secret; calling `set` for a name that hasn't been saved fails
  `failed` before prompting. Only you create names (in Settings › Device
  or in `get`'s prompt). Change access is granted separately from read
  access and its prompt names the other notebooks allowed to read that
  secret; **Always Allow** lets a notebook rotate an OAuth token
  unattended.
- **Deleting ([`device.secrets.delete(name)`](https://ganymede-server.com/docs/cell-api/device#device-secrets-delete-name-options)).** Removes the keychain item
  for every notebook. It always asks (**Allow Once** or **Don’t Allow**,
  never kept), so it always fails `denied` in a headless run.
- **Listing ([`device.secrets.list()`](https://ganymede-server.com/docs/cell-api/device#device-secrets-list-options)).** Never prompts; returns sorted
  names that currently exist and that this notebook has a kept read
  **Always Allow** for.
- **Declaring upfront.** A notebook can list `"secrets:<name>"` in
  `metadata.ganymede.device` (for example `["secrets:github"]`) so the
  app asks for read access when you open it; a bare `"secrets"` entry and
  [`device.secrets.requestAuthorization()`](https://ganymede-server.com/docs/cell-api/device#device-secrets-requestauthorization-options) ask nothing.
- **Settings › Device › Secrets.** Add, replace, or delete secrets,
  review which notebooks have access and when each last read a secret,
  revoke access per notebook, reveal a value behind device authentication
  (Touch ID, Face ID, or passcode), and clean up secrets flagged
  **Unused** (unread for 90 days, or no notebook allowed for 30 days).
- **On-device only.** Remote kernels and browsers never receive
  `device.secrets`. Headless runs (Shortcuts, the share sheet and widget
  background refreshes) use only kept **Always Allow** grants.

```ts
const token = await device.secrets.get('github');
if (!token) console.log("Add a secret named 'github' in Settings › Device");
```

Note two limits: printing a secret in a cell saves it into the notebook's
`.ipynb` output like any other output; and as with the rest of the
ledger, access is keyed by what the notebook page tells the bridge each
kernel runs, so script in a trusted notebook's output could use another
notebook's grants.

## Permissions and the ledger

Some methods need your permission, such as notifications, location
and contacts. The first time a notebook calls one, the app asks you
before the system does: **Allow Once** lets that call through, **Always
Allow** lets this notebook use it from now on, and **Don’t Allow** turns
it down from now on. Cancel turns down just that call. The call then
rejects `denied`, so the cell can carry on without it. The system's own
prompt comes after the app's, once per app. Shortcuts are asked about
one at a time: **Always Allow** covers that Shortcut only, and **Don’t
Allow Any Shortcuts** turns them all down for the notebook. A notebook
that declares `shortcuts` isn't asked at open, and
[`device.shortcuts.requestAuthorization()`](https://ganymede-server.com/docs/cell-api/device#device-shortcuts-requestauthorization-options) asks nothing.

The app keeps "always" and "don’t allow" by notebook, by its full path,
so a rename in the sidebar keeps them. Settings › Device lists them with
**Revoke**; a revoked notebook asks again at its next call. A notebook
can say what it uses in its metadata, and the app then asks when you
open it rather than in the middle of a run:

```json
{ "metadata": { "ganymede": { "device": ["notifications"] } } }
```

A kept answer is for the notebook as the app last saw it. When the
notebook's file is changed by anything but the app's own server (git,
Finder, another editor, a download, a sync), its "always" and "don’t
allow" answers are forgotten, and the next call asks again; in a
headless run (Shortcuts), which can't ask, the call is denied instead. The
share sheet's extension can't see the notebook's original file, so it
doesn't check stamps; the app does, the next time it reads the answer. A
"don’t allow" that is forgotten costs only that question. The folders the
notebook was given (`device.folders`) are forgotten the same way. What
the app's own server writes keeps them: saving in a window, a run saving
its outputs, a room's autosave and an MCP agent connected to the app's
server. A save from `ganymede serve`, `ganymede mcp`'s own server or
JupyterLab on its own server counts as outside.

Each namespace with a permission also has `authorizationStatus()` and
`requestAuthorization()`, to check or ask before the first call. Only
kernels in the app (TypeScript, in the app) reach these methods. A
server kernel's `device` has only the methods that need no permission.

Answers are kept per notebook on trust in the notebook page itself: it
tells the app which notebook each kernel runs. A cell can't change that,
since it runs apart from the page, but script in the page can, such as
HTML or JavaScript output from a notebook you marked trusted. Such
script could use another notebook's answers, so trust only notebooks
whose output you would let use your device.

## Errors

A call that fails rejects with a `DeviceError` whose `code` says why:

| `code`         | Meaning                                                   |
| -------------- | --------------------------------------------------------- |
| `unavailable`  | This app or platform doesn't have the method.             |
| `denied`       | You or the system refused permission.                     |
| `cancelled`    | The cell was interrupted, or its `signal` aborted, first. |
| `timeout`      | The call took too long.                                   |
| `failed`       | Anything else; the message says what.                     |
| `disconnected` | The other end went away mid-call.                         |

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release: a call from a server you muted also fails
> `unavailable` ([Muting a server](#muting-a-server)).

Every method takes an optional `{ signal }` (an `AbortSignal`) to cancel
it. Interrupting the kernel cancels pending calls too.

If the bridge answers `hello` with an error or a malformed reply, the
kernel starts without `device` and prints one line on stderr saying why.
If it doesn't answer at all, `device` is just `undefined`.

## Safety

Only cells can call `device`. The app gives the bridge to the hidden web
view that runs kernels, never to the one that shows the notebook, and
HTML outputs render in sandboxed frames. So an HTML or JavaScript output
in a notebook you open can't use your clipboard or anything added later.
[Architecture](architecture.md) has the details.
