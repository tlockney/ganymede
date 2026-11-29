## 2026-11-28, WebKit live-Markdown redo (#940)

Routes Edit-mode undo and redo in CodeMirror editors bound to a cell's Yjs model through `sharedModel.undo()` / `sharedModel.redo()` rather than leaving them to native `contenteditable` history:

- **Shared Yjs binding helper (`src/lib/editor-setup.ts`)**: `sharedModelBinding` wraps `ybinding` (used by both notebook cells in `src/lib/jupyterlab.ts` and source view in `src/components/ExpandedView.tsx`) with case-insensitive Edit-mode `keydown` handlers for `Mod-z` (`undo`), `Mod-Shift-z`, and non-Mac `Ctrl-y` (`redo`), `preventDefault: true` semantics so WebKit never fires native `historyUndo` / `historyRedo`, a `beforeinput` guard for browser/menu/touch-bar `historyUndo` and `historyRedo` events, and `undoManager.stopCapturing()` on pointer clicks and non-mutating selection changes.
- **Tests (`src/lib/editor-setup.test.ts`, `e2e/live-markdown.spec.ts`)**: Added unit tests covering `Mod-z`, `Mod-Shift-z`, `Ctrl-y`, `beforeinput`, empty stacks, and static/dynamic read-only guards, and re-enabled the `ControlOrMeta+Shift+z` live-Markdown redo assertions on WebKit.
