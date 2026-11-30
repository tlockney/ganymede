// Which methods work where: the one table the docs, `has()` tests and the
// conformance suite read, so they can't drift (docs/plan.md, "Documentation").
// `supportTable()` renders it as the Markdown table and notes in ganymede-ui's
// docs/device.md, and a test there fails when the two differ.

/**
 * Where a method works today: "yes" it ships, "planned" it doesn't yet but
 * will, "no" it can't (the platform has no such API).
 */
export type Support = "yes" | "planned" | "no";

export interface SupportRow {
  /** The call as the docs show it, without the leading `device.`. */
  call: string;
  /** What the call resolves to, for the docs. */
  returns: string;
  /** An on-device kernel in the Mac, iPad or iPhone app. */
  onDevice: Support;
  /** Shown instead of "yes" on-device when only some devices have it, such as "iPhone". */
  devices?: string;
  /** A remote kernel driven from the app: only features that need no permission. */
  remote: Support;
  /** A remote kernel driven from a browser, through web APIs. */
  browser: Support;
  /** The browser lets a page call it only after a click on a prompt the page shows. */
  browserClick?: boolean;
  /**
   * A headless run (an embedded engine with no notebook on screen: the
   * share sheet, Shortcuts, a widget). Absent means as on-device, except
   * that a permissioned method needs a kept "Always" for the notebook;
   * "no" for anything that waits for the person, such as a dialog.
   */
  headless?: Support;
  /**
   * The system permission the call needs on-device, such as "location",
   * the namespace whose trio (`authorizationStatus()`,
   * `requestAuthorization()`) covers it. A permissioned method is `no` for
   * remote kernels and browsers. None when absent.
   */
  permission?: string;
  /** Why a column is "no", or what limits it, for the docs' footnotes. */
  note?: string;
}

