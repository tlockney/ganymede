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
  hardware keyboard keeps it.
- Going to a cell on a touch screen (the iPad too) no longer focuses its
  editor: JupyterLab's `scrollToCell` ends in `cell.activate()`, which opens
  the keyboard, so the pane does the rest of it and blurs any editor.
- On an iPhone Air simulator the last cell often stayed off screen: the
  caret was revealed once, when the visual viewport was already short and
  the notebook's scroller wasn't, so the scroll clamped. The key row now
  also reveals it when the scroller is resized, and leaves 72 px (about
  three lines) below it rather than 8.
- A scroller one pixel over, as an editor's sideways `.cm-scroller` can be
  from rounding, was taken for the one to scroll; it now needs more.
