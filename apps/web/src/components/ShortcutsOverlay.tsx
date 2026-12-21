import { useEffect, useId, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { filterSections, overlaySections } from '../lib/shortcut-sections';
import { canRunAppCommands, nativeChrome, returnKeyboardToPage } from '../lib/native';
import {
  appOwnsKey,
  appShortcuts,
  customizations,
  formatKeys,
  isAltGrText,
  matches,
  subscribe,
} from '../lib/shortcuts';

/** The palette command whose key also closes the overlay. */
export const OVERLAY_COMMAND = 'palette:show-shortcuts';

type Props = {
  onClose(): void;
  /** Opens the editing view; the overlay closes first. */
  onCustomize(): void;
};

/**
 * Every keyboard shortcut with the person's own keys, read-only, over the
 * window (#1170): opened by ⌥⌘/ (Ctrl+Alt+/) from anywhere, `?` in command
 * mode, H, the palette and Help › Keyboard Shortcuts. Customize… opens the
 * editing view. Esc or the same key closes it, and focus goes back to where
 * it was.
 */
export function ShortcutsOverlay({ onClose, onCustomize }: Props) {
  const titleId = useId();
  const dialog = useRef<HTMLDivElement>(null);
  const filter = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState('');
  // Set when Customize… closes the overlay: Settings is up then, and the
  // keyboard stays there rather than going back to the page behind it.
  const customizing = useRef(false);
  // Re-read the keys when the person's bindings or the app's list change.
  const overrides = useSyncExternalStore(subscribe, customizations);
  const appRows = useSyncExternalStore(subscribe, appShortcuts);
  const sections = useMemo(
    () => overlaySections(appRows, nativeChrome(), canRunAppCommands()),
    // `overrides` is the keys' version: `keysFor` reads it.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [appRows, overrides],
  );
  const shown = filterSections(sections, query);

  useEffect(() => {
    const before = document.activeElement;
    filter.current?.focus();
    return () => {
      // Back to where focus was. When that was nothing in particular (the
      // body, as after a tap on rendered text on an iPad), the notebook
      // takes it: in WKWebView a removed field with focus can leave the page
      // without the keyboard, so the next key never reaches it.
      const target =
        before instanceof HTMLElement && before.isConnected && before !== document.body
          ? before
          : document.querySelector<HTMLElement>('.jp-Notebook');
      target?.focus();
      // The removed field may have taken the web view's keyboard focus with
      // it (iPad): the app gives it back once WebKit has handled the blur.
      if (!customizing.current) window.setTimeout(returnKeyboardToPage, 50);
    };
  }, []);

  useEffect(() => {
    // Capture phase, ahead of the notebook's bindings and the app's keys.
    const onKey = (e: KeyboardEvent) => {
      // On the iPad the menu owns the key and closes the overlay itself (#1345).
      const same =
        !appOwnsKey(OVERLAY_COMMAND) &&
        matches(e, OVERLAY_COMMAND) &&
        !isAltGrText(e, OVERLAY_COMMAND);
      if (e.key === 'Escape' || same) {
        e.preventDefault();
        e.stopPropagation();
        onClose();
        return;
      }
      // Tab stays inside the dialog.
      if (e.key === 'Tab' && dialog.current) {
        const focusable = [
          ...dialog.current.querySelectorAll<HTMLElement>('input, button, [tabindex="0"]'),
        ].filter(el => !(el as HTMLButtonElement).disabled);
        const first = focusable[0];
        const last = focusable[focusable.length - 1];
        const active = document.activeElement;
        if (first && last && !dialog.current.contains(active)) {
          e.preventDefault();
          first.focus();
        } else if (e.shiftKey && active === first) {
          e.preventDefault();
          last?.focus();
        } else if (!e.shiftKey && active === last) {
          e.preventDefault();
          first?.focus();
        }
      }
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [onClose]);

  return (
    <div className="sheet-backdrop" onClick={e => e.target === e.currentTarget && onClose()}>
      <div
        ref={dialog}
        className="sheet shortcuts-sheet shortcuts-overlay"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
      >
        <h2 id={titleId}>Keyboard Shortcuts</h2>
        <input
          ref={filter}
          type="search"
          className="palette-field"
          aria-label="Filter shortcuts"
          placeholder="Filter by command or key"
          autoComplete="off"
          spellCheck={false}
          value={query}
          onChange={e => setQuery(e.target.value)}
        />
        <div className="shortcuts-list" tabIndex={0} aria-label="Shortcuts">
          {shown.map(section => (
            <section key={section.title}>
              <h3>{section.title}</h3>
              {section.note && !query && <p className="shortcut-group-note">{section.note}</p>}
              <dl>
                {section.rows.map(row => (
                  <div className="shortcut-row" key={row.id}>
                    <div className="shortcut-main">
                      <dt>{row.label}</dt>
                      <dd>
                        {row.keys.length === 0 && <span className="key-none">None</span>}
                        {row.keys.map(k => (
                          <span className="key-cap" key={k.join(',')}>
                            <kbd>{formatKeys(k)}</kbd>
                          </span>
                        ))}
                      </dd>
                    </div>
                  </div>
                ))}
              </dl>
            </section>
          ))}
          {!shown.length && (
            <p className="shortcut-group-note" role="status">
              No matching shortcuts
            </p>
          )}
        </div>
        <div className="sheet-buttons">
          <button
            type="button"
            className="push-button"
            onClick={() => {
              customizing.current = true;
              onCustomize();
            }}
          >
            Customize…
          </button>
          <button type="button" className="push-button primary" onClick={onClose}>
            Done
          </button>
        </div>
      </div>
    </div>
  );
}