export const SUPPORT = {
  info: {
    call: "info()",
    returns: "platform, version, methods, and the device's current state",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    note: "A browser has no model or battery.",
  },
  "clipboard.readText": {
    call: "clipboard.readText()",
    returns: "`string`, or `null`",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "iPadOS shows its paste prompt; a browser needs a click for the Clipboard API.",
  },
  "clipboard.writeText": {
    call: "clipboard.writeText(text)",
    returns: "nothing",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "A browser needs a click for the Clipboard API.",
  },
  "clipboard.readImage": {
    call: "clipboard.readImage()",
    returns: "PNG bytes, or `null`",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "PNG. iPadOS shows its paste prompt; a browser needs a click for the Clipboard API.",
  },
  "clipboard.writeImage": {
    call: "clipboard.writeImage(image)",
    returns: "nothing",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "A browser needs a click for the Clipboard API, and takes PNG only.",
  },
  "haptics.impact": {
    call: "haptics.impact(style)",
    returns: "nothing",
    onDevice: "yes",
    devices: "iPhone",
    remote: "yes",
    browser: "no",
    note: "iPhone only: iPads and Macs have no Taptic Engine. A browser has no haptics API Safari supports.",
  },
  "haptics.notification": {
    call: "haptics.notification(type)",
    returns: "nothing",
    onDevice: "yes",
    devices: "iPhone",
    remote: "yes",
    browser: "no",
    note: "iPhone only: iPads and Macs have no Taptic Engine.",
  },
  "haptics.selection": {
    call: "haptics.selection()",
    returns: "nothing",
    onDevice: "yes",
    devices: "iPhone",
    remote: "yes",
    browser: "no",
    note: "iPhone only: iPads and Macs have no Taptic Engine.",
  },
  openURL: {
    call: "openURL(url, { inApp })",
    returns: "nothing",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "http, https and mailto only. `inApp` works on iPhone and iPad, not the Mac; a browser opens a tab after a click, and ignores `inApp`.",
  },
  "ui.alert": {
    call: "ui.alert(message, { title })",
    returns: "nothing, once closed",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
    note: "A sheet on the Mac, an alert on iPhone and iPad; a browser shows a modal dialog over the notebook.",
  },
  "ui.confirm": {
    call: "ui.confirm(message, { title, destructive, okLabel })",
    returns: "`boolean`",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
  },
  "ui.prompt": {
    call: "ui.prompt(message, { title, placeholder, defaultValue, secure })",
    returns: "`string`, or `null`",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
  },
  "ui.actionSheet": {
    call: "ui.actionSheet(title, options, { message, cancel, destructive })",
    returns: "the option's index, or `null`",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
  },
  "ui.pickDate": {
    call: "ui.pickDate({ mode, title, value, min, max })",
    returns: "`Date`, or `null`",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
  },
  share: {
    call: "share({ text, url, files })",
    returns: "`true` when sent, `false` when dismissed",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "The share sheet; `NSSharingServicePicker` on the Mac. A browser uses the Web Share API, after a click, and shares files only where it can.",
  },
  preview: {
    call: "preview(files)",
    returns: "nothing, once closed",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "no",
    note: "Quick Look, which picks the viewer from each file name's extension. A browser has no Quick Look.",
  },
  "files.pick": {
    call: "files.pick({ types, multiple })",
    returns: "`File[]`, `[]` when cancelled",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "The open panel on the Mac, the document picker on iPad and iPhone. Files are copied in; no access to where they came from is kept. A browser can't filter by a type identifier such as `public.json`, so with one it allows any file.",
  },
  "files.export": {
    call: "files.export(data, { name })",
    returns: "`true` when saved, `false` when cancelled",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "The save panel on the Mac, the document picker on iPad and iPhone. A browser downloads it after a click, and answers `true` then, since it can't tell whether it was saved.",
  },
  "sound.play": {
    call: "sound.play(data, { volume })",
    returns: "nothing, once it starts",
    onDevice: "yes",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "A browser asks for a click only until the page has had one.",
  },
  "sound.player": {
    call: "sound.player(data)",
    returns: "a `SoundPlayer`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Play, pause, stop, seek and volume; close it, or hold it with `await using`. Remote kernels and browsers: a handle wouldn't survive a disconnect.",
  },
  "photos.pick": {
    call: "photos.pick({ limit })",
    returns: "`File[]`, `[]` when cancelled",
    onDevice: "yes",
    headless: "no",
    remote: "yes",
    browser: "yes",
    browserClick: true,
    note: "The system photo picker, which needs no photo library permission. A browser shows a file picker for images, and keeps the first `limit` picked.",
  },
  "photos.save": {
    call: "photos.save(image)",
    returns: "nothing",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "photos",
    note: "Add-only access: the app may add photos, never read the library.",
  },
  "notifications.schedule": {
    call: "notifications.schedule(body, { delay, title })",
    returns: "the notification's id",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "notifications",
    note: "After `delay` seconds, even when the notebook is closed. iOS and iPadOS keep at most 64 per app.",
  },
  "notifications.pending": {
    call: "notifications.pending()",
    returns: "this notebook's `PendingNotification[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Only the calling notebook's.",
  },
  "notifications.cancel": {
    call: "notifications.cancel(id)",
    returns: "nothing",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Only the calling notebook's.",
  },
  "notifications.cancelAll": {
    call: "notifications.cancelAll()",
    returns: "nothing",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Only the calling notebook's.",
  },
  "location.current": {
    call: "location.current({ accuracy })",
    returns: "a `LocationFix`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "location",
    note: "While the app is in use only. With precise location off, within a few kilometres.",
  },
  "location.watch": {
    call: "location.watch({ accuracy })",
    returns: "a stream of `LocationFix`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "location",
    note: "Until the loop ends or the cell is interrupted; keeps the newest 16.",
  },
  "location.geocode": {
    call: "location.geocode(address)",
    returns: "`Place[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Needs the network, not the location permission.",
  },
  "location.reverseGeocode": {
    call: "location.reverseGeocode({ latitude, longitude })",
    returns: "`Place[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Needs the network, not the location permission.",
  },
  "maps.search": {
    call: "maps.search(query, { near, limit })",
    returns: "`MapPlace[]`",
    onDevice: "yes",
    headless: "yes",
    remote: "no",
    browser: "no",
    note: "MapKit local search. Needs the network, not location permission; never reads the device's location unless coordinates are passed.",
  },
  "maps.directions": {
    call: "maps.directions(from, to, { transport, alternatives })",
    returns: "`MapRoute[]`",
    onDevice: "yes",
    headless: "yes",
    remote: "no",
    browser: "no",
    note: "MapKit route calculation. Needs the network, not location permission; transit is generally supported only by `travelTime()`.",
  },
  "maps.travelTime": {
    call: "maps.travelTime(from, to, { transport })",
    returns: "a `MapTravelTime`",
    onDevice: "yes",
    headless: "yes",
    remote: "no",
    browser: "no",
    note: "MapKit ETA calculation. Needs the network, not location permission.",
  },
  "motion.watch": {
    call: "motion.watch({ interval })",
    returns: "a stream of `MotionSample`",
    onDevice: "yes",
    devices: "iPad, iPhone",
    remote: "no",
    browser: "no",
    permission: "motion",
    note: "Attitude, rotation rate, gravity and acceleration every `interval` seconds (0.01 to 1); keeps the newest 64. A Mac has no motion sensors.",
  },
  "motion.latest": {
    call: "motion.latest()",
    returns: "the newest `MotionSample`",
    onDevice: "yes",
    devices: "iPad, iPhone",
    remote: "no",
    browser: "no",
    permission: "motion",
    note: "Starts the sensors and keeps them running while calls keep coming; they stop about 10 seconds after the last.",
  },
  "contacts.search": {
    call: "contacts.search(query)",
    returns: "`Contact[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "contacts",
    note: "By name, or by email or phone number when the query is one. With limited access, only the contacts shared with the app.",
  },
  "contacts.get": {
    call: "contacts.get(id)",
    returns: "a `Contact`, or `null`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "contacts",
  },
  "contacts.all": {
    call: "contacts.all()",
    returns: "`Contact[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "contacts",
  },
  "contacts.add": {
    call: "contacts.add(contact)",
    returns: "the new contact's id",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "contacts",
    note: "To the default account; groups and accounts aren't wrapped.",
  },
  "contacts.delete": {
    call: "contacts.delete(id)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "contacts",
  },
  "camera.capture": {
    call: "camera.capture()",
    returns: "JPEG bytes, or `null` when cancelled",
    onDevice: "yes",
    headless: "no",
    devices: "iPad, iPhone",
    remote: "no",
    browser: "no",
    permission: "camera",
    note: "The system camera screen. A Mac has none in the app; a browser would need its own camera view.",
  },
  "reminders.calendars": {
    call: "reminders.calendars()",
    returns: "`ReminderCalendar[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
  },
  "reminders.list": {
    call: "reminders.list({ calendar, completed })",
    returns: "`Reminder[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
  },
  "reminders.add": {
    call: "reminders.add(reminder)",
    returns: "the new reminder's id",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
    note: "No recurrence or alarms.",
  },
  "reminders.complete": {
    call: "reminders.complete(id)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
  },
  "reminders.uncomplete": {
    call: "reminders.uncomplete(id)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
  },
  "reminders.delete": {
    call: "reminders.delete(id)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "reminders",
  },
  "calendar.calendars": {
    call: "calendar.calendars()",
    returns: "`EventCalendar[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "calendar",
  },
  "calendar.events": {
    call: "calendar.events({ start, end, calendar, limit })",
    returns: "`CalendarEvent[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "calendar",
    note: "ISO 8601 date range; EventKit returns at most four years per query. At most 1,000 events (200 by default).",
  },
  "calendar.add": {
    call: "calendar.add(event)",
    returns: "the new `CalendarEvent`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "calendar",
    note: "No recurrence, alarms or attendees.",
  },
  "calendar.update": {
    call: "calendar.update(id, patch)",
    returns: "the updated `CalendarEvent`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "calendar",
  },
  "calendar.delete": {
    call: "calendar.delete(id)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "calendar",
  },
  "bluetooth.scan": {
    call: "bluetooth.scan({ services, allowDuplicates })",
    returns: "a stream of `Advertisement`s",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "bluetooth",
    note: "Bluetooth LE only. A browser would need Web Bluetooth, which Safari doesn't have.",
  },
  "bluetooth.known": {
    call: "bluetooth.known(ids)",
    returns: "`KnownPeripheral[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "bluetooth",
  },
  "bluetooth.connect": {
    call: "bluetooth.connect(id, { timeout })",
    returns: "a `Peripheral`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "bluetooth",
    note: "Services, read, write, notify and RSSI; close it, or hold it with `await using`. At most 8 per kernel.",
  },
  "folders.pick": {
    call: "folders.pick({ write })",
    returns: "a `Folder`, or `null` when cancelled",
    onDevice: "yes",
    headless: "no",
    remote: "no",
    browser: "no",
    note: "The system folder picker, which is the consent; the folder stays the notebook's until revoked in Settings. A browser would need the File System Access API, which Safari doesn't have.",
  },
  "folders.list": {
    call: "folders.list()",
    returns: "`Folder[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "A `Folder` lists, reads, writes and removes inside the folder only; reads up to 16 MiB.",
  },
  "output": {
    call: "output({ text, url, files })",
    returns: "nothing",
    onDevice: "no",
    headless: "yes",
    remote: "no",
    browser: "no",
    note: "Hands a result back to the share sheet or Shortcuts, which also supply `device.input`; a notebook has nothing to hand a result to, and widgets publish through `device.widget.update`.",
  },
  "widget.update": {
    call: "widget.update(kind, content)",
    returns: "nothing",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Stored in the app's App Group for its widgets. By default a widget shows only what a run last published; opt-in background refresh can rerun an added notebook copy headless in the widget extension.",
  },
  "shortcuts.run": {
    call: "shortcuts.run(name, { input })",
    returns: "the Shortcut's text output, or `null`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    headless: "no",
    permission: "shortcuts",
    note: "Through the Shortcuts app, which comes forward while it runs. On iPad and iPhone the kernel stops about 30 seconds after the app leaves the screen, so keep the Shortcut short.",
  },
  "secrets.get": {
    call: "secrets.get(name)",
    returns: "the value, or `null`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "secrets",
    note: "Shared named secrets in the keychain, this device only and never synced. Read access is granted per notebook and per name (`secrets:<name>`); names are 1 to 64 ASCII letters, digits, `.`, `_` or `-`, matched case-insensitively. Headless runs answer only with a kept read grant.",
  },
  "secrets.set": {
    call: "secrets.set(name, value)",
    returns: "nothing",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "secrets",
    note: "Replaces an existing secret for every notebook that reads it; never creates a new name (only the person creates names, in Settings or `get`'s prompt). Needs separate per-name change access (`secrets.set:<name>`), which may be kept for unattended token refreshes, including headless runs. Values up to 64 KiB as UTF-8.",
  },
  "secrets.delete": {
    call: "secrets.delete(name)",
    returns: "`true`, or `false` when there was none",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "secrets",
    note: "Deletes the shared secret for every notebook. Always asks (`secrets.delete:<name>`) and is never kept, so headless runs always fail `denied`.",
  },
  "secrets.list": {
    call: "secrets.list()",
    returns: "`string[]`, names only",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    permission: "secrets",
    note: "Sorted names of existing secrets this notebook has a kept read grant for; never prompts and never lists other names. Works the same in headless runs.",
  },
  "vision.recognizeText": {
    call: "vision.recognizeText(image, { languages, accurate, languageCorrection })",
    returns: "a `VisionTextResult`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "On-device Vision OCR with top-left normalized bounding boxes; image bytes at most 16 MiB.",
  },
  "vision.barcodes": {
    call: "vision.barcodes(image, { symbologies })",
    returns: "`VisionBarcode[]`",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "On-device Vision barcode and QR detection with top-left normalized bounding boxes; image bytes at most 16 MiB.",
  },
  on: {
    call: "on(event, handler)",
    returns: "a function that removes the handler",
    onDevice: "yes",
    remote: "no",
    browser: "no",
    note: "Appearance, foreground, background, battery and locale changes; an interrupt doesn't remove a handler.",
  },
} as const satisfies Record<string, SupportRow>;

