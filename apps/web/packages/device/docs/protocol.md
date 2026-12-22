# The device protocol

What the native host answers, and how a request reaches it. The TypeScript
side is in `src/`; the Swift side (`DeviceBridge`, in
`swift/Sources/DeviceBridge/`) implements this page.

## The path today (Worker kernel in a WKWebView)

```
cell ── device.clipboard.readText()
  │  src/device.ts → DeviceTransport.call("clipboard.readText", {})
  ▼
Worker: preload's transport → cdp-kernel host.request (#384)
  │  postMessage { kind: "host", id, method, params }
  ▼
page: cdp-kernel BrowserTarget → host handler = webkitHost() (src/webkit.ts)
  │  window.webkit.messageHandlers.device.postMessage({ id, method, params })
  ▼
Swift: WKScriptMessageHandlerWithReply named "device"
  │  replies { result } or { error: { code, message } }
  ▲  (back the same way)
```

The `id` in the WebKit message is the page's, unique per page load across
every kernel the page runs (one counter for all `webkitHost()` handlers).
It is what a cancel refers to. The `owner` names the kernel: each
`webkitHost()` handler, one per kernel, takes its own, also unique per page
load. Swift keeps sound players and playing sounds under their owner.

There is no kernel generation (`gen`) in the message. A restart or
shutdown stops the kernel's Worker, and cdp-kernel aborts each call that
Worker had in flight, so Swift gets `{ id, cancel: true }` for each one;
the restarted kernel's calls take new ids.

A page reload or a restarted web content process sends no cancels, and
the new page's ids start over. So when the kernel web view navigates or
its content process terminates, Swift drops every call it still has
open (dismissing what it showed) before taking calls from the new page.
Only dialogs and sounds stay open; the app calls `DeviceBridge.dropPage()`
from the kernel web view's navigation delegate, which closes that page's
dialogs and answers each `cancelled`, and stops its sounds and closes its
players. The remote handler's calls (below) are the UI page's, so they
stay; the app calls `dropRemote()` when the UI page navigates or its
process ends, and `dropAll()` drops both.
A kernel restart or shutdown closes that kernel's players and stops its
sounds, and no other kernel's. A restart starts a new Worker, whose
preload calls `hello`; a `hello` from an owner closes what that owner
opened before. A shutdown sends no `hello`, so the page calls the
handler's `release()`, which sends `{ owner, release: true }`. A message
with no `owner` (a page from before owners) counts as owner 0, whose
`hello` closes nothing.

## Messages Swift receives

| Message | Meaning | Reply |
| --- | --- | --- |
| `{ id, owner, method, params }` | A call from kernel `owner`. `params` is a JSON object. | `{ result }` or `{ error: { code, message } }` |
| `{ id, cancel: true }` | The call `id` was aborted: an interrupt, an `AbortSignal`, or the Worker stopped. Dismiss any sheet or picker it showed, and close the handle ("Handles" below) the call opened, such as a `sound.player` player (the page drops its answer, so it has no id to close). | Anything; ignored |
| `{ id, cancel: true }` (continued) | For a stream (below): a cancel of its opening call, or of the `stream.next` waiting on it, stops its source. | |
| `{ owner, release: true }` | Kernel `owner` shut down. Stop its sounds, close its handles (such as players) and stop its streams. | Anything; ignored |

`id` and `owner` are integers from 0 to 2^40 - 1. The handler answers
any other value with `failed` and does nothing else: negative ids and
owners belong to the remote handler and engine contexts, which the
kernel page can't reach.

Rules for the Swift handler:

- Always reply with the object, never with WebKit's error string, so the
  `code` survives. Use the error string only for a bug in the bridge.
- `code` is one of `unavailable`, `denied`, `cancelled`, `timeout`,
  `failed`, `disconnected` (`src/errors.ts`). A person dismissing a picker
  or dialog is not an error: reply with the method's dismissed result,
  `null` unless its row below says otherwise (`[]` for a picker, `false`
  for a confirm or an export).
- After a cancel, a late result for that `id` is dropped by the page, so
  Swift needn't track whether it already answered.
- Values are what `WKScriptMessage.body` carries: strings, numbers,
  booleans, null, arrays and dictionaries. There is no `ArrayBuffer`
  across this hop, so bytes travel as `{ base64 }` objects (below).
- Register the handler only in the WebView that runs the kernel, never in
  one that renders notebook outputs (docs/plan.md, "Design rule").

## Binary values

Bytes cross the WebKit hop as an object whose only key is `base64`, a
standard base64 string with padding: `{ "base64": "iVBORw0KGgo=" }`.

- `webkitHost()` (src/binary.ts) turns every `Uint8Array`, `ArrayBuffer`,
  other typed array and `Blob` in `params` into one before posting, and
  every `{ base64 }` object in `result` into a `Uint8Array`. An object
  with `base64` and any other key is left alone.
- Swift reads one with `DeviceBridge.bytes(_:)` and writes one with
  `DeviceBridge.binary(_:)`.
- One value is at most 16 MiB (`MAX_BINARY_BYTES`,
  `DeviceBridge.maxBinaryBytes`), either way. Above it the side that
  holds the bytes fails the call `failed`, before sending them.
- Inside the kernel, bytes are `Uint8Array`s; the Worker's postMessage
  copies them. Cells' own buffers are not transferred, so a cell can keep
  using what it passed.

## Methods

