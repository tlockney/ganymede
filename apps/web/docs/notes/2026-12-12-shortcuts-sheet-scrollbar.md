## 2026-12-12, Shortcuts sheet + clear of the overlay scrollbar (#1328)

`shortcuts.spec.ts:25` failed in a WebKit run on an unrelated branch. First
the N keystroke never reached the recorder, then on the retry the click on
"Add a shortcut to Insert cell below" was refused for two minutes because
`.shortcuts-list` took the pointer events there. The + and × buttons sat 6px
from the list's right edge, under the macOS overlay scrollbar, which takes no
layout space and widens under the pointer; a click aimed at the + could land
on the scrollbar, and N then went to the notebook. The list now has 20px on
the right, as the variables viewer got in #1314, and the test checks the +
has 16px of room before clicking it and waits for "Type a shortcut…" before
pressing N.
