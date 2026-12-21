## 2026-12-15, `ganymede://open?server=` opens a notebook on a connected machine (#1385)

App side of ganymede#1111: the server side (ganymede PR 1143, open when this
was written) offers `open?server=<URL>&notebook=<API
path>` links for notebooks it hosts, and the apps open them.

- `RemoteLink.swift` holds the pure parts: `RemoteServerKey.parse` (http or
  https only, host lowercase, brackets off IPv6, default port filled in,
  trailing slashes and query dropped; userinfo refused in a link, ignored
  in a saved machine's URL), `RemoteLink.apiPath` (one leading `/` dropped;
  empty, trailing `/`, `.`/`..` also as `%2e`, `\`, control characters
  refused) and `RemoteLink.match` (first machine in list order whose
  `serverURL` has the same key; remotes without a server URL never match).
- `AppURL`: `open` with `server` is `.openRemote(RemoteLink)`. The item is
  `notebook`, required with `server`; `path` with `server` is
  `badValue("link", …)` ("isn't a valid link"), never read as a disk path
  (the server's review: an old app that doesn't know `server` would
  otherwise open a `path` on the device). `folder` and `file` are ignored.
  A bad `server` is `noMachine`, a bad `notebook` is `badValue`.
- Mac (`AppURLHandler`): `RemoteLink.windowTarget(for:in:)` gives the
  machine-file `WindowTarget`; `WorkspaceTabs.openTarget` focuses an open
  tab. `OpenRequests.open(_:)` goes through the same `enqueue` as `add`, so
  a link at launch waits, is shown by the blank window and brought forward
  (#268). iPad and iPhone (`LinkOpener`, `ContentView.showMachineNotebook`):
  `MachineOpening.decide` picks the machine's place and a tab (iPad) or the
  page (iPhone).
- A `server=` link clicked in a connected machine's notebook used to be
  refused as a file on another computer; `Place.machineLink` now returns
  `.openRemote` and the window hands it to the system.
- Host normalisation reuses `ThisMacServer.normalize`; the default port and
  base path handling are the key's own (`RecentHosts.normalized` keeps a
  trailing `/` and no default port, so it doesn't fit).
- A reply `x-success` / `x-error` on the Mac tells a web page whether a
  machine uses a server; documented beside the same note for files. No match shows "No
  connected machine uses <server>. Add it in Settings › Remotes to open this
  notebook." A link never adds a machine.
- Decision: several matches pick the first in list order, since two
  machines with one address are the same server.
- Tests: `RemoteLinkTests` (each hop's pure part: the Mac's target, iPad's
  tab, iPhone's page), `AppURLTests`, `LinkOpenerTests`, `OpenRequestsTests`
  (open before and after launch, with and without a window),
  `PlaceTests`. Unit tests cover each hop; the end-to-end check in the apps
  (an XCUITest) is a follow-up. Swift can't be built in the Linux
  container, so none of it has been compiled or run.