export type Method = keyof typeof SUPPORT;

export function cell(support: Support, detail?: string): string {
  if (support === "yes") return detail ?? "yes";
  return detail && support === "planned" ? `planned, ${detail}` : support;
}

export interface SupportTableOptions {
  /**
   * URL for a method's entry in the API reference, given its `SUPPORT` key
   * (such as `"clipboard.readText"`). When omitted or returning `undefined`,
   * the method is rendered without a link.
   */
  link?: (method: string) => string | undefined;
}

/**
 * SUPPORT as Markdown: a table with one row per method, then a list of the
 * notes. A list, not footnotes, so it renders where footnotes don't
 * (VitePress without a plugin). Unpadded: run Prettier on the page that
 * embeds it.
 */
export function supportTable(support: Record<string, SupportRow> = SUPPORT, options: SupportTableOptions = {}): string {
  const rows: string[] = [];
  const notes: string[] = [];
  // The Permission column shows once a method needs one.
  const permissions = Object.values(support).some((row) => row.permission);
  for (const [key, row] of Object.entries(support)) {
    const code = `\`device.${row.call}\``;
    const href = options.link?.(key);
    const method = href ? `[${code}](${href})` : code;
    const browser = cell(row.browser, row.browserClick ? "after a click" : undefined);
    const permission = permissions ? ` ${row.permission ?? "none"} |` : "";
    rows.push(`| ${method} | ${row.returns} | ${cell(row.onDevice, row.devices)} |${permission} ${cell(row.remote)} | ${browser} |`);
    if (row.note) notes.push(`- ${code}: ${row.note}`);
  }
  return [
    `| Method | Returns | In the app |${permissions ? " Permission |" : ""} Remote kernel | Browser |`,
    `| --- | --- | --- |${permissions ? " --- |" : ""} --- | --- |`,
    ...rows,
    ...(notes.length ? ["", ...notes] : []),
  ].join("\n");
}
