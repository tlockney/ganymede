# Journal view

A notebook a Claude session keeps through `ganymede mcp` reads better as a
journal than as cells. **View as Journal** shows the open notebook that
way: the toolbar in the browser, View › View as Journal in the Mac app,
the notebook's More menu on the iPad and iPhone, or the Command Palette.
**Open as Notebook** goes back to full editing, in the same live room and on the same kernel.

A notebook marked as a journal (`metadata.ganymede.journal: true`) or
containing cells an agent wrote (`metadata.ganymede.agent`) opens as a
journal; any other opens as a notebook. Your choice for a file holds until
you close the app or page, including when the file is reopened after a
Reload or a server restart, and it goes with the file when you rename or
move it.
While the journal shows, the notebook's run, insert, cell-type and edit
commands (toolbar, Command Palette and keys) are off, because they would act
on cells you can't see. It works in the browser and in the Mac, iPad and iPhone apps,
on a Ganymede server, and there is no setting for it.

The header names which view shows: a **Notebook | Journal** control beside
the title in the browser, in the Mac and iPad apps' toolbars, and in the
iPhone's header strip, shown for journals or while the journal view is
showing (basic notebooks keep **View as Journal** in View, **⋯** and the
Command Palette). On a phone-width browser it shows only in the journal view,
on a row under the status line. Picking the other part switches, keeping your
place by cell, and the ways above still work.

- **The header** comes first: the notebook's title (its metadata title, else
  the file name), then its kernel, who started it and when (the first agent
  that wrote a cell, and the earliest time an agent did), and the cell count.
  When the notebook was verified to have run from a fresh kernel
  (`metadata.ganymede.clean_run`) in an open room and its cell fingerprint
  still matches, the header also shows a **Ran from a fresh kernel** badge;
  stamps without a matching fingerprint, with an unknown version, or from a
  non-room file read are not shown as current.
- **Who wrote each cell** is in a left column: _Agent ran it_ (with its
  execution count), _Recorded step_, _Agent note_, or _Person_ for a cell
  without agent metadata, with the author and time where the cell has
  them. A cell the agent revised in place has a **rev N** chip; hover it,
  or tap it, to read the earlier sources.
- **Code is folded**, as `▸ first line · N lines`, with its outputs shown;
  click or tap to unfold. Markdown cells are rendered, with their attached
  images. Outputs render
  as in the notebook, from the cell's trust: an HTML output of a cell
  that isn't trusted is sanitized.
