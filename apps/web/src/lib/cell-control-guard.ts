import { DisposableDelegate, type IDisposable } from '@lumino/disposable';

export interface CellControlGuardOptions {
  /** Whether a `mousedown` on `target` should focus it after preventing WebKit's cell fallback. */
  shouldFocus?: (target: HTMLElement) => boolean;
  /** Optional handler invoked on capture-phase `pointerdown` for `target`. */
  onPointerDown?: (target: HTMLElement, event: PointerEvent) => void;
}

/**
 * Shields custom controls inside `.jp-Cell` from JupyterLab `Notebook`'s
 * cell selection, drag, double-click, and focus-in handlers (#813, #928).
 *
 * Preventing default on `mousedown` stops WebKit (where `<button>` is not
 * mouse-focusable) from blurring the active editor onto the ancestor
 * `.jp-Cell`, which would change `activeCellIndex` and shift compact
 * buttons before `click` dispatches. Focusing the control explicitly still
 * moves focus out of any active editor (leaving edit mode cleanly) while
 * stopping `focusin` before `Notebook` sees it.
 */
export function guardCellControl(
  node: HTMLElement,
  selector: string,
  options: CellControlGuardOptions = {},
): IDisposable {
  const { shouldFocus = () => true, onPointerDown } = options;

  const targetOf = (e: Event): HTMLElement | null =>
    (e.target as Element | null)?.closest<HTMLElement>(selector) ?? null;

  const onDown = (e: Event) => {
    const target = targetOf(e);
    if (!target) return;
    e.stopPropagation();
    if (e.type === 'mousedown') {
      e.preventDefault();
      if (shouldFocus(target) && document.activeElement !== target) {
        target.focus({ preventScroll: true });
      }
      return;
    }
    if (e.type === 'pointerdown' && onPointerDown) {
      onPointerDown(target, e as PointerEvent);
    }
  };

  const onFocus = (e: Event) => {
    if (targetOf(e)) e.stopPropagation();
  };

  node.addEventListener('mousedown', onDown, true);
  node.addEventListener('pointerdown', onDown, true);
  node.addEventListener('dblclick', onDown, true);
  node.addEventListener('focusin', onFocus, true);

  return new DisposableDelegate(() => {
    node.removeEventListener('mousedown', onDown, true);
    node.removeEventListener('pointerdown', onDown, true);
    node.removeEventListener('dblclick', onDown, true);
    node.removeEventListener('focusin', onFocus, true);
  });
}
