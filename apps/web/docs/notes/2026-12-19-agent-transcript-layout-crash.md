## 2026-12-19, Agent transcript crash during layout (#1515)

The Mac app (0.22.0, macOS 27.2.1) crashed while the built-in agent built a
new notebook. AppKit threw from `_postWindowNeedsUpdateConstraints`: the
window had asked for more Update Constraints passes than it has views. The
request came from SwiftUI's `LazyLayoutViewCache.invalidateSize`, inside
`NSHostingView.layout`.

- With the bottom panel closed, the agent inspector's transcript is the
  only lazy stack on screen (the bottom panel's kernel log is another). Its
  rows change height on every streamed snapshot (Markdown, tool-call
  disclosure groups, edit cards, the approval card's `ViewThatFits`), and a
  new message or edit also scrolls to the bottom. A lazy stack that resizes a
  row while the window lays out asks for one more constraints pass each time.
- The transcript is now a plain `VStack` in its `ScrollView`, which sizes
  its rows within the one layout pass. It lays out every row on each
  snapshot, a cost a long session pays; nothing caps the transcript.
- `AgentTranscriptLayoutTests` hosts the inspector in a window and streams a
  growing reply, tool calls and edit cards while the window changes width.
  It is a smoke test, not a reproduction: on m4mini (macOS 27.0.1, Xcode 27.0)
  it passed 5 of 5 with the `LazyVStack` put back too. The crash came from a
  Mac17,3 on macOS 27.2.1 inside the full app window. The evidence for the
  fix is the backtrace, which runs from the lazy stack's size invalidation
  into AppKit's guard. A by-hand line in #1507 covers the agent creating a
  notebook with the inspector open.
- Apple's forums report the same exception from inspector panels on macOS
  26 and later ([thread 801818](https://developer.apple.com/forums/thread/801818)).