| Method | Params | Result |
| --- | --- | --- |
| `hello` | `{}` | `{ platform, appVersion, model?, osVersion?, capabilities: string[] }`, where `capabilities` lists the methods below this host answers. Haptics are listed only on an iPhone: iPads and Macs have no Taptic Engine |
| `clipboard.readText` | `{}` | the text, or `null` when the clipboard holds none |
| `clipboard.writeText` | `{ text }` | `null` |
| `clipboard.readImage` | `{}` | the clipboard's image as PNG bytes, or `null` when it holds none |
| `clipboard.writeImage` | `{ image }`: PNG, JPEG, GIF, HEIC or TIFF bytes | `null`; bytes that aren't an image fail `failed` |
| `info` | `{}` | `{ isPad?, screen?: { width, height, scale }, battery?: { level, charging }, darkMode, locale }`, read when called; `battery` is left out without one, and `level` (0 to 1) is `null` when unknown |
| `haptics.impact` | `{ style }`: `light`, `medium`, `heavy`, `soft` or `rigid` | `null` |
| `haptics.notification` | `{ type }`: `success`, `warning` or `error` | `null` |
| `haptics.selection` | `{}` | `null` |
| `openURL` | `{ url, inApp }` | `null`; only `http`, `https` and `mailto` URLs, anything else fails `failed`. `inApp` shows a web page in a Safari view on iOS and iPadOS |
| `ui.alert` | `{ message, title? }` | `null` once closed |
| `ui.confirm` | `{ message, title?, destructive, okLabel? }` | `true` when confirmed, `false` when cancelled |
| `ui.prompt` | `{ message, title?, placeholder?, defaultValue?, secure }` | the text, or `null` when cancelled |
| `ui.actionSheet` | `{ title, options: string[], message?, cancel?, destructive?: index }` | the chosen option's index, or `null` when cancelled |
| `ui.pickDate` | `{ mode: "date" \| "time" \| "datetime", title?, value?, min?, max? }`, dates as ISO 8601 strings | the date as an ISO 8601 string, or `null` when cancelled |
| `share` | `{ text?, url?, files: [{ name, data }] }`, at least one of the three; `url` is http, https or mailto; files together at most 16 MiB | `true` when the person picked where to send them (iOS: once the share completes; Mac: once a service is picked, since the Mac can't tell more), `false` when dismissed. Shown through the dialog queue |
| `preview` | `{ files: [{ name, data }] }`, at least one; together at most 16 MiB | `null` once Quick Look closes. Shown through the dialog queue |
| `files.pick` | `{ types?: string[], multiple?: boolean }`; types are MIME types, wildcards (`image/*`, `audio/*`, `video/*`, `text/*`, `font/*`, `model/*`, `message/*`, `application/*`, which allows any file), type identifiers such as `public.json`, or extensions such as `.csv` | `[{ name, type, data }]`, `[]` when cancelled; together at most 16 MiB, or it fails `failed`. Shown through the dialog queue |
| `files.export` | `{ name, data }`, a plain file name | `true` when saved, `false` when cancelled. Shown through the dialog queue |
| `photos.pick` | `{ limit?: number }`, 1 by default, 0 for no limit | `[{ name, type, data }]` images in their stored format, `[]` when cancelled; together at most 16 MiB. Shown through the dialog queue |
| `photos.save` | `{ image }`: PNG, JPEG, GIF, HEIC or TIFF bytes, at most 16 MiB | `null` once the photo is in the library. Needs the photos (add-only) permission |
| `sound.play` | `{ data, volume? }`, volume 0 to 1 | `null` once it starts; it plays to its end; at most 32 playing per kernel (one an audio interruption paused no longer counts) |
| `sound.player` | `{ data }` | `{ player, duration }`: an id, paused at the start; at most 32 open per kernel; `sound.control` and `sound.close` reach only the calling kernel's players |
| `sound.control` | `{ player, action?, time?, volume? }`; action `play`, `pause`, `stop`, `seek` (to `time` seconds) or `state` (the default) | `{ playing, time, duration }` after the change; a bad `action` or `time` fails `failed` and changes nothing, and `play` fails `failed` when the sound can't start |
| `sound.close` | `{ player }` | `null`; closing one already closed is fine |
| `notifications.schedule` | `{ body, delay, title? }`, delay in seconds, more than 0 | the notification's id, a string. Needs the notifications permission ("Permissions" below) |
| `notifications.pending` | `{}` | `[{ id, body, title?, date? }]`, the calling notebook's not yet delivered; `date` as ISO 8601 |
| `notifications.cancel` | `{ id }` | `null`; an id that's gone or another notebook's changes nothing |
| `notifications.cancelAll` | `{}` | `null`; the calling notebook's only |
| `location.current` | `{ accuracy? }`: `best` (default), `block` (about 100 m) or `city` (a few km) | `{ latitude, longitude, accuracy, timestamp, altitude?, altitudeAccuracy?, speed?, course? }`: degrees, metres, milliseconds since 1970, metres per second, degrees from true north; parts Core Location doesn't know are left out. Needs the location permission |
| `location.watch` | `{ accuracy? }` | a stream ("Streams" below) of fixes as `location.current` answers them; the queue keeps 16. Needs the location permission |
| `location.geocode` | `{ address }` | `[{ name?, street?, city?, region?, postalCode?, country?, countryCode?, latitude?, longitude? }]`, best match first, `[]` when none |
| `location.reverseGeocode` | `{ latitude, longitude }` | places as `location.geocode` answers them |
| `maps.search` | `{ query, near?: { latitude, longitude, radiusMeters? }, limit? }`: `radiusMeters` > 0 (default 10,000, capped at 500,000); `limit` integer 1 to 50 (default 25) | `[{ name?, latitude, longitude, address?, phone?, url?, category? }]`, relevance order, `[]` when none match |
| `maps.directions` | `{ from: { latitude, longitude }, to: { latitude, longitude }, transport?, alternatives? }`: `transport` `driving` (default), `walking` or `transit`; `alternatives` boolean (default `false`) | `[{ name, distanceMeters, expectedTravelTimeSeconds, transport, advisories: string[], steps: [{ instructions, distanceMeters }] }]` |
| `maps.travelTime` | `{ from: { latitude, longitude }, to: { latitude, longitude }, transport? }`: `transport` `driving` (default), `walking` or `transit` | `{ expectedTravelTimeSeconds, distanceMeters, expectedArrivalDate?, transport }`; `expectedArrivalDate` as ISO 8601 when known |
| `motion.watch` | `{ interval? }`, seconds, 0.01 to 1, 0.1 by default | a stream ("Streams" below) of samples as `motion.latest` answers them. Needs the motion permission |
| `motion.latest` | `{}` | `{ attitude: { roll, pitch, yaw }, rotationRate, gravity, userAcceleration, timestamp }`: radians, radians per second and g (each `{ x, y, z }`), milliseconds since 1970. Needs the motion permission |
| `contacts.search` | `{ query }` | contacts (below) whose name matches; by email or phone number when the query is one. Needs the contacts permission |
| `contacts.get` | `{ id }` | a contact, or `null` when there is none with that id |
| `contacts.all` | `{}` | every contact the app may see, in the person's sort order |
| `contacts.add` | `{ contact }`: a contact without `id`, with a name, organization, email or phone | the new contact's id |
| `contacts.delete` | `{ id }` | `true`, or `false` when there was none |
| `camera.capture` | `{}` | the photo as JPEG bytes (`{ base64 }`, at most 16 MiB), or `null` when the person cancels. A dialog ("Dialogs" below) that needs the camera permission first; iPad and iPhone only |
| `reminders.calendars` | `{}` | `[{ id, title, isDefault }]`, the reminder lists. Needs the reminders permission (full access) |
| `reminders.list` | `{ calendar?, completed? }` | reminders (below) in that list, or every list; only completed or only incomplete ones when `completed` is set |
| `reminders.add` | `{ reminder }`: `{ title, notes?, due?, priority?, calendar? }` | the new reminder's id |
| `reminders.complete`, `reminders.uncomplete` | `{ id }` | `true`, or `false` when there was none |
| `reminders.delete` | `{ id }` | `true`, or `false` when there was none |
| `calendar.calendars` | `{}` | `[{ id, title, color?, readOnly, source?, isDefault }]`, the event calendars. Needs the calendar permission (full access) |
| `calendar.events` | `{ start, end, calendar?, limit? }`: `start` and `end` as ISO 8601 date-times with timezone (`end >= start`), `limit` 1 to 1,000 (200 by default) | events (below) overlapping the range, sorted by start time, capped at `limit` |
| `calendar.add` | `{ event }`: `{ title, start, end, allDay?, calendar?, location?, notes?, url? }` | the saved event record |
| `calendar.update` | `{ id, patch }`: `patch` has any of `{ title, start, end, allDay, calendar, location, notes, url }`; `null` clears `location`, `notes` or `url` | the updated event record |
| `calendar.delete` | `{ id }` | `true`, or `false` when there was none |
| `vision.recognizeText` | `{ image, languages?, accurate?, languageCorrection? }`, `image` decodable bytes up to 16 MiB | `{ text, blocks: [{ text, confidence, box }] }` with top-left normalized `[0, 1]` `box: { x, y, width, height }` ("Vision" below) |
| `vision.barcodes` | `{ image, symbologies? }`, `image` decodable bytes up to 16 MiB | `[{ payload, symbology, confidence, box }]` with canonical symbology names and top-left normalized `[0, 1]` boxes ("Vision" below) |

`hello` is called once per Worker start, before the first cell. A method
missing from `capabilities` is never sent: the TypeScript side rejects it
as `unavailable` itself.

Support for each method across on-device, remote and browser kernels is
in `src/support.ts`: shipped (`yes`), `planned`, or `no`. Its
`supportTable()` renders the table in ganymede-ui's `docs/device.md`.

Notifications belong to the notebook that scheduled them (the host's
`setNotebook` for the calling kernel; without one, every `notifications.*`
call fails `denied`). Swift keeps the notebook's path in each
notification's `userInfo`, so after a rename the old notebook's pending
notifications still fire but no longer list or cancel from the new path.
The app turns the namespace on with `DeviceBridge.addNotifications()`;
while the app is in front, `SystemNotificationScheduler` shows them as
banners when the app has no notification center delegate of its own.

Location is when in use only: the app asks with
`requestWhenInUseAuthorization`, and `location.authorizationStatus`
reads `reducedAccuracy` when the person turned precise location off,
which still lets calls through with coarser fixes. Each `current` and
`watch` has a Core Location manager of its own; a cancel, `stream.close`
or the kernel's release stops it. Geocoding uses MapKit
(`MKGeocodingRequest` and `MKReverseGeocodingRequest`) and needs the
network but no permission. The app turns the namespace on with
`DeviceBridge.addLocation()`, and needs
`NSLocationWhenInUseUsageDescription` in its Info.plist and, on a Mac
with the hardened runtime, the `com.apple.security.personal-information.location`
entitlement. With Location Services off, `current` and `watch` reject
`denied`; a fix that can't be had (no signal) rejects `failed`.

Maps (`device.maps`) runs stateless queries over Apple MapKit
(`MKLocalSearch`, `MKDirections`, `MKDirections.calculateETA`) using
non-deprecated macOS/iOS 26 APIs (`MKMapItem(location:address:)`,
`MKMapItem.location`, `MKMapItem.address`). It needs the network, not
location permission or a ledger prompt, never reads the device's own
location unless the cell passes coordinates explicitly, and works in
headless runs too. The app turns the namespace on with
`DeviceBridge.addMaps()`. For `maps.search`, `MKError.placemarkNotFound`
answers `[]`; for `maps.directions` and `maps.travelTime`,
`MKError.directionsNotFound` fails `failed` (note that MapKit generally
supports `transit` only for `maps.travelTime`). Network, throttling, and
server errors fail `failed`. On-device only: none of `maps.*` is in the
remote subset.

Motion is iPad and iPhone only: `DeviceBridge.addMotion()` does
nothing where Core Motion has no device motion, so a Mac never lists it.
The system has no prompt for these sensors, so the permission is the
app's ledger alone: `motion.authorizationStatus` reads `authorized`
unless the ledger refuses. `watch` and `latest` share one Core Motion
source, shared by every bridge in the app, that runs at the shortest
interval anyone wants: each watch gets the sample nearest each
`interval`, so about one per `interval` on average even when it isn't a
multiple of the source's, and `latest` keeps the source at 0.1 s for 10
seconds after its last call. A call while `latest` is warm gets the
newest sample; any other waits for the next. With no watch and `latest`
cold, the source stops. If Core Motion stops with an error, waiting
calls fail `failed` and watches end with it.

Saving a photo needs add-only access (`PHAccessLevel.addOnly`): the app
can add to the library but never read it, so a grant reads `writeOnly`.
`photos.pick` needs no permission, since the system picker shows the
library without letting the app in; the `photos` trio is about saving.
Bytes that aren't PNG, JPEG, GIF, HEIC (or another HEIF still) or TIFF
fail `failed` before any prompt.
The app turns `save` on with `DeviceBridge.addPhotoSaving()`, and needs
`NSPhotoLibraryAddUsageDescription` in its Info.plist and, on a
sandboxed Mac, the `com.apple.security.personal-information.photos-library`
entitlement.

A contact is a plain record: `{ id, givenName?, middleName?,
familyName?, nickname?, organization?, jobTitle?, emails?, phones?,
addresses?, birthday? }`. `emails` and `phones` are `[{ label?, value }]`;
`addresses` are `[{ label?, street?, city?, state?, postalCode?,
country? }]`; `birthday` is `YYYY-MM-DD`, or `--MM-DD` without a year.
Labels are plain words (`home`, `work`, `mobile`, `main`, `iPhone`,
`school`, `other`) or the person's own. Missing fields are left out.
Every `contacts.*` method needs the contacts permission. With limited
access (iPhone and iPad), the status reads `limited` and the framework
shows only the contacts the person shared with the app. Not wrapped:
groups, containers (accounts; `add` uses the default one), photos, and
notes (which need an entitlement Apple grants on request). A bad call
fails `failed` before any prompt. The app turns the namespace on with
`DeviceBridge.addContacts()`, and needs `NSContactsUsageDescription` and,
on a sandboxed Mac, the
`com.apple.security.personal-information.addressbook` entitlement.

A reminder is a plain record: `{ id, title, calendar, completed, notes?,
due?, priority?, completedAt? }`. `calendar` is the list's id. `due` is
`YYYY-MM-DD` for a due day, or ISO 8601 for a day and time (kept in the
device's time zone); `priority` is 1 (high) to 9 (low), left out for
none; `completedAt` is ISO 8601. Dates are Gregorian whatever the
device's calendar. EventKit grants reminders only full access, so there
is no write-only mode here. Not wrapped:
recurrence, alarms, subtasks, and making or renaming lists. A bad call
fails `failed` before any prompt. The app turns the namespace on with
`DeviceBridge.addReminders()`, and needs
`NSRemindersFullAccessUsageDescription` and, on a sandboxed Mac, the
`com.apple.security.personal-information.calendars` entitlement.

A calendar event is a plain record: `{ id, title, start, end, allDay,
calendar, location?, notes?, url? }`. `calendar` is the event calendar's
id; `start` and `end` are ISO 8601 date-times with timezone (Gregorian,
years 0001–9999); read events carry whatever `url` EventKit stored, while
`calendar.add` and `calendar.update` require an `http` or `https` URL.
Missing optional fields are left out.
`calendar.events` queries EventKit's `predicateForEvents` (which returns
at most four years per query), sorts by `(start, end, id)`, and caps the
result at `limit` (default 200, max 1,000). With write-only access
(`writeOnly`), only `calendar.add` goes through; the other methods reject
`denied`. Not wrapped: recurrence, alarms, attendees, and making or
renaming calendars. A bad call fails `failed` before any prompt. EventKit
queries and saves run off the main thread on a serial queue. The app
turns the namespace on with `DeviceBridge.addCalendar()`, and needs
`NSCalendarsFullAccessUsageDescription` and, on a Mac with the hardened
runtime or sandbox, the
`com.apple.security.personal-information.calendars` entitlement.

## Streams

A streaming method yields many values, such as a location watch. In a
cell it is an async iterator with a `dropped` count (`DeviceStream`,
src/stream.ts):

```ts
for await (const fix of device.location.watch({ signal })) { … }
```

On the wire every message is an ordinary call, so cancel, interrupt and
the Worker's host channel need nothing new: the page pulls values, and
nothing pushes into the Worker.

| Call | Params | Result |
| --- | --- | --- |
| the streaming method, such as `location.watch` | its own | `{ stream }`, an id: the call's own `id`. A refusal (`denied`, `unavailable`) is the call's error |
| `stream.next` | `{ stream }` | `{ values: [...], dropped, end? }`, answered as soon as a value is queued; `end: true` when the source finished, after which the stream is gone. A source's error is the reply's error, once the values before it were read |
| `stream.close` | `{ stream }` | `null`; stops the source. A `stream.next` waiting on it gets `end` |

- Swift keeps each stream's values in a queue that holds the newest
  `capacity` (set per method with `DeviceBridge.addStream`) and drops the
  oldest, counting them in `dropped`, so a slow cell costs a count, not
  memory. One `stream.next` waits at a time.
- The cell's iterator stops the source when the loop ends (`break`,
  `return`, a throw) with `stream.close`; when its signal aborts or the
  kernel interrupts during a `stream.next`, by the cancel of that call;
  and when the kernel interrupts between reads, by `stream.close` from the
  cell's `jupyter.signal`. A new `hello` from the same owner, `release`,
  `dropPage()`, `dropRemote()` and `dropAll()` stop the owner's streams.
