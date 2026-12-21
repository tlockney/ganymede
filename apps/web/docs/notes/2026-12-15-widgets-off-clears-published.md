## 2026-12-15, turning Notebook Widgets off clears what was published (#494)

Most of #494 was already on `main`: tap to open (`WidgetState.openURL`),
the switch asked on each call (`addWidgets(enabled:)`), lock screen
families, the `.off` link to Settings › Device (`ganymede://settings?tab=device`),
deleted notebooks' entries dropped and renamed ones moved
(`WidgetCleanup`, pruned when the app returns to the foreground or Settings
› Device opens), and opt-in headless background refresh
(`WidgetRefresher`, `WidgetNotebooks`).

What was left, decided here:

- Turning the switch off now clears everything published
  (`PublishedWidgets.removeAll`, called through `WidgetCleanup.switchedOff`
  from the toggle in Settings › Device) and reloads the widget timelines.
  The background-refresh copies stay: they are setup, not published content,
  and nothing runs from them while the switch is off.
- `device.has('widget.update')` stays true while the switch is off and
  `device.widget.update` answers `unavailable`. A no-op would hide that
  nothing was kept. docs/device.md now says to catch the error.
- A background refresh that publishes after the switch went off would bring
  cleared content back, so `resolveTimeline` clears the store again when the
  switch is off after a run. The toggle's handler is
  `WidgetCleanup.switchChanged(enabled:store:reload:)` so both directions are
  tested.