- **Following along**: a journal being worked on follows its end, and one
  you read opens where you were. See
  [Where it opens, and following live](#where-it-opens-and-following-live).
- **The status line** names who is in the room ("Only you are here" when
  no one else is) and how long ago someone else last changed the
  notebook; your own edits don't count. It lists the people with
  presence in the room, and the agents working through `ganymede mcp`
  that the server's rooms list names (a server older than 0.14.0
  can't say). When a cell is running, it adds "`<name>` is running cell N",
  naming whoever started the run (`execution_by`, else "Someone").

- **Writing**: the box at the bottom adds your text as a Markdown cell at
  the end (**Add Note**), or as an `@agent` request (**Ask the agent**),
  which `ganymede mcp watch` reports to the agent once the text has
  stayed the same for a few seconds. Above the buttons, a line names the
  agents in the room, or says none is. A note or request is saved in the
  notebook either way. While the notebook stays open, an agent running
  `ganymede mcp watch` on its folder is told about a request, in the room
  or not; a note, or a request after that, waits until an agent reads the
  notebook. Everything else is read-only. On a phone the box is two buttons, as
  [Writing on a phone, and requests](#writing-on-a-phone-and-requests)
  says.
- **Reconnecting…**: when a notebook's room connection drops or is
  resyncing, both the journal view and the notebook view go read-only with a
  reconnecting banner until the connection returns. On a connected machine,
  the journal view shows one banner (the notebook view's banner stands
  down). After 30 seconds without an answer, or at once when the server
  says it is shutting down, the banner reads "_machine_'s server isn't
  running. The journal is read-only until it's back." with **Retry**
  (on a connected machine; a server opened directly says "The server isn't
  running.").

  > [!NOTE]
  > **Unreleased.** Available only from a build of `main` (HEAD), not in
  > the latest release. The shutdown message needs a Ganymede server with
  > ganymede#1135, which v0.21.0 doesn't have.

## Where it opens, and following live

A journal opens where you would want it, the first of these that applies:

- At the cell you switched from, when you got here from the notebook with
  **View as Journal**. **Open as Notebook** takes the cell at the top of
  the journal back with it and makes it the active cell, so notebook,
  journal and notebook again lands on the same cell each way.
- At the end, following, when work is going on: a cell is running, or the
  server's rooms list says an agent is in the notebook's room.
- Where you stopped reading it last time, on this server (the browser or
  app keeps the last 200 such places; a rename or move carries a place
  along, and a delete drops it). The button then counts the cells added
  since you left.
- At the start, so a finished journal reads from its question down, with
  no button.

If the rooms list answers after the journal opened with an agent in the
room, and you haven't scrolled, pressed, touched or typed since, a journal
that opened at the start or at your last place starts following then (one
opened from the notebook stays where you asked). Only your own input counts
as acting, not the page's own scrolling while content above renders; until
you act, the opening cell stays put as that content settles.

While following, new cells and outputs that finish rendering keep the end in
view. Scroll up and it pauses; reaching the end again, or the button,
resumes. While paused, **N new · Follow live** shows when cells were added
since, and a plain **Follow live** when the journal is active (a cell
running, an agent in the room, or someone else added, removed or edited
cells since it opened; a kernel starting and writing the notebook's
metadata doesn't count) and nothing new has come. A finished journal read
from the start has no button.

## Writing on a phone, and requests

Below 720 px wide the box at the bottom is two full-width buttons, **Add
note** and **Ask the agent** (the agent line stays above them). Tap one and
the box opens with its field focused, a submit button (**Add note** or
**Ask the agent**) and **Cancel**. Sending, Cancel and Escape close it again; Cancel keeps what you
typed for the next time. The buttons are off while the journal
reconnects. Wider windows show the field and both buttons, as before.

A request cell shows what became of it. Right after you ask, its chip says
`request · saving…` while the room saves the notebook, then `request ·
saved`, or `request · not saved` when the server's save failed or never
answered (the request is still in the notebook; the chip is for this
session only, and a request that was open when the journal opened just says
`request`). That is the notebook saved, not the agent having read it: the
agent sends no acknowledgement yet. Once the agent answers, the chip is
**request · answered · Go to reply**, a button that scrolls to the reply
(and pauses following), or the plain `request · answered` when the reply
isn't in the notebook.

## Notifications

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

A journal can tell you when it needs you, so you don't have to watch it.

- **The agent asks you something.** On by default. When the agent writes a
  Markdown cell that ends on a question (`?`) or has a line that starts with
  an `@` mention (`@thomas can you check the units`), the app shows a
  notification with the line that asks (the last line, or the `@` line).
  Code the agent ran, steps it recorded and cells the notebook's own code
  wrote never notify, and neither does text inside a code fence. Turn it
  off with **Notify when the agent asks**, in Settings (in a browser) or in
  the journal's header.
- **The agent finishes.** Off by default, per journal: turn on **Notify when
  finished** in the journal's header. You are told when the last agent
  leaves the room, which is when its session ends.
- **Never for what you are looking at.** There is no notification while the
  journal is showing in a window that has focus and is the tab you are on,
  and none for the cells that were already there when you opened it. Each
  question notifies once.

On the Mac, iPad and iPhone the app shows the notification, and asks your
permission the first time one is shown; if you say no, or turn Ganymede off
in System Settings, none shows. Tapping a notification opens that journal,
in the window of the machine it is on (a connected machine's journals notify
too), and brings that window, and the journal's tab, to the front. If that
window has been closed, or its tab is asleep on an iPad, the tap opens
nothing: a machine's notebook can't be opened from this device's link, which
would look for the path on this device. Open the journal again from the
machine's window. "In view" is the app's word for its window: the app is
in front and the window is the key one, and the journal's tab is the
selected one. In a browser, notifications use the browser's own
permission: it asks when you turn on **Notify when the agent asks**, or when
you click **Allow notifications**, shown in the journal's header and in
Settings until the browser has been asked, and nothing shows until you allow
it. The agent leaving counts once it is gone from two checks of the
room in a row (about ten seconds), so a reconnect doesn't notify.

A journal notifies while it is open as a journal view in a window or tab of
Ganymede; one that is closed, or shown as a notebook, is not watched. On
iPhone and iPad notifications come only while Ganymede is in front: the page
is suspended in the background, so a question the agent asks then is not
told until you come back. Background delivery is
[ganymede-ui#1397](https://github.com/tlockney/ganymede-ui/issues/1397),
which also covers watching journals that are not open.