- At most 16 streams are open per kernel. `stream.next` and
  `stream.close` reach only the calling kernel's (`owner`) streams:
  `stream.next` on another kernel's id fails `failed` as no such stream,
  and `stream.close` answers `null` and leaves it running, as it does for
  an id that has ended or never was.
- Streaming methods are on-device only: none is in the remote subset, and
  `stream.next` and `stream.close` aren't either, so over a comm they
  fail `unavailable`.

## Handles

A handle is something a call opened that outlives the call, which later
calls name by id: a `sound.player` player today, Bluetooth connections
and folders in Phase 3 (docs/phase-3.md). In a cell it is a
`NativeHandle`: `closed`, `close()`, and `await using`.

| Call | Params | Result |
| --- | --- | --- |
| `handle.close` | `{ handle }` | `null`; frees what the handle holds. Closing one already closed, or another kernel's, is fine and does nothing |

- Swift keeps handles in one registry (`Handles`), each under the kernel
  that opened it (`owner`), with the same lifetime as streams: a new
  `hello` from the same owner, `release`, `dropPage()`, `dropRemote()`
  and `dropAll()` close the owner's handles, and a cancel of the call
  that opened one closes it.
- A call naming another kernel's handle answers as for no such handle.
- Each kind has a per-kernel limit (32 sound players).
- `sound.close { player }` is a player's `handle.close`, kept by name.
- A cell's handle rejects `failed` after `close()`, without a round trip.
- Handles are on-device only: `handle.close` isn't in the remote subset.
- `hello` doesn't list `handle.close`: every host with a handle kind
  answers it.

## Host events

`device.on(event, handler)` calls `handler` as the device changes. It
reads one stream, `events.watch`, which the first handler opens and the
last one's removal closes; the app turns it on with
`DeviceBridge.addHostEvents()`.

| Call | Params | Result |
| --- | --- | --- |
| `events.watch` | `{ events? }`: a list of `appearance`, `foreground`, `background`, `battery`, `locale`; all when left out | a stream ("Streams" above) of `{ event, value }`, capacity 64 |

- Values: `appearance` `"light"` or `"dark"`; `foreground` and
  `background` `null`; `battery` `{ level, charging }`, `level` 0 to 1 or
  `null`; `locale` a BCP 47 tag.
- Each is sent only when it changes, never its starting state. A Mac
  without a battery never sends `battery`.
