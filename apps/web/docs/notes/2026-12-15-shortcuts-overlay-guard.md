## 2026-12-15, keyboard shortcuts overlay: guard proof and ref fix (#1248)

- The Mac sidebar-focus test is not a guard. With `makeFirstResponder(web)`
  removed from `KeyboardShortcutsCommand` the test passed on CI (UI Tests run
  49608559484, `claude/project-thread-30ljaj-1248-guard`), and it still passed
  after it also typed `zen` and asserted the overlay's filter field held it
  (run 49617677999). The overlay's own DOM focus gives the web view the
  keyboard in this scenario, so the line may be redundant for the sidebar. A
  case where it matters (a terminal or inspector holding focus) is not
  reproduced. The test keeps the stricter typing assertion.
- `overlayOpenRef` in `App.tsx` was set during render, so two `show-shortcuts`
  calls before the next render both saw the old value. The open and close
  callbacks now update the ref where they set the state; a unit test sends two
  commands in one `act`.
