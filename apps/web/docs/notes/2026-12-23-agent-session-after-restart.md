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
`/`, gives it. The Mac app sets `window.ganymedeLocalRoot` in every window on
this Mac that isn't on that server, and tells every page of a place of the
renames made in its sidebar. Keys are minted when the agent first opens, and
renames move the entry. The page keeps the background server's last root,
since that server can load before the app has verified it, and its page then
isn't given one. A saved connection's isn't kept: its address can change to
another computer's under the same id.

**Late moves.** A page that is still loading runs `file-moved` late, so the
command says when the file moved and an entry says since when it has its name:
one that came later stays.

**Storage.** One local storage item per notebook (`ganymede-ui:agent-session:<id>`,
with the key and when its agent was last opened), so two web processes can't
drop each other's new entries, which a whole map rewritten would. The latest
release's map is converted on first use and removed once every entry is
stored. Only a refused write is held in memory: a missing item stays missing.
The store holds 5000, least recently opened out first, since a dropped entry
can't be made again.

**Entries of the latest release.** A window on this Mac through the background
server converts all of that server's entries to the file's id when it opens an
agent or moves files. Where both names have one, the app server's stays, since
nothing stored says which was used more; the other is kept under the old name. Nothing is matched by the end of a path, which could
give an unrelated notebook the conversation.

Removing a folder from the iPad app keeps its entries.

**Not covered.**

- A notebook moved in Finder or by another program while no page sees it.
- A rename in the Mac sidebar when no page of that server is open in any window.
- A trash in the Mac sidebar when no page of that server is open: a new notebook
  at that path shows the old conversation.
- Two notebooks the latest release already gave one key (cause 3) keep sharing it.
- A saved connection to a server of this Mac has another conversation while the
  app can't verify it, as after an update left it at another version.
- The other conversation where both names of the latest release had one: no
  window finds it.
- A dropped entry's database stays in IndexedDB, and nothing can name it.
- Trash then Put Back starts empty.
- An iPad folder removed before this update and added back after it.
- Entries the latest release saved for the background server are found by the
  app's own server only after an agent was opened, or files moved, in a
  background-server window.

**Leftover WebKit folders.** The m4mini's per-port folders under
`WebsiteData/Default` can hold agent sessions, so they aren't safe to delete
as test leftovers.
