/**
 * Shared CodeMirror registries for JupyterLab notebook cells and the
 * expanded source view (#822), kept separate from `jupyterlab.ts` so UI
 * tests that mock JupyterLab notebooks keep real syntax highlighting.
 */
import type { IYText } from '@jupyter/ydoc';
import type { Extension } from '@codemirror/state';
import { EditorView } from '@codemirror/view';
import {
  EditorExtensionRegistry,
  EditorLanguageRegistry,
  EditorThemeRegistry,
  ybinding,
  type IEditorLanguage,
} from '@jupyterlab/codemirror';
import { IS_MAC } from './shortcuts';
import { withDuckdbSql } from './sql-languages';

export const editorLanguages = new EditorLanguageRegistry();
for (const language of withDuckdbSql(EditorLanguageRegistry.getDefaultLanguages())) {
  editorLanguages.addLanguage(language);
}

export const editorThemes = new EditorThemeRegistry();
for (const theme of EditorThemeRegistry.getDefaultThemes()) {
  editorThemes.addTheme(theme);
}

/** Builds JupyterLab's default CodeMirror extension registry, optionally extended by callers. */
export function createEditorExtensions(
  configure?: (extensions: EditorExtensionRegistry) => void,
): EditorExtensionRegistry {
  const extensions = new EditorExtensionRegistry();
  for (const extension of EditorExtensionRegistry.getDefaultExtensions({ themes: editorThemes })) {
    extensions.addExtension(extension);
  }
  configure?.(extensions);
  return extensions;
}

/** Resolves a language spec by MIME type or notebook/cell language name. */
export function findEditorLanguage(mimeOrName?: string): IEditorLanguage | null {
  if (!mimeOrName) return null;
  return editorLanguages.findByMIME(mimeOrName) ?? editorLanguages.findBest(mimeOrName, false);
}

function historyActionForKeydown(event: KeyboardEvent): 'undo' | 'redo' | undefined {
  if (event.isComposing || event.altKey) return undefined;
  const mod = IS_MAC ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey;
  if (!mod) return undefined;
  const key = event.key.toLowerCase();
  // Match by event.key case-insensitively: Linux Chromium dispatches lowercase 'z'
  // with shiftKey for Ctrl+Shift+z, which CodeMirror's keymap would resolve to Ctrl-z.
  if (key === 'z') return event.shiftKey ? 'redo' : 'undo';
  if (!IS_MAC && key === 'y' && !event.shiftKey) return 'redo';
  return undefined;
}

/**
 * Binds an editor view to a cell's Yjs text and routes Edit-mode undo/redo
 * through `sharedModel` instead of letting WebKit replay native contenteditable
 * DOM across live-Markdown decorations (#940).
 */
export function sharedModelBinding(
  shared: IYText,
  options: { readOnly?: boolean } = {},
): Extension {
  const undoManager = options.readOnly ? undefined : (shared.undoManager ?? undefined);
  const runHistory = (view: EditorView, action: 'undo' | 'redo'): boolean => {
    if (view.state.readOnly || !undoManager) return false;
    return action === 'undo' ? shared.undo() : shared.redo();
  };
  return [
    ybinding({ ytext: shared.ysource, undoManager }),
    EditorView.domEventHandlers({
      keydown: (event, view) => {
        const action = historyActionForKeydown(event);
        if (!action) return false;
        event.preventDefault();
        runHistory(view, action);
        return true;
      },
      beforeinput: (event, view) => {
        if (event.inputType !== 'historyUndo' && event.inputType !== 'historyRedo') {
          return false;
        }
        event.preventDefault();
        runHistory(view, event.inputType === 'historyUndo' ? 'undo' : 'redo');
        return true;
      },
    }),
    EditorView.domEventObservers({
      pointerdown: () => {
        undoManager?.stopCapturing();
      },
    }),
    EditorView.updateListener.of(update => {
      if (undoManager && update.selectionSet && !update.docChanged) {
        undoManager.stopCapturing();
      }
    }),
  ];
}