- Swift (`HostEventSource`) looks for changes on the locale and battery
  notifications and once a second, against `DeviceState`'s values
  (`info`'s), and sends `foreground` and `background` as the app becomes
  active or not (on iPad and iPhone, as it enters the foreground or
  background).
- The cell's stream gets no cell signal, since `on` outlives the cell
  that called it. An interrupt still cancels its call in flight, so on
  `cancelled` the cell keeps the handlers, closes the stream and opens a
  new one. A change in that moment isn't replayed. Swift checks
  appearance and a Mac's battery only once a second, and a new watch
  starts from the current values, so a change to those up to about a
  second before the interrupt can be missed until the next one.
- Removing the last handler (by its function or `signal`) or a kernel
  restart (a new `hello`) closes the stream.
- If the stream fails for any other reason, as it opens or later, or a
  one-second window counts 100 `cancelled` failures, the cell removes
  every handler and writes one line to stderr. `has("on")` says
  beforehand whether the host sends events.
- No permission. On-device only: `events.watch` isn't in the remote
  subset.

## Bluetooth

`device.bluetooth` is a Bluetooth LE central over Core Bluetooth. The
app turns it on with `DeviceBridge.addBluetooth()`, which needs
`NSBluetoothAlwaysUsageDescription` in its Info.plist.

| Call | Params | Result |
| --- | --- | --- |
| `bluetooth.scan` | `{ services?, allowDuplicates? }` | a stream ("Streams" above) of `{ id, name, rssi, services, manufacturerData, serviceData }`, capacity 128. `manufacturerData` is bytes or `null`; `serviceData` maps service UUIDs to bytes |
| `bluetooth.known` | `{ ids }`: at most 64 peripheral ids | `[{ id, name }]`, the ones the system knows |
| `bluetooth.connect` | `{ id, timeout? }`: seconds, 1 to 120, 15 by default | `{ peripheral, id, name }`: `peripheral` is a handle ("Handles" above) of kind `bluetooth.peripheral`, at most 8 per kernel |
| `bluetooth.services` | `{ peripheral }` | `[{ uuid, characteristics: [{ uuid, properties }] }]`, discovered once; `properties` from `read`, `write`, `writeWithoutResponse`, `notify`, `indicate` |
| `bluetooth.read` | `{ peripheral, service, characteristic }` | the value's bytes |
| `bluetooth.write` | `{ peripheral, service, characteristic, data, withResponse? }`: `withResponse` true by default | `null`, once confirmed; at once without a response |
| `bluetooth.notify` | `{ peripheral, service, characteristic }` | a stream of the value's bytes, capacity 256 |
| `bluetooth.rssi` | `{ peripheral }` | dBm |

- UUIDs are 16-bit ("180D"), 32-bit or 128-bit; Swift checks them before
  Core Bluetooth sees them, and answers them upper-cased.
- `scan`, `known` and `connect` need the `bluetooth` permission
  (`CBManager.authorization`); the system asks when the bridge first
  makes its `CBCentralManager`. They fail `unavailable` while the radio
  is off or unsupported, and `connect` fails `timeout` when the
  peripheral doesn't answer in time.
- A handle's calls need no permission, only the handle; another kernel's
  answers as for none.
- When the peripheral goes away (or the Bluetooth system resets), its
  waiting calls fail `disconnected`, its `notify` streams end with
  `disconnected`, and its handle closes; later calls on the handle fail
  `disconnected` too. `handle.close` disconnects it: waiting calls fail
  `failed`, `notify` streams end. A cancel of `bluetooth.connect` closes
  the handle it opened, even after the answer went out.
- A write without a response waits for room in Core Bluetooth's queue,
  in order, rather than being dropped; a cancelled write with a response
  never takes another write's confirmation.
- One `CBCentralManager` per bridge. Its open scans share one system
  scan, the union of their filters, and each filters its own. Ids are
  the `CBPeripheral` identifiers, which differ from device to device.
- On-device only: none of these is in the remote subset.

## Folders

`device.folders` gives a notebook lasting access to folders the person
picked. The app turns it on with `DeviceBridge.addFolders()`; a Settings
screen lists and revokes grants with its own `FolderGrants()`, which
shares the bridge's store.

| Call | Params | Result |
| --- | --- | --- |
| `folders.pick` | `{ write? }`: false by default | `{ id, name, writable }`, or `null` when the person cancelled. A dialog ("Dialogs" below): it queues with the others and a cancel closes it |
| `folders.list` | `{}` | `[{ id, name, writable }]`, the notebook's grants in the order they were picked |
| `folders.entries` | `{ folder, path? }`: the folder itself without `path` | `[{ name, kind, size?, modified? }]` sorted by name; `kind` is `file`, `directory` or `link` (a symlink, without a size), `modified` ISO 8601 |
| `folders.read` | `{ folder, path }` | the file's bytes, at most 16 MiB |
| `folders.write` | `{ folder, path, data }` | `null` once written; makes the directories on the way, and replaces a symlink at `path` rather than following it |
| `folders.remove` | `{ folder, path }` | `null`; a file, a symlink (not its target) or an empty directory only |

- No permission and no ledger prompt: the system folder picker is the
  consent, as for `files.pick`. It says what the notebook may do: on the
  Mac the panel's message and button ("Allow Reading" or "Allow
  Changes"); on iOS a write pick first shows an alert saying the notebook
  may change and delete files, then the picker. A grant is a bookmark kept per notebook
  path (`UserDefaultsFolderStore`); `notebookMoved` carries it. Picking a
  folder the notebook already has replaces that grant and keeps its id.
  A grant also holds the notebook's file stamp, as a ledger answer does
  (see Permissions below), and is forgotten when something other than the
  app's server changes that file; its calls then fail `denied`. The stamp
  is read before the picker shows, and a pick of a notebook whose file was
  changed by something else meanwhile fails `failed` and keeps nothing.
- Every call needs the notebook (`setNotebook`); without it, or for a
  grant another notebook holds or one revoked, it fails `denied`.
  `write` and `remove` on a grant picked without `write: true` fail
  `denied`.
- `path` is relative to the folder. An absolute path, a `..`, or a path
  whose symlinks resolve outside the folder fails `denied`; so does
  removing the folder itself. `write` and `remove` resolve every
  component but the last, so they act on a link, not on what it points to.
- Each call resolves the bookmark off the main thread, without UI or
  mounting a volume: a stale one is made again; one whose data can't be
  read is dropped and the call fails `unavailable`; a folder that can't
  be reached now (a drive or share not connected, a file provider not
  ready, the folder moved away) fails `unavailable` and keeps its grant,
  for Settings to revoke.
- Reads and writes are coordinated (`NSFileCoordinator`), so an iCloud
  Drive file that isn't downloaded comes down on `read`; `entries` lists
  it by its own name, without a size, and `remove` deletes it. Only an
  item iCloud reports as ubiquitous is taken for a placeholder; another
  `.name.icloud` file lists as itself.
- A grant's bookmark keeps its kind when it is made again: a
  security-scoped one is never replaced by a plain one.
- A `Folder` is not a handle ("Handles" above): it outlives the kernel,
  so there is nothing to close.
- On-device only: none of these is in the remote subset.

## Secrets

`device.secrets` keeps one shared set of named secrets, such as API
tokens, in the system keychain on this device, with access granted per
notebook and per name through the ledger ([secrets.md](secrets.md)).
Each credential is stored once under its name; notebooks that need the
same credential share it by asking for the same name. The app turns it
on with `DeviceBridge.addSecrets()`, and Settings › Device lists each
secret with the notebooks that may read or change it, when each last
read it, and Add / Change Value / Show Value (after device owner
authentication) / Delete / Delete Unused controls through `SharedSecrets`.

| Call | Params | Result |
| --- | --- | --- |
| `secrets.get` | `{ name }` | the value, or `null` when no secret has that name |
| `secrets.set` | `{ name, value }` | `null` once replaced; fails `failed` when no secret has that name |
| `secrets.delete` | `{ name }` | `true`, or `false` when no secret had that name |
| `secrets.list` | `{}` | sorted names of existing secrets this notebook has a kept read grant for |

- **Names and values.** A name is 1 to 64 ASCII letters, digits, `.`,
  `_` or `-` (`/^[A-Za-z0-9._-]{1,64}$/`), matched without regard to
  case: `"GitHub"` and `"github"` are one secret. Both the TypeScript
  client and the host check names and values before any prompt and fail
  `failed` on anything else. TypeScript forwards `name` with its caller
  casing so the host can keep the first spelling for the keychain label
  while lowercasing it for matching, the keychain account, and ledger
  capabilities. Values are strings up to 64 KiB as UTF-8. The bridge
  never logs a value or puts one in an error message.
- **Per-name ledger capabilities.** Namespace `secrets`, with no system
  permission: the ledger is the only consent. The bridge keys each
  named call with `setLedgerCapability` using the lowercase name, as
  `shortcuts.run` keys by `shortcuts:<name>`:
  - `secrets:<name>` — read (`secrets.get`). The prompt runs before the
    keychain lookup, so a notebook learns nothing about which names
    exist without a yes. When the name isn't saved and the call came
    from a window, the prompt offers a secure text field ("Enter it
    now"): the person enters the value, it is saved under that name,
    read access is granted once the save succeeds, and `get` returns the
    value.
  - `secrets.set:<name>` — replace (`secrets.set`). Separate from read
    access; replaces an existing secret's value for every notebook that
    reads it. The prompt names the notebooks that read it and offers
    Allow Once, Always Allow (for unattended token refreshes), and Don't
    Allow. Only the person creates names (in Settings or `get`'s "enter
    it now" prompt): in a window, calling `set` for a name that isn't
    saved fails `failed`
    (`no secret named “<name>”: add it in Settings › Device`) before any
    prompt, preventing name squatting.
  - `secrets.delete:<name>` — delete (`secrets.delete`). Removes the
    keychain item for every notebook, revokes kept `"always"` grants for
    `secrets:<name>` and `secrets.set:<name>` across all notebooks
    (leaving `"deny"` answers intact so re-adding the name later grants
    no access), and returns whether there was one. Uses its own
    capability so refusing a delete doesn't keep a deny on
    `secrets.set:<name>`. Its prompt offers Allow Once and Don't Allow,
    where Don't Allow answers `nil` to the ledger (refusing this call
    only and keeping nothing), so delete is never kept and always asks.
  - All three capabilities are narrower than `secrets`: a kept `"deny"`
    for `secrets` refuses every name (including `secrets.list`, which
    fails `denied`), and a kept `"always"` for `secrets` lets none
    through.
- **`secrets.list` and declarations.** `secrets.list` returns, sorted,
  the names this notebook has a kept read `"always"` (`secrets:<name>`)
  for that currently exist in the keychain; it never prompts and never
  reveals other names. `secrets.requestAuthorization` asks nothing (no
  single answer to keep, as for `shortcuts`). A notebook can declare
  `secrets:<name>` entries in `metadata.ganymede.device` (for example
  `["secrets:github"]`), which `DeviceBridge.undecided` lets through so
  the app asks for read access at open; a bare `"secrets"` declaration
  asks nothing.
- **Ledger rows and file stamps.** Access is stored as ordinary ledger
  rows `(notebook path, secrets:<name>)` and `(notebook path,
  secrets.set:<name>)` with file stamps (`FileStamp`: size, mtime,
  inode). When the notebook file changes outside the app (or is gone
  while its directory is accessible), its grants drop and the next call
  asks again; the keychain item itself stays. Renaming or moving a
  notebook inside the app moves its ledger rows and read-time keys
  through `notebookMoved` without touching the keychain (no
  pending-rename machinery is needed).
- **Keychain layout and index.** `KeychainSecretStore` stores one
  generic password per name; all `SecItem*` calls run off the main actor
  on a shared serial background queue (`SecretStore` and
  `SharedSecrets`'s store methods are asynchronous, and `SharedSecrets`
  serializes operations per `gateKey` across instances — including
  separate `UserDefaults(suiteName:)` handles to the same suite):
  - `kSecAttrService`: `ganymede.device.secrets`; `kSecAttrAccount`:
    the lowercase name; `kSecAttrLabel`: `Ganymede secret “<label>”`
    using the spelling first saved (set on `SecItemAdd`, left unchanged
    on `SecItemUpdate`).
  - `kSecAttrSynchronizable`: `false` (never synced via iCloud
    Keychain).
  - `kSecAttrAccessible`:
    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so headless runs
    can read while locked once unlocked since boot; calls before the
    first unlock fail `unavailable`.
  - On macOS, `kSecUseDataProtectionKeychain`: `true` (requires a signed
    app).
  - `kSecAttrAccessGroup`: `<team>.ganymede.device` on iOS (via
    `keychain-access-groups` on the app and each extension), and the
    team-prefixed App Group on Developer ID macOS builds (which ship
    without an embedded provisioning profile).
  - Metadata and last-read timestamps sit in the App Group UserDefaults
    suite, one key per fact (with the keychain as the source of truth):
    `ganymede.device.secrets.meta.<name>` (label, saved/changed
    timestamps, and writer notebook path or `"Settings"`) and
    `ganymede.device.secrets.read.<name>\u{1F}<notebook path>` (last-read
    date, updated at most once an hour by the app or extensions, keeping
    the later date; renamed on `notebookMoved` and deleted with the
    secret).
- **Headless runs.** A run with no window (Shortcuts' Run Script on
  Device, the share sheet, a widget refresh) has no prompter:
  - `secrets.get` answers only with a kept read `"always"` for the name,
    otherwise `denied`; a missing name with a kept `"always"` answers
    `null` (no "enter it now" path without a window).
  - `secrets.set` checks kept change `"always"` for the name *before*
    checking whether the secret exists, so an ungranted headless call
    always fails `denied` (never leaking whether a name exists); with a
    kept `"always"`, an absent name fails `failed`.
  - `secrets.delete` is never kept, so it always fails `denied`.
  - `secrets.list` behaves as in a window.
  - `hello` takes the asking owner and notebook, listing `secrets.*`
    methods in a headless run only when that notebook has a kept
    `"always"` for some `secrets:<name>` or `secrets.set:<name>`
    capability (and no kept `"deny"` for `secrets`); each call still
    checks its own name and capability.
- **Error codes and scope.** Invalid names or values, or a windowed
  `secrets.set` for an unsaved name (or headless `secrets.set` with a
  kept `"always"` whose item was removed), fail `failed` before any
  prompt. Refused or missing per-name grants, a kept `"deny"` on
  `secrets`, a missing notebook identity (`setNotebook`), or disallowed
  headless calls fail `denied`. Keychain access before first unlock
  fails `unavailable`. Aborting or interrupting a call while a prompt is
  up fails `cancelled`. On-device only: none of `secrets.*` is in the
  remote subset or the browser fallback; a remote kernel's call answers
  `unavailable` without a prompt.

## Shortcuts

`device.shortcuts.run(name, { input })` runs one of the person's
Shortcuts and answers with its output, through the Shortcuts app's
x-callback URL. The app turns it on with
`DeviceBridge.addShortcuts(ShortcutCalls(callback:))`, where `callback`
is a URL in a scheme the app handles (Ganymede uses
`ganymede://device-callback/shortcuts`), and passes every URL it is
opened with to `ShortcutCalls.handle(_:)`, which answers the ones that
are its own. Share one `ShortcutCalls` between the app's bridges.

| Call | Params | Result |
| --- | --- | --- |
| `shortcuts.run` | `{ name, input? }` | the Shortcut's output as text, or `null` when it gave none |

- The bridge opens
  `shortcuts://x-callback-url/run-shortcut?name=…&input=text&text=…`
  with `x-success`, `x-error` and `x-cancel` set to
  `<callback>/<token>/success`, `/error` and `/cancel`. The token is a
  random UUID per call, so another app can't answer a call it didn't
  see. `success` resolves with its `result`; `cancel` rejects
  `cancelled`; `error` rejects `failed` with the Shortcuts app's
  `errorMessage`.
- An interrupt rejects the call `cancelled` and stops waiting; the
  Shortcut may still run, and its late callback is ignored. If the
  Shortcuts URL can't be opened (the Shortcuts app was deleted, which
  iOS allows), the call fails `unavailable` at once. A callback never
  sent (the app was quit meanwhile) leaves the call waiting until an
  interrupt. A callback with an outcome other than `success`, `error`
  or `cancel` is ignored.
- The output comes back in a URL on the app's own scheme. Another app
  that claims the same scheme could be handed it instead: the token
  stops it forging an answer, not reading the output. Don't send
  secrets through a Shortcut's output.
- The Shortcuts app comes forward while the Shortcut runs. On iPad and
  iPhone the app's kernel stops about 30 seconds after Ganymede leaves
  the screen, so a longer Shortcut's answer has no cell to reach.
- Capability `shortcuts`, with no system permission: a Shortcut does
  whatever the person set it up to, so the ledger's prompt is the
  consent. The ledger keys each call by `shortcuts:<name>`
  (`DeviceBridge.shortcutCapability(_:)`), and the prompt names the
  Shortcut, so "Always" for one Shortcut doesn't run another. A kept
  "deny" for `shortcuts` itself refuses every Shortcut; a kept "always"
  for it lets none through. Names are 1 to 256 bytes and input text up to 64 KiB as
  UTF-8; anything else fails `failed` before the prompt.
- Not in a headless run (it brings another app forward, as a dialog
  would) and not over remote kernels.

## Vision

`device.vision` runs Apple's Vision framework (`VNRecognizeTextRequest`
and `VNDetectBarcodesRequest`) locally on image bytes the cell already
holds. The app turns it on with `DeviceBridge.addVision()`.

