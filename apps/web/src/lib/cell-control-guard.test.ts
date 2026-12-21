import { describe, expect, it, vi } from 'vitest';
import { guardCellControl } from './cell-control-guard';

describe('guardCellControl', () => {
  function setup() {
    const root = document.createElement('div');
    const editor = document.createElement('div');
    editor.tabIndex = 0;

    const cell = document.createElement('div');
    cell.className = 'jp-Cell';
    cell.tabIndex = -1;

    const button = document.createElement('button');
    button.type = 'button';
    button.dataset.gnTest = 'action';
    const icon = document.createElement('span');
    button.append(icon);

    const drag = document.createElement('button');
    drag.type = 'button';
    drag.dataset.gnTest = 'drag';
    drag.tabIndex = -1;

    cell.append(button, drag);
    root.append(editor, cell);
    document.body.append(root);
    return {
      root,
      editor,
      cell,
      button,
      icon,
      drag,
      cleanup: () => root.remove(),
    };
  }

  it('prevents default mousedown fallback, focuses the control, and shields ancestor listeners (#928)', () => {
    const { root, editor, button, icon, cleanup } = setup();
    editor.focus();
    expect(document.activeElement).toBe(editor);

    const seen = vi.fn();
    for (const type of ['mousedown', 'pointerdown', 'dblclick', 'focusin']) {
      root.addEventListener(type, seen);
    }
    const focusSpy = vi.spyOn(button, 'focus');
    const guard = guardCellControl(root, '[data-gn-test]');

    try {
      const mousedown = new MouseEvent('mousedown', { bubbles: true, cancelable: true });
      icon.dispatchEvent(mousedown);
      expect(mousedown.defaultPrevented).toBe(true);
      expect(focusSpy).toHaveBeenCalledWith({ preventScroll: true });
      expect(document.activeElement).toBe(button);

      icon.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, cancelable: true }));
      icon.dispatchEvent(new MouseEvent('dblclick', { bubbles: true, cancelable: true }));
      expect(seen).not.toHaveBeenCalled();

      // Events outside the guarded control still reach the notebook root.
      editor.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true }));
      expect(seen).toHaveBeenCalledTimes(1);
    } finally {
      guard.dispose();
      cleanup();
    }
  });

  it('respects shouldFocus and delegates pointerdown without preventing pointerdown default', () => {
    const { root, drag, cleanup } = setup();
    const onPointerDown = vi.fn();
    const focusSpy = vi.spyOn(drag, 'focus');
    const guard = guardCellControl(root, '[data-gn-test]', {
      shouldFocus: el => el.dataset.gnTest !== 'drag',
      onPointerDown,
    });

    try {
      const down = new MouseEvent('mousedown', { bubbles: true, cancelable: true });
      drag.dispatchEvent(down);
      expect(down.defaultPrevented).toBe(true);
      expect(focusSpy).not.toHaveBeenCalled();

      const pointer = new PointerEvent('pointerdown', { bubbles: true, cancelable: true });
      drag.dispatchEvent(pointer);
      expect(onPointerDown).toHaveBeenCalledWith(drag, pointer);
      expect(pointer.defaultPrevented).toBe(false);
    } finally {
      guard.dispose();
      cleanup();
    }
  });

  it('stops shielding once disposed', () => {
    const { root, button, cleanup } = setup();
    const seen = vi.fn();
    root.addEventListener('mousedown', seen);
    const guard = guardCellControl(root, '[data-gn-test]');

    try {
      guard.dispose();
      const down = new MouseEvent('mousedown', { bubbles: true, cancelable: true });
      button.dispatchEvent(down);
      expect(down.defaultPrevented).toBe(false);
      expect(seen).toHaveBeenCalledTimes(1);
    } finally {
      cleanup();
    }
  });
});
