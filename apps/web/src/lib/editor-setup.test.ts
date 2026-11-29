import '../test/notebook-env';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { IYText } from '@jupyter/ydoc';
import { ensureSyntaxTree } from '@codemirror/language';
import { Compartment, EditorSelection, EditorState } from '@codemirror/state';
import { EditorView } from '@codemirror/view';
import { NotebookModel } from '@jupyterlab/notebook';
import { sharedModelBinding } from './editor-setup';
import {
  liveMarkdownPreview,
  resetLiveMarkdownForTests,
  setLiveMarkdownEnabled,
} from './markdown-preview';

Range.prototype.getClientRects ??= () => [] as unknown as DOMRectList;
Range.prototype.getBoundingClientRect ??= () => new DOMRect();
Element.prototype.scrollTo ??= () => {};
globalThis.requestIdleCallback ??= ((cb: () => void) =>
  setTimeout(cb, 0)) as unknown as typeof requestIdleCallback;

const cleanups: (() => void)[] = [];

function createBoundMarkdownEditor(
  options: { readOnly?: boolean; dynamicReadOnly?: Compartment } = {},
) {
  const model = new NotebookModel({ disableDocumentWideUndoRedo: true });
  model.fromJSON({
    nbformat: 4,
    nbformat_minor: 5,
    metadata: {},
    cells: [{ cell_type: 'markdown', id: 'm1', source: '', metadata: {} }],
  });
  const shared = model.cells.get(0)!.sharedModel as unknown as IYText;
  shared.clearUndoHistory();
  const host = document.createElement('div');
  document.body.append(host);
  const view = new EditorView({
    parent: host,
    state: EditorState.create({
      doc: shared.getSource(),
      extensions: [
        sharedModelBinding(shared, { readOnly: options.readOnly }),
        liveMarkdownPreview(),
        ...(options.dynamicReadOnly
          ? [options.dynamicReadOnly.of(EditorState.readOnly.of(false))]
          : []),
      ],
    }),
  });
  cleanups.push(() => {
    view.destroy();
    host.remove();
    model.dispose();
  });
  return { shared, view };
}

function pressKey(view: EditorView, init: KeyboardEventInit): KeyboardEvent {
  const event = new KeyboardEvent('keydown', { bubbles: true, cancelable: true, ...init });
  view.contentDOM.dispatchEvent(event);
  return event;
}

function dispatchBeforeInput(view: EditorView, inputType: string): InputEvent {
  const event = new InputEvent('beforeinput', {
    bubbles: true,
    cancelable: true,
    inputType,
  });
  view.contentDOM.dispatchEvent(event);
  return event;
}

function syncMarkdown(view: EditorView) {
  ensureSyntaxTree(view.state, view.state.doc.length, 5000);
  view.dispatch({ selection: view.state.selection });
}

beforeEach(() => setLiveMarkdownEnabled(true));

afterEach(() => {
  while (cleanups.length > 0) {
    cleanups.pop()!();
  }
  resetLiveMarkdownForTests();
});