| Call | Params | Result |
| --- | --- | --- |
| `vision.recognizeText` | `{ image, languages?, accurate?, languageCorrection? }`: `image` is decodable bytes (`{ base64 }`, non-empty, up to 16 MiB); `languages` is a list of non-empty BCP 47 tags (automatic language detection when omitted or empty); `accurate` (`true` by default: `.accurate` vs `.fast`); `languageCorrection` (`true` by default) | `{ text, blocks }`, where `blocks` is `[{ text, confidence, box }]` in Vision's reading order and `text` is `blocks.map(b => b.text).join("\n")` |
| `vision.barcodes` | `{ image, symbologies? }`: `image` as above; `symbologies` is a list of canonical names (all supported symbologies when omitted; `[]` returns `[]` after validating the image) | `[{ payload, symbology, confidence, box }]`, or `[]` when none are found |

- **Bounding boxes.** Every `box` is `{ x, y, width, height }` normalized
  to `[0, 1]` with its origin at the **top-left** of the upright image
  (`y = 1 - rect.origin.y - rect.size.height`, clamped to `[0, 1]`),
  matching canvas and CSS coordinates. Image decoding uses ImageIO
  (`CGImageSourceCreateWithData` / `CGImageSourceCreateImageAtIndex`) and
  passes the image's EXIF `CGImagePropertyOrientation` to
  `VNImageRequestHandler`.
