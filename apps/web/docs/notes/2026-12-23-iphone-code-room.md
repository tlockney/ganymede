## 2026-12-23, more room for code on the iPhone (ganymede#1241)

With the keyboard up, the iPhone stacked three bars over it (the page's key
row, the app's bottom bar and the system's arrows and checkmark) and the
header strip above, so a cell got about a quarter of the screen. While a
cell is edited with the on-screen keyboard, only the navigation bar and the
key row are left, and the key row ends in Hide keyboard.

- The page says when a cell is edited (`PageState.editingCell`); the app
  says when the keyboard is up (`on-screen-keyboard`). The page's own test,
  a visible area more than 120 points shorter, could oscillate: hiding the
  bars gives the page back about 100 points, which in landscape would hide
  the key row and bring the bars back. Browsers, the iPad and older apps
  still measure.
- The app counts the keyboard as up when its frame covers more than 120
  points, so a hardware keyboard's small bar changes nothing.
- The system's form bar is a `PageWebView` override of
  `inputAccessoryView`: WebKit's content view returns its web view's
  (`WKContentViewInteraction.mm`), so no private API is needed, against what
  the 2026-11-04 entry says. It hides only with the other bars, so a
  hardware keyboard keeps it. The reload has to go to the view that has the
  keyboard, found in the view tree: an action sent to the first responder
  reaches the web view instead, whose own reload does nothing.
- Going to a cell in the iPhone app no longer focuses its editor:
  JupyterLab's `scrollToCell` ends in `cell.activate()`, which opens the
  keyboard, so the pane does the rest of it and blurs any editor. With a
  hardware keyboard the cell is selected the same way (Return edits it). The
  iPad and touch browsers still use `scrollToCell`. The page knows it is in the iPhone
  app because the app sends `on-screen-keyboard` as the page becomes ready,
  `off` when it has seen no keyboard.
- A pinch zoom hides the key row, so `editingCell` is false then, and the
  app's bars come back.
- On an iPhone Air simulator the last cell often stayed off screen: the
  caret was revealed once, when the visual viewport was already short and
  the notebook's scroller wasn't, so the scroll clamped. The key row now
  also reveals it when the scroller is resized, and leaves 72 px (about
  three lines) below it rather than 8.
- An editor's sideways `.cm-scroller` can be a few pixels taller than its
  box (33 in 30 in landscape) and was taken for the one to scroll; the
  search now starts outside the editor.
- Reloading the form bar posts keyboard notifications at once, with frames
  such as the bar's alone. Read as the keyboard going, they changed the bar
  back and froze the app, so they are ignored until the reload returns.
- The scroller lies under the browser's toolbar, so the reveal measures
  from below its `padding-top` (and the visual viewport's top). In the apps
  there is no toolbar, and that padding is 8 or 28 px of spare room.
- WebKit can give an empty line's caret no height; the line's rect, then the
  editor's, stands in. An editor too tall to fit is left alone: its end says
  nothing about the caret.
- The key row is shared, so the iPad and touch browsers also get Hide
  keyboard, the 72 px, the reveal on a resize and the one for an empty line.
  Their bars, and going to a cell, are as before.
- The form bar comes back when the cell's editing ends, not when only the
  keyboard goes. A rotation takes the keyboard away and back; restoring the
  bar and removing it again as the keyboard shows left the visual viewport
  68 points short, with the key row floating above the keyboard.
- Measured on an iPhone Air simulator (420 x 912 points), code gets 424
  points in portrait (260 before) and 130 in landscape (none before).
