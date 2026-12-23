## 2026-12-23, Agent sessions survive a restart (#1226)

A conversation is saved in IndexedDB, one database per notebook, but the app
could fail to find it again. The causes come from reading the code; which one
was reported isn't confirmed.

**Causes.**

1. When the saved port couldn't be bound, the app saved the free port it took
   instead. IndexedDB and local storage belong to the origin, port included,
   so later launches never went back.
2. A notebook on this Mac had one key through the app's own server and another
   through the background server.
3. A renamed notebook kept a key made from its old path, so a new file there
   shared its conversation.
4. The Mac sidebar didn't tell the page of a folder rename, or of a rename of
   a notebook the window wasn't showing, and a window on the background server
   refused `file-moved`.

**Port.** The usual port stays saved. A second stable port is used only when
the usual one is taken, and any free port when both are.

**Identity.** A file of this Mac has the id the app's own server, rooted at
`/`, gives it. The Mac app sets `window.ganymedeLocalRoot` in a window on
another server of this Mac. Keys are minted when the agent first opens, and
renames move the map entry. The latest release's background-server entries are
adopted: by their path in that server's window, and on the app's own server,
which doesn't know the root, only when one entry's path, folder included, ends the file's. When
both names saved a session, the later entry in the map wins and the other
database is left alone. Entries that already share a key stay shared.

Removing a folder from the iPad app keeps its entries. The map holds 5000,
least recently opened out first, since a dropped entry can't be made again.

**Not covered.** A notebook moved in Finder or by another program while no page
sees it. A rename made through the app's own server before the notebook's
agent is opened there doesn't move a background-server entry the latest release
saved for it.

**Leftover WebKit folders.** The m4mini's per-port folders under
`WebsiteData/Default` can hold agent sessions, so they aren't safe to delete
as test leftovers.
