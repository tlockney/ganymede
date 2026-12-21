/**
 * The bar of keys above the on-screen keyboard while a cell is edited
 * (#209). The keys and what they do are in `lib/keyboard-bar.ts`.
 *
 * The modifiers (#1378) are latched here: a tap toggles one, and the next
 * key, from the bar or the on-screen keyboard, goes with them and releases
 * them. They also release when the bar hides, the active cell changes or
 * the notebook leaves edit mode, so a ⌘ tapped and forgotten doesn't turn
 * the next key, in another cell or session, into a chord. A key typed that
 * the bar can't send (text the keyboard composes) types and releases too.
 */
import { useEffect, useState } from 'react';
import type { CommandRegistry } from '@lumino/commands';
import type { Notebook } from '@jupyterlab/notebook';
import {
  BAR_KEYS,
  type Mod,
  editingTarget,
  interceptTyped,
  heightWithoutKeyboard,
  keepCaretAbove,
  keyboardUp,
  pressBarKey,
  sendChord,
  takesText,
} from '../lib/keyboard-bar';
import { TOUCH_QUERY } from '../lib/useNarrow';

/** The bar's height: 36 px keys and 6 px above and below. */
const BAR_HEIGHT = 48;

/** Where the visible area ends, when the bar shows. */
function barBottom(notebook: Notebook): number | undefined {
  const viewport = window.visualViewport;
  if (!viewport || !window.matchMedia?.(TOUCH_QUERY).matches) return undefined;
  const typing = takesText(document.activeElement);
  const full = heightWithoutKeyboard(window.innerWidth, window.innerHeight, typing);
  if (!keyboardUp(viewport, full) || !editingTarget(notebook)) return undefined;
  return viewport.offsetTop + viewport.height;
}

export function KeyboardBar({
  notebook,
  commands,
}: {
  notebook: Notebook;
  commands: CommandRegistry;
}) {
  const [bottom, setBottom] = useState<number>();
  const [mods, setMods] = useState<ReadonlySet<Mod>>(new Set());

  // The bar hides: nothing stays latched for the next time.
  useEffect(() => {
    if (bottom === undefined) setMods(latched => (latched.size ? new Set() : latched));
  }, [bottom]);

  // Another cell, or no longer editing: nothing stays latched for it.
  useEffect(() => {
    const release = () => setMods(latched => (latched.size ? new Set() : latched));
    const onState = () => {
      if (notebook.mode !== 'edit') release();
    };
    notebook.activeCellChanged.connect(release);
    notebook.stateChanged.connect(onState);
    return () => {
      notebook.activeCellChanged.disconnect(release);
      notebook.stateChanged.disconnect(onState);
    };
  }, [notebook]);

  // Characters typed on the on-screen keyboard go with the latched
  // modifiers. On the window in the capture phase, which runs before the
  // notebook's own capture listener on the document, so Lumino sees the
  // chord we send and not the bare character.
  useEffect(() => {
    if (mods.size === 0) return;
    const intercept = (event: Event) => {
      const found = interceptTyped(event as KeyboardEvent & InputEvent, mods);
      if (found.action === 'ignore') return;
      // Only a key that was sent replaces the original: otherwise it types.
      if (found.action === 'chord' && sendChord(notebook, found.key, mods)) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
      setMods(new Set());
    };
    window.addEventListener('keydown', intercept, true);
    window.addEventListener('beforeinput', intercept, true);
    return () => {
      window.removeEventListener('keydown', intercept, true);
      window.removeEventListener('beforeinput', intercept, true);
    };
  }, [notebook, mods]);

  useEffect(() => {
    // Focus moves before the keyboard comes up, and the keyboard goes
    // after: both ends wait a frame for the other.
    let frame = 0;
    const update = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => setBottom(barBottom(notebook)));
    };
    const viewport = window.visualViewport;
    viewport?.addEventListener('resize', update);
    viewport?.addEventListener('scroll', update);
    document.addEventListener('focusin', update);
    document.addEventListener('focusout', update);
    notebook.stateChanged.connect(update);
    update();
    return () => {
      cancelAnimationFrame(frame);
      viewport?.removeEventListener('resize', update);
      viewport?.removeEventListener('scroll', update);
      document.removeEventListener('focusin', update);
      document.removeEventListener('focusout', update);
      notebook.stateChanged.disconnect(update);
    };
  }, [notebook]);

  // The browser keeps the caret above the keyboard, where the bar is.
  useEffect(() => {
    if (bottom === undefined) return;
    const reveal = () => {
      const target = editingTarget(notebook);
      if (target) keepCaretAbove(bottom - BAR_HEIGHT, target);
    };
    reveal();
    document.addEventListener('selectionchange', reveal);
    return () => document.removeEventListener('selectionchange', reveal);
  }, [notebook, bottom]);

  if (bottom === undefined) return null;
  return (
    <div className="keyboard-bar" role="toolbar" aria-label="Keys" style={{ top: bottom }}>
      {BAR_KEYS.map(key => (
        <button
          key={key.label}
          type="button"
          tabIndex={-1}
          className={`keyboard-bar-key ${key.kind}${'primary' in key ? ' primary' : ''}`}
          title={'title' in key ? key.title : undefined}
          aria-label={'title' in key ? key.title : key.text}
          aria-pressed={key.kind === 'modifier' ? mods.has(key.mod) : undefined}
          // Keep the focus, and with it the keyboard, in the editor.
          onPointerDown={e => e.preventDefault()}
          onMouseDown={e => e.preventDefault()}
          onClick={() => {
            if (key.kind === 'modifier') {
              const next = new Set(mods);
              if (!next.delete(key.mod)) next.add(key.mod);
              setMods(next);
              return;
            }
            pressBarKey(notebook, commands, key, mods);
            if (mods.size) setMods(new Set());
          }}
        >
          {key.label}
        </button>
      ))}
    </div>
  );
}
