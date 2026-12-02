## 2026-12-01, Marker for ganymede-ui's persistent menu bar helper (ganymede-ui#1092)

`tlockney/ganymede-ui#1092` replaces the in-app `MenuBarExtra` with a
persistent standalone helper (`GanymedeMenuBar.app`, managed by the
`com.ganymede-server.Ganymede.menubar` LaunchAgent) focused on the
background server, Start/Restart/Stop Server controls, Other Servers, and
Quit Menu Bar. The background server paragraph in `docs/app.md` still
describes the released in-app menu bar item, so it gets a visible
`**Unreleased in ganymede-ui.**` note (`check-unreleased.mjs` requires a
`> [!NOTE]` block in Markdown) for `ganymede-ui`'s release script to
pick up once the next app release ships.
