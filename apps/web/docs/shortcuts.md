# Keyboard shortcuts

The app binds JupyterLab's notebook shortcuts plus a few of its own. To
see them in the app, press `⌥⌘/` (`Ctrl+Alt+/` on Windows and Linux),
press `H` or `?` in command mode, choose Keyboard Shortcuts in the
toolbar's ⋯ menu, or choose Help › Keyboard Shortcuts in the Mac or iPad app.
On the iPad, `⌥⌘/` is that Help item's own key, so it works with a hardware
keyboard from command mode and from a cell, and the same key closes the list.
`H` and `?` open it from command mode on the iPad too, as the other
command-mode keys (`A`, `B`, `J`, `K`, `M` and the rest) work there with a
hardware keyboard, also right after a notebook opens, before anything is
tapped. An iPad keyboard has no `Esc` key: `⌘.` is `Esc` there, as in
other iPad apps, so it leaves a cell's editor and closes the list. The
iPhone has no Help menu item, so its page keeps the key.

That opens a read-only list of every shortcut with the keys you have now,
grouped as the sheet is (Notebook, Command mode, Edit mode, App, and the
palette's File, Cell, Kernel, View, Agent and Help commands that have a
key). In the Mac and iPad apps it includes the app's menu keys too (Window
and tabs, View and the others), with the system's own (Quit, Hide, Copy
and the like) left out. Type to filter by command name or key, press `Esc`
or `⌥⌘/` again to close it, and focus goes back where it was. `⌥⌘/` works
while you edit a cell too. Customize… opens the editing view: Settings ›
Shortcuts in the Mac, iPad and iPhone apps, and the sheet in a browser.

On the iPhone, the command-mode keys work with a hardware keyboard too,
after a tap on a cell, and `⌘.` is `Esc` there as well.

Command mode is when a cell is selected but not being edited (press `Esc`
to get there); edit mode is when the cursor is in a cell (press `Enter`).
Single-letter shortcuts such as `M` (make the cell Markdown) work only in
command mode; in edit mode they type the letter. The sheet says this too,
and the ⋯ menu's Cell Type changes a cell's type with the mouse.

A button whose action has a key names it in its tooltip, as in
`Run Cell (⇧↩)`, with the key you have now. The Mac app's tabs name theirs
too (`⌘1`–`⌘8`, and `⌘9` for the last of nine or more). Collapse Code names
its key only on the active cell, which the key acts on, and a tab's × only
on the active tab. A cell's own Run button and its + Code and + Text
buttons name no key, since those keys act on the active cell.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

## Command palette