describe('sharedModelBinding (#940)', () => {
  it('routes Mod-z, Mod-Shift-z, and Ctrl-y through sharedModel with preventDefault', () => {
    const { shared, view } = createBoundMarkdownEditor();
    const initial = ['# Title', 'See **Europa** and *Io*', '- Callisto', 'Anchor line'].join('\n');

    view.dispatch({ changes: { from: 0, insert: initial } });
    // Moving selection or clicking starts a fresh Y.UndoManager capture group immediately.
    view.contentDOM.dispatchEvent(new Event('pointerdown', { bubbles: true }));
    view.dispatch({ selection: EditorSelection.cursor(initial.length) });
    view.dispatch({ changes: { from: initial.length, insert: ' extra' } });
    syncMarkdown(view);

    expect(shared.getSource()).toBe(`${initial} extra`);
    expect(view.dom.querySelectorAll('.cm-md-bullet')).toHaveLength(1);

    const undoKey = pressKey(view, { key: 'z', keyCode: 90, ctrlKey: true });
    expect(undoKey.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(initial);
    expect(view.state.doc.toString()).toBe(initial);
    syncMarkdown(view);
    expect(view.dom.querySelectorAll('.cm-md-bullet')).toHaveLength(1);

    const redoShiftZ = pressKey(view, { key: 'Z', keyCode: 90, ctrlKey: true, shiftKey: true });
    expect(redoShiftZ.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(`${initial} extra`);
    expect(view.state.doc.toString()).toBe(`${initial} extra`);
    syncMarkdown(view);
    expect(view.dom.querySelectorAll('.cm-md-bullet')).toHaveLength(1);

    expect(pressKey(view, { key: 'z', keyCode: 90, ctrlKey: true }).defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(initial);

    // Linux Chromium dispatches lowercase 'z' when Control+Shift+z is pressed.
    const redoLowerShiftZ = pressKey(view, {
      key: 'z',
      keyCode: 90,
      ctrlKey: true,
      shiftKey: true,
    });
    expect(redoLowerShiftZ.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(`${initial} extra`);

    expect(pressKey(view, { key: 'z', keyCode: 90, ctrlKey: true }).defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(initial);

    const redoCtrlY = pressKey(view, { key: 'y', keyCode: 89, ctrlKey: true });
    expect(redoCtrlY.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe(`${initial} extra`);
  });

  it('intercepts beforeinput historyUndo and historyRedo and prevents native DOM replay', () => {
    const { shared, view } = createBoundMarkdownEditor();

    view.dispatch({ changes: { from: 0, insert: 'first' } });
    view.dispatch({ selection: EditorSelection.cursor(5) });
    view.dispatch({ changes: { from: 5, insert: ' second' } });
    expect(shared.getSource()).toBe('first second');

    const undoEvent = dispatchBeforeInput(view, 'historyUndo');
    expect(undoEvent.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe('first');

    const redoEvent = dispatchBeforeInput(view, 'historyRedo');
    expect(redoEvent.defaultPrevented).toBe(true);
    expect(shared.getSource()).toBe('first second');

    // Empty stacks still prevent native contenteditable undo/redo.
    expect(dispatchBeforeInput(view, 'historyRedo').defaultPrevented).toBe(true);
    shared.clearUndoHistory();
    expect(pressKey(view, { key: 'z', keyCode: 90, ctrlKey: true }).defaultPrevented).toBe(true);
    expect(
      pressKey(view, { key: 'Z', keyCode: 90, ctrlKey: true, shiftKey: true }).defaultPrevented,
    ).toBe(true);
  });

  it('ignores undo/redo when read-only (static or dynamic) while still preventing native replay', () => {
    const readOnlyView = createBoundMarkdownEditor({ readOnly: true });
    readOnlyView.shared.setSource('locked');
    expect(
      pressKey(readOnlyView.view, { key: 'z', keyCode: 90, ctrlKey: true }).defaultPrevented,
    ).toBe(true);
    expect(dispatchBeforeInput(readOnlyView.view, 'historyUndo').defaultPrevented).toBe(true);
    expect(readOnlyView.shared.getSource()).toBe('locked');

    const readOnlyComp = new Compartment();
    const dynamic = createBoundMarkdownEditor({ dynamicReadOnly: readOnlyComp });
    dynamic.view.dispatch({ changes: { from: 0, insert: 'draft' } });
    dynamic.view.dispatch({ effects: readOnlyComp.reconfigure(EditorState.readOnly.of(true)) });

    expect(pressKey(dynamic.view, { key: 'z', ctrlKey: true }).defaultPrevented).toBe(true);
    expect(dispatchBeforeInput(dynamic.view, 'historyUndo').defaultPrevented).toBe(true);
    expect(dynamic.shared.getSource()).toBe('draft');
  });

  it('uses Meta on Mac and leaves Cmd+y unbound', async () => {
    const platformSpy = vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
    vi.resetModules();
    try {
      const { sharedModelBinding: macBinding } = await import('./editor-setup');
      const model = new NotebookModel({ disableDocumentWideUndoRedo: true });
      model.fromJSON({
        nbformat: 4,
        nbformat_minor: 5,
        metadata: {},
        cells: [{ cell_type: 'markdown', id: 'm2', source: '', metadata: {} }],
      });
      const shared = model.cells.get(0)!.sharedModel as unknown as IYText;
      shared.clearUndoHistory();
      const host = document.createElement('div');
      document.body.append(host);
      const view = new EditorView({
        parent: host,
        state: EditorState.create({ doc: '', extensions: [macBinding(shared)] }),
      });
      cleanups.push(() => {
        view.destroy();
        host.remove();
        model.dispose();
      });

      view.dispatch({ changes: { from: 0, insert: 'one' } });
      view.contentDOM.dispatchEvent(new Event('pointerdown', { bubbles: true }));
      view.dispatch({ changes: { from: 3, insert: ' two' } });

      expect(pressKey(view, { key: 'z', metaKey: true }).defaultPrevented).toBe(true);
      expect(shared.getSource()).toBe('one');

      expect(pressKey(view, { key: 'z', metaKey: true, shiftKey: true }).defaultPrevented).toBe(
        true,
      );
      expect(shared.getSource()).toBe('one two');

      expect(pressKey(view, { key: 'y', metaKey: true }).defaultPrevented).toBe(false);
    } finally {
      platformSpy.mockRestore();
      vi.resetModules();
    }
  });

  it('ignores non-matching modifier combinations, composing keydowns, and non-history beforeinput', () => {
    const { shared, view } = createBoundMarkdownEditor();
    view.dispatch({ changes: { from: 0, insert: 'one' } });
    view.contentDOM.dispatchEvent(new Event('pointerdown', { bubbles: true }));
    view.dispatch({ changes: { from: 3, insert: ' two' } });

    expect(pressKey(view, { key: 'z', ctrlKey: true, isComposing: true }).defaultPrevented).toBe(
      false,
    );
    expect(pressKey(view, { key: 'z', ctrlKey: true, altKey: true }).defaultPrevented).toBe(false);
    expect(pressKey(view, { key: 'z', ctrlKey: true, metaKey: true }).defaultPrevented).toBe(false);
    expect(pressKey(view, { key: 'z', metaKey: true }).defaultPrevented).toBe(false);
    expect(pressKey(view, { key: 'y', ctrlKey: true, shiftKey: true }).defaultPrevented).toBe(
      false,
    );
    expect(dispatchBeforeInput(view, 'insertText').defaultPrevented).toBe(false);
    expect(shared.getSource()).toBe('one two');
  });
});
