# Writing code

Help the apps give while you write TypeScript: type errors, signatures,
definitions and renames, the TypeScript the in-app kernel runs, and the
live Markdown preview.

## Type errors

> [!NOTE]
> Needs cdp-kernel 0.13.0 or later: an older kernel doesn't answer, and
> nothing is underlined.

Code cells of a TypeScript or JavaScript kernel underline type errors as
you type, in the Mac, iPad and iPhone apps and in the browser. Pause for
a moment after an edit and the kernel's language service checks the cell
against the cells that ran; hover a mark to see the message and its
TypeScript error number (`TS2322`). Each cell is checked with what the
cells that ran declared, so a name an earlier cell declares is not an
error, nor is importing a package no cell has run yet.

cdp-kernel's kernels answer: Node, Deno and Bun, and the in-app kernel
and the kernel in the browser, with
[the TypeScript the app ships](#typescript-in-the-in-app-kernel). Other
kernels show nothing: other languages, and a cdp-kernel started with
`--no-language-service`. A kernel that can't tell yet (TypeScript is
still loading, or the check took too long) leaves the cell's marks as
they were, and the cell is asked again a few times over the next half
minute, so the marks show once TypeScript has loaded. Marks go when the
kernel restarts or changes, and when the cell becomes Markdown or raw.

**Show or Hide Type Errors** in the Command Palette turns this on or off.
It is on by default, and the app remembers the choice; other windows of
the app follow it. There is no View menu item
for it yet.

## Signatures, definitions and renames

> [!NOTE]
> Needs cdp-kernel 0.14.0 or later: an older kernel doesn't answer, and
> none of this does anything.

Code cells of a TypeScript or JavaScript kernel get three more things from
the kernel's language service, in the Mac, iPad and iPhone apps and in the
browser:

- **Signature help.** Typing `(` or `,` inside a call shows the call's
  signature above the cursor, with the argument you are on marked and its
  documentation. It follows the cursor, and closes on Esc, when the cursor
  leaves the call, or when the cell loses focus.
- **Go to definition.** ⌘-click (Ctrl-click off the Mac) on a name, or F12
  with the cursor in it (by default; you can rebind it in the Shortcuts
  sheet), jumps to where the notebook declares it and
  selects the name there. A name declared outside the notebook, in a
  package or in the runtime, does nothing. In a code cell whose kernel
  answers, ⌘-click (Ctrl-click elsewhere) goes to the definition instead
  of adding a cursor, CodeMirror's usual meaning of it; Alt-drag still
  makes a rectangular selection. Other cells, and the other mouse
  buttons, keep the usual clicks.
- **Rename symbol.** F2 (by default; you can rebind it in the Shortcuts
  sheet) with the cursor in a name asks for the new name;
  Enter renames it, Esc cancels. The declaration and its uses change in
  every cell they are in, as one change per cell, so ⌘Z in a cell takes
  back that cell's part. A rename the kernel refuses (a keyword, a package
  export or global such as `process`, a name no cell declares, a name that
  isn't a valid name) shows the reason in a notice and changes nothing. A
  name that a later cell declares again is a separate variable: rename it
  from that cell.

**Go to Definition** and **Rename Symbol…** are also in the Command
Palette (the second asks for the name there), and in the Mac's and iPad's
Cell menu. They act on the cursor of the active cell.

These work only against a cdp-kernel that answers, the in-app kernel and
the kernel in the browser included; against another kernel, or a
cdp-kernel started with `--no-language-service`, nothing shows and the
keys do nothing. They need no setting: nothing runs
until you press a key or click. A kernel that can't tell yet (TypeScript is
still loading, or the kernel's own time budget for the request ran out)
shows no signature and moves nowhere; a rename then says the service
can't tell. A kernel that doesn't answer at all within 10 seconds is
treated as not answering: the request is dropped, and a rename does
nothing, with no notice. If a cell changes
while the kernel is answering, the answer is dropped, so a rename never
lands on text it wasn't made for.

## TypeScript in the in-app kernel

The in-app kernel (iPad, iPhone, and the Mac's in-app kernel) and the
kernel in the browser get typed completion and tooltips (declared types,
not only runtime values), [type errors](#type-errors), and
[signature help, go to definition and rename](#signatures-definitions-and-renames)
from TypeScript 6, which the app ships for them: TypeScript's own
`typescript.js` and its ES library declarations, 9.7 MB (1.8 MB
compressed). It loads in a Worker of its own the first time a notebook
asks for typed help, which takes a second or so on a Mac (not yet
measured on an iPhone); until then completion offers runtime values.
It works offline, and a browser keeps it after the first load.

What it checks against: the ES libraries and what a cell in a Worker
reaches for (`console`, timers, `fetch`, `URL` and so on), and `jupyter`'s
own types. The DOM's types aren't loaded, since cells run in a Worker. For
imported packages (`npm:`, `jsr:`, bare CDN names and HTTP(S) URLs),
cdp-kernel's language Worker (since 0.17.0) fetches declaration files over HTTP
(from `esm.sh`'s `X-TypeScript-Types` header, direct TypeScript URLs, or
the package's `package.json` on the CDN) and caches them in IndexedDB
(`cdp-kernel-types-v1`) so previously fetched packages stay typed offline;
if a package has no types or fetching fails, it falls back silently to
`any`. TypeScript 6 is the last version that runs in a web page, so syntax
or library types newer than it are unknown here, while the Mac's Node
kernels may use a newer TypeScript.

## Live Markdown preview

A Markdown cell can render as you type, the way Obsidian's live preview
does, in the Mac, iPad and iPhone apps and in the browser. Headings
(including setext underlines), bold and italic, strikethrough, inline
code, links, autolinks and bare URLs, inline images, bullet and ordered
lists, task-list checkboxes, block quotes (with hanging indents for
wrapped list and quote lines), fenced code (with language syntax
highlighting), tables, MathJax math (`$…$` and `$$…$$`), safe inline HTML
and horizontal rules show as they will read, with the Markdown that makes
them hidden. The line, element or block the cursor or selection is in
shows its raw Markdown again, so you can edit it:

- bold, italic, strikethrough, inline code, links, autolinks, inline
  images, inline HTML and inline `$…$` math show raw while the cursor
  touches them;
- a heading, list item, task box, quote line or rule shows raw while the
  cursor is on its line;
- a fenced code block, table or display `$$…$$` math block shows raw
  while the cursor touches any line of it.

The text of the cell doesn't change, so undo, copy, selection and saving
work on the Markdown as written. Running the cell gives the full render,
as before. Inline images resolve `attachment:` images from the cell and
relative paths from the notebook, while blocking unsafe URL schemes such
as `javascript:` or SVG `data:` URIs. The prose follows the Markdown font
in Settings, code the code font, and it follows dark mode.

This is an experiment, off by default. **Show or Hide Live Markdown
Preview** in the Command Palette and **View › Show/Hide Live Markdown
Preview** in the Mac app turn it on or off for every Markdown cell; the
app remembers the choice, and other windows of the app follow it.