`⇧⌘P` (`Ctrl+Shift+P` on Windows and Linux) opens the command palette:
every command in the tables below that works outside a cell editor, plus
Go to Definition and Rename Symbol… (the `F12` and `F2` of a code cell,
[described here](apps-code.md#signatures-definitions-and-renames)), Format File
(for a text file whose language server can format), Find References (in a
text file), New
Notebook, Save, Rename…, Download, Publish as Web Page…, Export as
Markdown, Export as Script, Trust, Run All, Run with Parameters…, Clear
All Outputs, Interrupt, Restart, a Change Kernel entry for each kernel,
and the notebooks you opened recently. Type to filter, use `↑` and `↓` to pick, `↩` to run, and
`Esc` to close. Rename… asks for the new name in the same field. The
Command Palette… item in the toolbar's ⋯ menu opens it too (handy on a touch screen), and the
Mac app has View › Command Palette…. Firefox keeps `Ctrl+Shift+P` (`⇧⌘P`)
for a private window, so there use the menu item or rebind the
palette in the Shortcuts sheet. In the Mac app the menu's `⇧⌘P` stays as
it is when you rebind it.

Expand Abbreviation, Wrap with Abbreviation… and Expand Emmet Abbreviations
with Tab are [Emmet's](apps-code.md#emmet-abbreviations).

The palette also lists commands the menus and buttons already run: Close
Notebook and Clear Recent Notebooks (when you have recents), Restart Kernel
and Run All Cells, Shut Down Kernel, Shut Down Other Kernels, Refresh Kernel
List, Go to Cell… (it asks for the cell's number, counting from 1), Search Files… (in a browser, where it opens the sidebar on its file search; the apps' sidebars
have their own), Stop Agent and New Agent
Conversation. Each is dimmed when it can't run: Close Notebook without a
notebook, Shut Down Other Kernels without other kernels running, Stop Agent
unless the built-in agent is on, set up with a key and running, New Agent
Conversation unless it is on and set up with a key, and so on, as the menus do where they have the item. Close Notebook saves first, and asks when it can't.

Over a text file open in the browser the entry is Close File. It doesn't save
by itself: with unsaved edits it asks.

In a browser the palette also has Show API Reference, which opens the
offline API reference over the notebook (see the README's sidebar notes);
the apps open it from their Reference tab and Help menu.

Show Sidebar and Hide Sidebar, and Show Inspector and Hide Inspector, open
and close the sidebar and the inspector, labelled by whatever they would do
next. In a browser they are the page's own panels, on `Ctrl+Alt+S` and
`Ctrl+Alt+0` (`⌃⌥S` and `⌃⌥0` in a browser on a Mac, iPad or iPhone), and
they work while you edit a cell too. In the Mac and iPad apps the sidebar
and inspector are the apps' own, so the palette lists the app's View
commands in their place: `⌃⌘S` and `⌥⌘0`, as the app's menus write them.
The iPhone keeps the page's inspector, so its palette keeps Show Inspector
and Hide Inspector.

Show or Hide Variables and Show or Hide Agent toggle the inspector on that
tab. With the API Reference over the notebook they close it and show the
inspector on that tab, as `⌃⌥0` does, never hiding a pane you can't see;
the palette rows then read Show Variables and Show Agent. The toolbar's ⋯
(More) menu items, Show/Hide Variables and Show/Hide Agent, do the same.

The Mac and iPad apps' View menus also have Enter Zen Mode and Exit Zen Mode
(`⌃⌘Z`), which hide the sidebar, inspector, panel and toolbar and bring them
back, and Show Toolbar and Hide Toolbar (`⌥⌘T`). The palette lists them
with those keys. See [Zen mode](apps-mac.md#zen-mode).

In the Mac and iPad apps the palette also lists the app's menu commands
(New Tab, Bigger Code Font and others) with their menu keys, dimmed when the
menu item is, and runs the menu item. The Mac lists most of its menus; the
iPad lists a subset (the tab, terminal panel, fill, code font and API
Reference commands), as the [iPad
chapter](apps-ipad-iphone.md) describes.

## On a touch screen

While you edit a cell with the on-screen keyboard (an iPhone, or an iPad
without a keyboard attached), a bar above the keyboard has Run (run and
advance, Shift+Enter by default), esc, tab, the four arrows, and the
symbols code needs most. tab, esc and the arrows do what the keys do: tab
completes or indents, esc leaves edit mode. Swipe the bar sideways for
more symbols.

> [!NOTE]
> **Unreleased.** A [text file](#in-a-text-file) has this bar too, from a
> build of `main`; in the latest release only cells have it.

The key at the end of the bar, which stays put as the others swipe, hides
the keyboard: it leaves edit mode. In the iPhone app, while a cell is
edited with the on-screen keyboard, only the navigation bar is above the
notebook and only this bar is between it and the keyboard: the header
strip, the bottom bar and the system's arrows and checkmark are hidden,
and Hide keyboard brings the first two back. Other text fields keep them.

In the iPhone app, going to a cell (Next, Previous, the outline or go to
cell) selects it and scrolls it to the top without starting to edit it, so
the keyboard stays down, or closes if it was up. Tap the code to edit it,
or press Return on a hardware keyboard.

After tab, the bar has modifier keys: ⌃ ⌥ ⌘ on an iPhone or iPad, ctrl
and alt elsewhere. Tap one to latch it (it shows pressed) and tap it again
to release it; several can be latched. The next key on the bar goes with
them as a chord, and then they release. On an iPhone or iPad, a key you
type on the on-screen keyboard goes with them too, including Return and
delete. For example, tap ⌥ and ⌘, then `/`, to open Keyboard Shortcuts from
a cell. The page's shortcuts and the editor's respond to the chord, but
the system's own do not: ⌘C, ⌘X and ⌘V don't copy, cut or paste, and ⌥
doesn't type its special characters. Use the on-screen keyboard's own
menus for those. Run and esc act as usual and release them, and so do
text the keyboard composes or replaces (autocorrect, a suggestion, a
character with no key of its own such as `é`), a key the bar can't send
and the bar hiding, the active cell changing, or leaving edit mode. On
other platforms, don't count on a typed letter going with ctrl or alt:
Android keyboards compose text, which releases them. On the iPhone the
page now uses ⌘ for its keys, as it does on a Mac and iPad, so a
hardware keyboard's ⌘ works there too.

On a touch screen, code in cells is 16 pixels, larger than elsewhere, so
that iOS doesn't zoom in when you start editing a cell.

## In a text file

A text file open in the page has the Save and Find keys above, as you have
them set, with the editor's own for the rest: `⌘Z` / `Ctrl+Z` undoes,
`⌘D` / `Ctrl+D` adds the next match of the selection as another cursor, and
`⌘`-click / `Ctrl`-click adds a cursor. `Tab` indents. To move the focus out
of the editor with the keyboard, press `Esc`, then `Tab`.

After an [Emmet abbreviation](apps-code.md#emmet-abbreviations) in HTML, CSS
or JSX, in a text file or a code cell, `Tab` expands it.

With a [language server](apps-code.md#language-servers-in-text-files) for the
file, `⌘`-click / `Ctrl`-click and `F12` go to the definition, `F2` renames,
`⇧F12` / `Shift+F12` lists the references, `⌥⇧F` / `Alt+Shift+F` formats the
file or the selection, and `Tab` after some text completes it.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

While you edit a text file with the on-screen keyboard, the
[bar of keys](#on-a-touch-screen) shows above the keyboard too, without Run,
and the cursor stays above it. esc is the Escape key: it closes completions.
tab does what `Tab` does, after esc too, rather than move the focus out of the
editor. The key at the end hides the keyboard. The find and replace fields and a read-only file show no
bar, and neither does a hardware keyboard. In the iPhone app the system's
arrows and checkmark are hidden while the bar shows.

## Changing a shortcut

Every shortcut can be rebound in the same sheet. On a row, + records a
keystroke to add, × removes a binding, and Reset puts the row's defaults
back; Reset All clears every change. Outside command mode, a single
character (with or without Shift) types into the cell, so the sheet asks
for ⌘, ⌃ or ⌥ (Ctrl or Alt elsewhere) with it, and it refuses a binding
another shortcut already has where both could fire.

The field above the list searches it by command name, group or key (`⌘S` or
`cmd+s`; `ctrl+s` on Windows and Linux). A modifier's name alone (`option`)
finds every key with it. A row you change stays listed until you change the
search, even when it no longer matches. Reset All is hidden during a search,
since it clears the changes to the hidden rows too. In the apps' Settings,
`Esc` clears the search.

> [!NOTE]
> **Unreleased.** The search field is available only from a build of `main`
> (HEAD), not in the latest release.

Keyboard Shortcuts is a palette command too, so its key (`⌥⌘/` to start
with) can be rebound like the others; the same key closes the list. In the
Mac app the Help menu item has no key of its own, so the page's is the only
one. In the iPad app the Help item holds the key, since a hardware key
reaches the page only while a text field is active: the key you give
Keyboard Shortcuts here becomes the Help item's key, and the page doesn't
act on it as well. As for any menu key, it is a single keystroke (not a
sequence), can't be an `F` key, and can't be Shift with a symbol or digit.
A command you already gave that key keeps it, and Keyboard Shortcuts has
none until you give it one (on the iPad the Help item has no key then, rather
than keeping `⌥⌘/`). Only the iPad's Help item takes the key this way; the
iPhone's page keeps it.

Any command in the [command palette](#command-palette) can take a key too.
The sheet lists them after the shortcuts above, in a section for each of the
palette's groups (File, Cell, Kernel, View, Agent, Help and App), with no
key until you add one (Keyboard Shortcuts, in Help, comes with `⌥⌘/`): New Notebook, New Text File…, Rename Notebook…, Run All Cells, Restart Kernel,
Export as Markdown and Export as Script (one row each), Connect to a
Server… and the rest (Settings… too, in a browser). The key runs the command, in command mode and in a cell, and shows
beside the command in the palette. It does what picking the command does:
it does nothing when the palette shows the command dimmed (Run All Cells
with no notebook open), and Rename Notebook… opens the palette on the name
field. A palette command's key needs ⌘, ⌃ or ⌥ (or a key such as `F5`)
because it works while you type, and it can't be one another shortcut
already has. In a cell, the editor's own keys (such as `Ctrl+/` for a comment or
`Alt+↑` to move a line) win over a palette command bound to the same key.
Outside the notebook's cells, in a text field such as the sidebar's search,
a palette key needs ⌘ or ⌃ on a Mac (`Ctrl`, `Alt` or ⌘ elsewhere), since
⌥ types characters there.

> [!NOTE]
> **Unreleased.** New Text File is available only from a build of `main`
> (HEAD), not in the latest release.

In the Mac and iPad apps, Settings › Shortcuts also lists the app's own
menu commands, after the palette's, in a section for each of the palette's
groups with "(app)" after its name ("View commands (app)", "Window commands
(app)", "File commands (app)"). The rows are named for what they do: Show
or Hide Inspector, Enter or Exit Zen Mode, Show or Hide Toolbar, Show or
Hide Terminal Panel, Bigger Code Font, New Tab, Close, Select Next Tab,
Open…, Open Folder…, and the rest of those menus' commands. A key you add
there becomes the menu item's key, shown in the menu and beside the command
in the palette, and works wherever the window is. A menu item has one key:
remove its key to choose another, and Reset puts the menu's own back. The
key can't be a bare letter, an `F` key, or Shift with a symbol or digit
(the menu matches the character Shift types), and the sheet refuses one that
a notebook shortcut or another menu command has. The system's items
(Show/Hide Sidebar, Settings…) have no row, since the app doesn't draw
them, and neither do the menu keys that stay fixed (⌘N New Notebook,
⌘1–⌘9 Select Tab, ⌘. Interrupt, the sidebar's ⌥⌘1–⌥⌘7, Find on ⌥⌘4 and ⇧⌘F,
the Edit menu's ⌘C, ⌘V, ⌘X, ⌘Z, ⇧⌘Z and ⌘A, and, on the Mac, the system's
⌘Q Quit, ⌘H Hide, ⌥⌘H Hide Others, ⌘M Minimize and ⌃⌘F Enter Full Screen,
⌘F for Edit > Find…, and ⇧⌘P Command Palette…), but their keys count as taken.

A key you give a notebook command, such as Run All Cells, runs it but does
not yet show in the Cell menu.

Changes are kept in the browser's local storage (`ganymede-ui:shortcuts`),
so they belong to one browser and one origin: the same app served from
another address starts with the defaults. The Mac and iPad apps keep their
origin across launches, so changes there last.

## Defaults

<!-- shortcuts:start -->

### Notebook

| Action                 | Mac   | Windows, Linux |
| ---------------------- | ----- | -------------- |
| Run cell, select below | `⇧↩`  | `Shift+Enter`  |
| Run cell               | `⌘↩`  | `Ctrl+Enter`   |
| Run cell, insert below | `⌥↩`  | `Alt+Enter`    |
| Find                   | `⌘F`  | `Ctrl+F`       |
| Find next              | `⌘G`  | `Ctrl+G`       |
| Find previous          | `⌘⇧G` | `Ctrl+Shift+G` |

### Command mode

| Action                  | Mac        | Windows, Linux          |
| ----------------------- | ---------- | ----------------------- |
| Edit cell               | `↩`        | `Enter`                 |
| Select cell above       | `↑`, `K`   | `Up`, `K`               |
| Select cell below       | `↓`, `J`   | `Down`, `J`             |
| Extend selection above  | `⇧↑`, `⇧K` | `Shift+Up`, `Shift+K`   |
| Extend selection below  | `⇧↓`, `⇧J` | `Shift+Down`, `Shift+J` |
| Select all cells        | `⌘A`       | `Ctrl+A`                |
| Insert cell above       | `A`        | `A`                     |
| Insert cell below       | `B`        | `B`                     |
| Delete cells            | `D` `D`    | `D` `D`                 |
| Cut cells               | `X`        | `X`                     |
| Copy cells              | `C`        | `C`                     |
| Paste cells below       | `V`        | `V`                     |
| Undo cell operation     | `Z`        | `Z`                     |
| Redo cell operation     | `⇧Z`       | `Shift+Z`               |
| Move cells up           | `⌃⇧↑`      | `Ctrl+Shift+Up`         |
| Move cells down         | `⌃⇧↓`      | `Ctrl+Shift+Down`       |
| Change to code          | `Y`        | `Y`                     |
| Change to Markdown      | `M`        | `M`                     |
| Change to raw           | `R`        | `R`                     |
| Collapse code           | `⌘⌥[`      | `Ctrl+Alt+[`            |
| Expand code             | `⌘⌥]`      | `Ctrl+Alt+]`            |
| Collapse all code       | `⌘⌥⇧[`     | `Ctrl+Alt+Shift+[`      |
| Expand all code         | `⌘⌥⇧]`     | `Ctrl+Alt+Shift+]`      |
| Show keyboard shortcuts | `H`, `⇧/`  | `H`, `Shift+/`          |

### Edit mode

| Action                        | Mac         | Windows, Linux  |
| ----------------------------- | ----------- | --------------- |
| Leave the cell (command mode) | `Esc`, `⌃M` | `Esc`, `Ctrl+M` |
| Complete                      | `⇥`         | `Tab`           |
| Show documentation            | `⇧⇥`        | `Shift+Tab`     |
| Go to Definition              | `F12`       | `F12`           |
| Rename Symbol…                | `F2`        | `F2`            |

### App

| Action           | Mac    | Windows, Linux |
| ---------------- | ------ | -------------- |
| Save             | `⌘S`   | `Ctrl+S`       |
| Format File      | `⌥⇧F`  | `Alt+Shift+F`  |
| Find References  | `⇧F12` | `Shift+F12`    |
| Command palette  | `⌘⇧P`  | `Ctrl+Shift+P` |
| Toggle Sidebar   | `⌃⌥S`  | `Ctrl+Alt+S`   |
| Toggle Inspector | `⌃⌥0`  | `Ctrl+Alt+0`   |

<!-- shortcuts:end -->

Show keyboard shortcuts in command mode is `H` or `⇧/` (`?`); `⇧/` steps
aside when you already gave it to another command. On the iPad these don't
work yet ([#1347](https://github.com/tlockney/ganymede-ui/issues/1347)): use
`⌥⌘/` or Help › Keyboard Shortcuts.

Toggle Sidebar is a browser's, and Toggle Inspector is a browser's and the
iPhone's: the Mac and iPad apps draw their own sidebar and inspector, and
their lists leave both rows out for the apps' commands. The iPhone's Settings ›
Shortcuts and overlay list Toggle Inspector, and its key can be changed there.

On Windows and Linux, a Ctrl+Alt key that types a character on your layout
(AltGr, as `}` on a German layout) types it and doesn't run the shortcut. On
a Cyrillic, Greek or other non-Latin layout, Ctrl+Alt on the shortcut's own
letter or digit key (`Ctrl+Alt+S` on the S key, whatever letter it types)
runs it. On Windows, left Ctrl+Alt counts as AltGr, so where the layout
types a character on AltGr with that key, the character wins: on the Greek
layout `Ctrl+Alt+0` types `°`. Rebind Toggle Inspector in the Shortcuts
sheet (Customize… in the shortcuts list) or use Show Inspector in the
command palette. A shortcut on a punctuation key, or a key that types a
combining mark, still follows the AltGr rule there.