- **Canonical symbology names.** `symbologies` accepts and results report
  exact camelCase names matching `VNBarcodeSymbology`: `aztec`, `codabar`,
  `code39`, `code39Checksum`, `code39FullASCII`, `code39FullASCIIChecksum`,
  `code93`, `code93i`, `code128`, `dataMatrix`, `ean8`, `ean13`,
  `gs1DataBar`, `gs1DataBarExpanded`, `gs1DataBarLimited`, `i2of5`,
  `i2of5Checksum`, `itf14`, `microPDF417`, `microQR`, `msiPlessey`,
  `pdf417`, `qr`, `upce`. Any unknown name rejects `failed` instead of
  being silently ignored.
- **Execution and cancellation.** Inference runs off the main actor on a
  dedicated background queue. Cancelling a call invokes `VNRequest.cancel()`
  on the active request and guarantees the reply fires at most once.
- **Validation.** Missing, empty, oversized (`> 16 MiB`), or non-decodable
  image bytes, and options of the wrong type, reject `failed`.
- **No permission, headless allowed, on-device only.** Local compute on
  bytes the cell already holds needs no system permission and no ledger
  prompt, so it works in headless runs (Share Sheet and Shortcuts) too.
  None of its methods are in the remote subset (`deviceRemote`).

## Permissions

A namespace that needs a system (TCC) permission, such as `location`,
has the trio in TypeScript (`authorization()` in src/permission.ts) and
answers two more methods:

| Method | Params | Result |
| --- | --- | --- |
| `<namespace>.authorizationStatus` | `{}` | the status, without prompting |
| `<namespace>.requestAuthorization` | `{}` | the status after the system prompt; without one when the person was already asked |

The status is one of `notDetermined`, `denied`, `restricted`,
`authorized`, `limited`, `writeOnly` or `reducedAccuracy`. The last
three are partial grants (some contacts or photos; add-only reminders or
photos; approximate location) and count as granted.

- The namespace's other methods ask lazily: a call while the status is
  `notDetermined` shows the system prompt first, and any status short of
  a grant rejects the call `denied`. Calling `requestAuthorization()`
  first is optional. Calls that come while a prompt is up wait on that
  prompt; it shows once.
- A method's argument checks run before any prompt: a malformed call
  fails `failed` without asking (`addMethod`/`addStream` `check:`).
- A cancel (interrupt, abort) while the prompt is up rejects the call
  `cancelled` at once. The system prompt can't be closed; its answer
  still sets the status for later calls, but the cancelled call doesn't
  run.
- In Swift, `DeviceBridge.addPermission(namespace, permission)` takes a
  `Permission` wrapping the framework's status and request; methods take
  `permission: namespace` in `addMethod` (calls that answer later, with a
  cancel action) or `addStream`. Handlers throw or reply
  `DeviceCallError(code, message)` for an error with a code.
- Permissioned methods are on-device only: `support.ts` marks them
  `remote: "no"` and `browser: "no"` with a `permission` field, and the
  generated support table gains a Permission column with the first one.
  Their TSDoc names the permission ("Needs the location permission.").
- The app's own ledger (below) is checked before the system prompt.

### The ledger

Before the system prompt, the app asks the person whether this notebook
may use the capability (docs/plan.md, "Permissions" item 2). The ledger
lives in Swift (`DeviceBridge.ledger`, Ledger.swift); nothing new crosses
the wire.

- The host says which notebook each kernel runs:
  `setNotebook(path, for: owner)` when the kernel starts (`owner` is its
  `webkitHost().owner`), and `notebookMoved(from:to:)` on a rename or
  move, which carries kept answers along (replacing answers left at the
  new path). A permissioned call from a kernel with no notebook is
  denied. `release`, `dropPage()`, `dropRemote()` and `dropAll()` forget
  their kernels' notebooks, since owner numbers start over with the page:
  set the notebook again for each kernel the new page starts.
- Answers: once (this call), always, deny. "Always" and "deny" are kept,
  keyed by (notebook path, capability), in UserDefaults by default
  (`LedgerStore`). A kept "deny" rejects `denied` without the system
  prompt; so does a dismissed prompt, which keeps nothing. Ledgers on
  one store read it on each use, so an app with a bridge per window and
  a Settings screen with a ledger of its own share one set of answers;
  owners (`setNotebook`) stay per ledger. Each kept answer also holds
  the notebook's file stamp (`FileStamp`: `size:mtime-ns:inode`, the
  string the Ganymede server makes) as the app last saw it, and a read
  forgets an answer whose file no longer matches, for `always` and `deny`
  alike (a forgotten `deny` only means the next call asks). An app whose
  server reports its writes (`ganymede_server_set_write_callbacks`) records
  pending writes (`begin`), completed writes (`record`), and cancelled
  writes (`cancel`) in a `ServerWriteLog` on the server's thread, and calls
  `serverWrote(path:before:after:)` on the main actor after each completed
  write to move the stamp of the answers that were for `before` (or had
  none) to `after`; the log lets a read during the rename-to-restamp window
  keep the answer without moving it before `wrote`, and lets a read before
  `serverWrote` restamp it. A file that isn't
  there keeps its answers, so `move` can carry them. `FolderGrants` keeps
  the same stamp per grant and applies the same rules.
  `requestAuthorization()` answers `denied` when the ledger refuses, and
  `authorizationStatus()` reads `denied` for a kernel with no notebook or
  a kept deny. When the system status is already `denied` or
  `restricted`, a call fails without the app's prompt.
- The app shows the prompt through `ledgerPrompter`
  (`askPermission(capability, notebook:, id:, answer:)`). Calls for the
  same notebook and capability share one prompt. A cancel takes the call
  off it, and once no call waits, `dismissPermission(id)` closes it.
  With no prompter (headless runs: share sheet, Shortcuts), only kept
  "always" answers let a call through.
- `ledger.grants` and `ledger.revoke(notebook:capability:)` are for the
  Settings screen; a revoke applies from the next call.
- Declarations: `undecided(declared, notebook:)` takes a notebook's
  `metadata.ganymede.device` list and returns the capabilities this app
  has with no kept answer, so the app can ask when the notebook opens.
- Pickers, share and dialogs need no permission, so they never reach
  the ledger.

## Dialogs

`ui.*`, `share`, `preview`, `files.*`, `photos.pick` and `camera.capture` calls wait on a person, so Swift answers
them when the dialog closes, not when the message arrives (`DeviceBridge.respond(to:reply:)`).
Each shows on the window of the web view that sent the call, the notebook
whose cell asked, or on the key window when that isn't known. The Mac
shows a sheet; iPhone and iPad show an alert, an action sheet (a popover
with no arrow on an iPad) or a date picker sheet over that window's top
view controller.

- One dialog at a time per bridge. A second call waits for the first to
  close, in the order the calls came, rather than failing: a cell that
  asks twice in a row gets both.
- A cancel for the dialog showing closes it and answers `cancelled`; a
  cancel for one still waiting takes it off the queue. Either way the
  next waiting dialog shows, once the closed one has left the screen.
- An aborted `signal` sends the cancel. A `signal` from
  `AbortSignal.timeout()` rejects `timeout` instead of `cancelled`.
- With no window to show it on, the call fails `unavailable`.
- `share` and `preview` write their files to a fresh folder under the
  app's temporary directory, each file in a folder of its own so names
  can repeat. Quick Look's are removed when it closes; a share's ten
  minutes later, since the app it went to may read the URL after the
  sheet has gone. A file name must be plain: no slash, backslash or NUL,
  and not `.` or `..`.
