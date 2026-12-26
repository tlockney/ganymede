## 2026-12-24, iPad Terminal and Editor window scenes removed (#1269)

The iOS app declared `Terminal` and `Editor` `WindowGroup` scenes that
nothing opened: every `openWindow` with a `TerminalRequest` or
`EditorRequest` is in macOS code. In such a window, ⌘W would have done
nothing. Removed the two scenes and what only they used (their views, the
API reference sheet presenter and the tunnel lifecycle for them). The Mac
scenes are unchanged. The background-save tests now stand in a second main
window where they used those scenes' lifecycle.

The ⌘N fallback UI test now presses the key on the API reference tab, where
the scene has no page and only the tab commands can respond. A notebook's
tab wouldn't do: the iPad page can ask for tabs (`openTab`), so its own
`new-notebook` opens one too.