- Pickers are the person's consent, so there is no permission prompt.
  A picked file is read in by value and the app keeps no access to it:
  the Mac's open panel, the iOS document picker (copying in) and the
  photo picker (which doesn't let the app into the library). The Mac
  open and save panels need the app's
  `com.apple.security.files.user-selected.read-write` entitlement; the
  photo picker shows on the window's content view controller.
- `camera.capture` is there once the app calls
  `DeviceBridge.addCameraCapture()`. It asks for the camera permission
  (the app's ledger, then the system) before it queues, and is refused
  `denied` without a grant. It then shows the system camera screen
  (`UIImagePickerController`) over the window's top view controller.
  The photo comes back as JPEG. The app needs `NSCameraUsageDescription`;
  without it the request answers the status as it is, rather than the
  system ending the app.
- The Mac's share menu can't be closed from code: a cancel answers
  `cancelled` at once and the menu stays until the person closes it.
- A kernel interrupt closes the dialog: cdp-kernel 0.7.2 or later
  aborts the cell's open host requests, which sends the cancel.

## Over a Jupyter comm (remote kernels)

Both ends are in this package: the kernel's, `connectDevice` in
`src/comm.ts` (`@tlockney/ganymede-device/remote`), and the app's,
`answerDevice` in `src/frontend.ts` (`@tlockney/ganymede-device/frontend`),
which the notebook page runs for each kernel connection and which posts
to the bridge's remote handler (below).

A kernel that isn't in the app, such as cdp-kernel on Node behind
Ganymede, reaches the app through the notebook page that shows it:

```ts
import { connectDevice } from "@tlockney/ganymede-device/remote";
const device = await connectDevice(jupyter.comm);
```

The kernel doesn't open a comm that carries calls, because a
kernel-opened comm goes to every client on the kernel and JupyterLab
closes one whose target it doesn't know, for everyone. Instead:

1. The kernel registers target `ganymede.device.v1.calls` and opens a
   comm to target `ganymede.device.v1` with `{ protocol: 1 }`: the
   announce. It comes from a cell, so its parent header carries that
   `execute_request`'s session.
2. The app answers only an announce whose session is its own: it opens a
   comm to `ganymede.device.v1.calls` whose open data is its `hello`
   reply. No other client knows that comm.
3. The kernel takes the first such comm, closes the announce, and turns
   away any other with `comm_close` `{ error: "taken" }` (`"not waiting"`
   for one that comes after the announce timed out). With no answer
   in 5 s, every call rejects `unavailable`.

Over the calls comm, the kernel sends `{ id, method, params }` and
`{ id, cancel: true }`, and the app replies `{ id, result }` or
`{ id, error: { code, message } }`: the messages Swift receives, with
binary values as `{ base64 }` as on the WebKit hop, so the app forwards
them to `DeviceBridge` unchanged. An abort rejects at once and sends the
cancel; a late reply is dropped. When the calls comm closes, calls in
flight reject `disconnected` and the next call announces again (it
rejects `disconnected` if no app answers, and calls in the next 10 s
reject at once rather than announce again).

A frontend that is killed or suspended sends no `comm_close`, so while
calls are in flight the kernel sends `{ ping: n }` every 5 s and the app
answers `{ pong: n }`. A comm that has sent nothing for two pings is
dropped as if closed. A kernel connects once per `jupyter.comm`:
`connectDevice` from a later cell reuses the link and its target.

A cell awaits the app's answer, so the kernel must read comm messages
while a cell runs: cdp-kernel 0.8.0 and later do, for comm messages a
frontend sends on a kernel subshell (JEP 91). `@jupyterlab/services`
does that by default once the kernel lists `kernel subshells`
(`commsOverSubshells`, per comm target). On an older kernel, or a
frontend that sends comms on the main shell, `connectDevice` awaited in
a cell resolves after `timeoutMs` to a device whose calls reject
`unavailable`
(tlockney/cdp-kernel#417). An interrupt doesn't cancel a call by itself;
pass `{ signal: jupyter.signal }` (cdp-kernel 0.8.0), which an interrupt
aborts, or a signal of your own.

The kernel offers only the remote subset: methods whose `remote` column
in `src/support.ts` isn't `no`, whatever the app's `hello` lists. The
app enforces the same subset on its side.

### The app's side

`answerDevice(kernel, { forward })` takes a `@jupyterlab/services`
kernel connection (`clientId`, `registerCommTarget`, `createComm`,
`statusChanged`) and a `forward` function that sends one message to the
native host and resolves with its reply. The default, `webkitForward()`,
posts to `webkit.messageHandlers.deviceRemote`.

- It registers `ganymede.device.v1` and answers an announce only when the
  announce's parent header `session` is the connection's `clientId`: a
  cell this page ran. Another client on the same kernel, such as a
  JupyterLab tab, never answers for it.
- It asks the host for `hello` and opens the calls comm with it, cut to
  the remote subset. The cell that announced is waiting, so the open
  waits for the comm's subshell (`subshellStarted`, up to 3 s, under
  the kernel's 5 s timeout) rather than go on the main shell behind that
  cell; with no subshell by then it gives up. The comm target and the
  calls comm's `onMsg` return nothing, since `@jupyterlab/services`
  holds later kernel messages (the subshell's reply, pings, cancels)
  while either's promise is pending.
- It answers `{ ping }` with `{ pong }` itself, and forwards each call
  and cancel. A call outside the remote subset fails `unavailable`
  without reaching the host. Each forwarded call gets a page-wide `id`,
  and each `answerDevice` an `owner`, as `webkitHost()` does.
- When the calls comm closes, the kernel restarts (`statusChanged`
  `restarting`, `autorestarting` or `dead`) or the page calls
  `dispose()`, it cancels what it forwarded; `dispose()` also releases
  its owner.
- `accept()`, when given, is asked on each announce and each call; false
  turns the kernel away, for a per-server mute (`ganymede-ui#1222`). An
  announce gets no answer, and a call on a link already open fails
  `unavailable` without reaching the host; the link stays open, so calls
  go through again once `accept()` is true.
- `mutedMessage`, when given, is the message such a call fails with,
  such as how to unmute (a browser page says to reload it); a generic
  one otherwise.
- `rejectPending(code, message)` answers every call forwarded and not
  yet answered with that error, and cancels each at the host, which
  closes its dialog or prompt: what a mute does to the calls waiting.

The Swift side is `DeviceBridge.registerRemote(in:_:allow:)`, a second
handler named `deviceRemote` on the notebook page's web view. That page
renders outputs too, so the handler differs from `device`:

- It takes main-frame messages only, and only those `allow` passes (the
  app checks the page's origin).
- It answers only `DeviceBridge.remoteMethods`, the rows of
  `src/support.ts` whose remote column isn't `no` (a test checks the two
  lists agree), and its `hello` lists only those.
- Its ids and owners are kept apart from the kernel page's, so a cancel
  or release from one page never touches the other's calls. They must
  be positive integers below 2^40 (the engine range, "In an embedded
  engine" below); any other fails `failed`. Dialogs from
  both share one queue: one dialog at a time.

Its `RemoteOptions` say whose window it is, and default to this device's
own, which changes nothing:

- `asker`, the app's name for the machine the page's kernels run on.
  With it, every dialog the cell raises — `ui.alert`, `ui.confirm`,
  `ui.prompt`, `ui.actionSheet`, `ui.pickDate` — carries "A cell on
  `<asker>` asks to use this device." as a line above the cell's own
  words, or as the title when the dialog has none: an action sheet with
  no message says the line only, and a date picker keeps its own title
  ("Choose a date", "Choose a time") with the line under it. Without
  it, dialogs are the cell's alone, as the kernel page's are.
- A picker, the share sheet, the save panel or the preview sheet takes
  what it read or wrote to the machine the kernel runs on, so one asks
  first: "A cell on `<asker>` asks to use this device. It wants to pick
  files." — or "to pick photos", "to save a file", "to share", "to show
  a preview" — with Continue and Cancel. Continue shows the picker or
  sheet, which answers the call. Cancel answers as cancelling it does
  (`[]`, `false`, or a dismissed preview), and nothing shows. On the
  Mac the open and save panels also carry the ask line above their file
  list. Without an asker they show as they always did.
- `confirmClipboardReads`: `clipboard.readText` and
  `clipboard.readImage` show a confirm first, "`<asker>` asks to read
  your clipboard.", with Allow and Don't Allow. Don't Allow fails the
  call `denied` (the code for a person's refusal, "Rules for the Swift
  handler" above), and
  the clipboard isn't read. A machine's window sets it, since what a
  read takes leaves this device; this device's own windows leave it
  off, as its server kernels have always read without asking.
- `host` (`RemoteHost`: a `key` and a `name`), the server the page's
  kernels run on, for a per-host mute (`ganymede-ui#1222`). With it, and
  a `RemoteMutes` list set as the bridge's `mutes`, every dialog the
  handler shows (the `ui.*` dialogs, the consent before a machine's
  sheet, the clipboard confirm) has "Mute `<name>` for This Session";
  the presenter answers it `.muted`. The call fails `unavailable`, the
  host joins the list, and every bridge on the list closes the host's
  other dialogs, showing or waiting, failing them `unavailable`. While
  the host is muted, the handler answers each of its messages but a
  cancel or release `unavailable` before anything else, `hello`
  included, so a kernel's announce gets no link. `RemoteMutes.unmute`
  answers it again. The app keeps one list for every window, in memory.

### In a browser

A notebook page in a browser has no Swift bridge, so it passes
`answerDevice` a `forward` that answers with web APIs:
`browserForward({ click, dialog })` from `src/browser.ts`
(`@tlockney/ganymede-device/browser`). Its `hello` says
`platform: "browser"` and lists what the browser has, within the remote
subset (the browser column of `src/support.ts`; a test checks the two
agree).

Most of these APIs work only right after a click (user activation), and
a kernel message isn't one. For those, the forward calls the page's
`click({ method, label, signal, detail }, run)`: the page shows a prompt
with a button ("Copy to clipboard", "Choose a file"), calls `run()` from
inside that button's click handler, and resolves with what `run()`
resolves to. `detail`, when set, is what the call carries, for the
prompt to preview: the text `clipboard.writeText` copies, or the text
(else the URL) `share` shares. It comes whole; the page truncates it.

For `ui.*` (`ui.alert`, `ui.confirm`, `ui.prompt`, `ui.actionSheet`,
`ui.pickDate`), the forward calls the page's `dialog(request)`, which
renders an accessible modal dialog over the notebook (never
`window.alert`, `window.confirm`, or `window.prompt`) and resolves with
the person's answer (`null` for a dismissed alert, prompt, action sheet
or date picker; `false` for a dismissed confirm).

- One prompt or dialog shows at a time, in the order the calls came, as
  the app's dialog queue does; a call cancelled while it waits shows none.
- A prompt the person dismisses answers as a cancel does on the device:
  `[]` for the pickers, `false` for `share` and `files.export`, and
  `cancelled` for the rest. A prompt or dialog taken down because the
  kernel sent a cancel (`signal` aborts) fails the call `cancelled`. The
  browser refusing after the click (`NotAllowedError`) fails it `denied`.
- Without `click`, the methods that need one (`browserClick` in
  `src/support.ts`) are left out of `hello`. Without `dialog`, the `ui.*`
  methods are left out of `hello` (and `browserCapabilities()` omits them
  unless `canDialog` is `true`).
- `info` has the screen, appearance and locale; no model, battery or
  `isPad` (a browser on an iPad can't tell).
- Clipboard reads and writes, `openURL` (a new tab, `noopener`; `inApp`
  is ignored), `share` (Web Share; files only where `canShare` allows),
  and the file and photo pickers (a file input; type identifiers such
  as `public.json` can't be said in `accept`, so with one any file is
  allowed) go through a click. Clipboard images are PNG only.
- `files.export` downloads the file after a click, as the app shows a
  save panel first, and answers `true` then, since a page can't tell
  whether it was saved; a dismissed prompt answers `false`.
- A dismissed file picker answers `[]` through the input's `cancel`
  event (Chrome 113, Safari 16.4, Firefox 91); in an older browser the
  call waits until the kernel cancels it. A file input can't limit how
  many files are picked, so `photos.pick` keeps the first `limit`.
- A release, or the owner's next `hello`, stops the sounds that owner
  started. At most 32 play at once per owner.
- `sound.play` plays at once when the page may autoplay, and otherwise
  asks for a click.
- `ui.*` dialogs validate their parameters before entering the queue and
  return the same wire shapes as Swift (`ui.pickDate` serializes dates as
  ISO 8601 strings via `toISOString()`).


## In an embedded engine

A JavaScript engine embedded in the app (JavaScriptCore now, jitless V8
later; docs/phase-4.md, part 1) has no web view and no `webkit` handler.
Swift installs one function in each engine context instead:

```ts
__ganymedeDevice(message: string): Promise<string>
```

It takes one of the messages above as JSON text and resolves with the
reply as JSON text; `installHostDevice(globalThis.__ganymedeDevice)` from
`src/host.ts` (`@tlockney/ganymede-device/host`) is the engine's preload,
and `hostFunctionTransport(post)` the transport under it. On the Swift
side, `bridge.engineDevice(host:)` makes an `EngineDevice` for one
context, `install(in:)` defines the function in a `JSContext`, and
`release()` stops what the context opened when it goes away.

- Each context has an owner of its own, below every page's and remote
  handler's, and the messages go to the same dispatcher, so streams,
  handles, dialogs and the ledger work unchanged. `setNotebook(_:for:)`
  takes the context's `owner`.
- Swift stamps the context's owner on every message and ignores the one
  it names, and maps the context's call ids to bridge-wide ones. So ids
  count from 1 per context, and code in one context can't cancel,
  release or read another's calls, streams or grants.
- `dropPage()` and `dropRemote()` leave engine contexts alone.
- Aborting a call (an interrupt aborts the cell's signal) sends
  `{ id, cancel: true }` and rejects at once. Bytes cross as `{ base64 }`.
  A call made once the cell's signal has aborted isn't bound to it, so
  what the interrupt sends (`stream.close`, a handle's close in a
  `finally`) still reaches Swift.
- A cancel that arrives after its call answered still closes the handle
  that call opened, for the context's latest 64 answered calls.
- Call the function, and run the context, on the main thread; a call
  from another thread fails `unavailable`.

### Headless runs

A run with no notebook on screen (the share sheet, Shortcuts, a widget)
gets `bridge.engineDevice(headless: true)`. Set its notebook, the
script's path, with `setNotebook(_:for:)` before the preload runs: the
preload's `hello` fixes `device.has()` for the whole run, so a context
with no notebook then has no permissioned method at all.
`allows(method)` says what such a context may call:

- Not a dialog, picker, `share` or `preview` (`DeviceBridge.dialogMethods`
  and the dialogs a namespace added), and no `requestAuthorization`.
- A method that needs a permission only when the ledger has a kept
  "always" for the notebook and capability, and the system has granted
  the permission.
- Everything else, such as `authorizationStatus`, the clipboard and
  sounds. `authorizationStatus` reads `denied` unless the notebook has
  a kept "always" and the system has granted the permission, since
  otherwise the namespace's calls fail and nothing can ask. `openURL`
  ignores `inApp` and hands the URL to the system.

Its `hello` lists only those methods, so `device.has()` answers
truthfully, and any other call fails `unavailable` without reaching the
ledger or a dialog. The `headless` column of `src/support.ts` says which
methods a headless run never has.

Extensions read the app's kept answers from an App Group suite (named
`group.<name>` on iOS and iPadOS, `<team>.<name>` on the Mac): pass
`PermissionLedger(store: UserDefaultsLedgerStore(defaults: suite))` and
`addFolders(FolderGrants(store: UserDefaultsFolderStore(defaults:
suite)))` in the app and in each extension, or a headless run sees no
kept answers and no folders. Only the app writes. Both stores default
to `.standard`, so an app moving to the suite copies its existing rows
across once. On the Mac a folder's bookmark is scoped to the app that
made it, so an extension gets the list but can't open the folders; that
is for the Mac extension to settle.

A permission whose status the app learns asynchronously, such as
notifications, reads `notDetermined` until it does, and a `hello`
before then leaves its methods out for the run. An extension has to
wait for it; an awaitable refresh comes with the extensions (parts 3
to 5).

### A run's input and output

A headless runner calls `engine.attachRun(input) { output in ... }`
before its preload runs (used by the share sheet and Shortcuts; widget
background refreshes run through `ScriptRunner` too, attaching an empty
`RunInput()` and ignoring `result.output`, since widgets publish via
`device.widget.update`). Its `hello` then lists `input` and `output`:

| Call | Params | Result |
| --- | --- | --- |
| `input` | `{}` | `{ text?, url?, files: [{ name, type, data }] }`: what the run was given (`{ files: [] }` in a widget background refresh). The preload reads it once, as `device.input` |
| `output` | `{ text?, url?, files: [{ name, data }] }`, at least one | `null`; Swift's `output` closure gets a `RunOutput`. A later call replaces it (ignored by widget background refreshes) |

Any context without `attachRun` (a notebook's, the page, a remote
kernel) answers both `unavailable`, and `device.input` is `null` there.
Files cross as plain `{ name, type, data }` objects: an engine without a
web view has no `File`.

## Widgets

`device.widget.update(kind, content)` publishes what a widget shows. By
default a widget shows only what a run last published; with opt-in
background refresh enabled, the widget extension can also rerun an added
notebook copy headless using `DeviceBridge.addWidgets(_:enabled:)` on a
`UserDefaultsWidgetStore(..., reloadsTimelines: false)` so a timeline
refresh doesn't trigger a recursive reload. The app turns it on with
`DeviceBridge.addWidgets(_:enabled:)`; the widget extension reads the same
`UserDefaultsWidgetStore` (on the App Group suite, with
`UserDefaultsWidgetStore.read(_:)` from its timeline provider).

| Call | Params | Result |
| --- | --- | --- |
| `widget.update` | `{ kind, content }` | `null` once stored; WidgetKit reloads the timelines (unless `reloadsTimelines: false` inside a widget refresh) |

- `kind` is 1 to 64 ASCII letters, digits, `.`, `_` or `-`. Content is
  kept per notebook and kind, newest first, 16 per notebook; `notebookMoved`
  carries it. An update with the content a widget already shows doesn't
  reload it, since WidgetKit budgets reloads; the app should still not
  update in a tight loop.
- `content`: `title` (up to 64 characters), `rows` (up to six: `{ text }`
  up to 128 characters, or `{ label?, value, unit? }` with a finite
  number and labels and units up to 32), `tint` (one of `WIDGET_TINTS`),
  `sparkline` (up to 64 finite numbers). Anything else fails `failed`.
- `enabled` is asked on every call. When it says no, the call fails
  `unavailable` and keeps nothing; the app ties it to its settings
  switch, so turning it off or on applies to kernels already running.
  `hello` lists `widget.update` whenever `addWidgets` ran, so
  `device.has` is true even while the switch is off.
- No permission. A call needs the notebook (`setNotebook`); without it,
  `denied`.
