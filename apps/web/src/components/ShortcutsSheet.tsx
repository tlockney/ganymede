import { useEffect, useRef, useState, useSyncExternalStore } from 'react';
import { CommandRegistry } from '@lumino/commands';
import { canRunAppCommands, nativeChrome } from '../lib/native';
import { PALETTE_GROUPS } from '../lib/palette-commands';
import {
  GROUPS,
  GROUP_NOTES,
  appShortcuts,
  IS_MAC,
  PALETTE_SHORTCUTS,
  SHORTCUTS,
  customizations,
  formatKeys,
  isCustomized,
  isMenuKey,
  keysFor,
  problemWith,
  resetKeys,
  setKeys,
  subscribe,
} from '../lib/shortcuts';

type Props = {
  onClose(): void;
  /**
   * Drawn as a whole page, with no title or Done: the Apple apps show it
   * in their Settings' Shortcuts tab (#332).
   */
  embedded?: boolean;
};

/**
 * Every keyboard shortcut, grouped by where it applies. Each can be
 * rebound: + records a keystroke to add, × removes a binding, Reset puts
 * the defaults back.
 */
export function ShortcutsSheet({ onClose, embedded = false }: Props) {
  const done = useRef<HTMLButtonElement>(null);
  const overrides = useSyncExternalStore(subscribe, customizations);
  const appRows = useSyncExternalStore(subscribe, appShortcuts);
  const [recording, setRecording] = useState<string>();
  const [problem, setProblem] = useState<{ id: string; text: string }>();

  useEffect(() => {
    if (!embedded) done.current?.focus();
  }, [embedded]);

  useEffect(() => {
    // Capture phase, ahead of the notebook's bindings and the app's ⌘S.
    const onKey = (e: KeyboardEvent) => {
      if (!recording) {
        if (e.key === 'Escape' && !embedded) {
          e.preventDefault();
          e.stopPropagation();
          onClose();
        }
        return;
      }
      e.preventDefault();
      e.stopPropagation();
      if (e.key === 'Escape') {
        setRecording(undefined);
        return;
      }
      if (CommandRegistry.isModifierKeyPressed(e)) return;
      const keystroke = CommandRegistry.keystrokeForKeydownEvent(e);
      // A key the keyboard layout doesn't know: keep listening.
      if (!keystroke) return;
      setRecording(undefined);
      const text = problemWith(recording, [keystroke]);
      if (text) {
        setProblem({ id: recording, text });
        return;
      }
      setProblem(undefined);
      const current = keysFor(recording);
      const known = current.some(
        k => k.length === 1 && CommandRegistry.normalizeKeystroke(k[0]!) === keystroke,
      );
      // The app's menu takes one key: its row has none when it records (#1169).
      if (!known) setKeys(recording, [...current, [keystroke]]);
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [recording, onClose, embedded]);

  const record = (id: string) => {
    setProblem(undefined);
    setRecording(id);
  };

  const row = (s: { id: string; label: string }) => {
    const keys = keysFor(s.id);
    // A menu item has one key (#1169): remove it to choose another.
    const full = isMenuKey(s.id) && keys.length > 0;
    return (
      <div className="shortcut-row" key={s.id}>
        <div className="shortcut-main">
          <dt>{s.label}</dt>
          <dd>
            {keys.length === 0 && recording !== s.id && <span className="key-none">None</span>}
            {keys.map(k => (
              <span className="key-cap" key={k.join(',')}>
                <kbd>{formatKeys(k)}</kbd>
                <button
                  type="button"
                  className="key-remove"
                  aria-label={`Remove ${formatKeys(k)} from ${s.label}`}
                  onClick={() =>
                    setKeys(
                      s.id,
                      keys.filter(other => other !== k),
                    )
                  }
                >
                  ×
                </button>
              </span>
            ))}
            {recording === s.id ? (
              <kbd className="key-recording">Type a shortcut…</kbd>
            ) : (
              !full && (
                <button
                  type="button"
                  className="key-add"
                  aria-label={`Add a shortcut to ${s.label}`}
                  onClick={() => record(s.id)}
                >
                  +
                </button>
              )
            )}
            {isCustomized(s.id) && (
              <button type="button" className="link-button" onClick={() => resetKeys(s.id)}>
                Reset
              </button>
            )}
          </dd>
        </div>
        {problem?.id === s.id && (
          <p className="shortcut-problem" role="alert">
            {problem.text}
          </p>
        )}
      </div>
    );
  };

  // The apps draw their own sidebar (#1166), and the Mac and iPad apps their
  // own inspector, so the page's rows for them would name keys that do
  // something else there. The iPhone keeps the page's inspector (#1183).
  const native = nativeChrome();
  const appCommands = canRunAppCommands();
  const list = (
    <div className="shortcuts-list">
      {GROUPS.map(group => (
        <section key={group}>
          <h3>{group}</h3>
          {GROUP_NOTES[group] && <p className="shortcut-group-note">{GROUP_NOTES[group]}</p>}
          <dl>
            {SHORTCUTS.filter(
              s => s.group === group && !(s.browserOnly && native) && !(s.appOwned && appCommands),
            ).map(row)}
          </dl>
        </section>
      ))}
      {/* Every other command in the palette (#1169), with no key until one is added. */}
      {PALETTE_GROUPS.map(group => (
        <section key={`palette:${group}`}>
          <h3>{`${group} commands`}</h3>
          {group === PALETTE_GROUPS[0] && (
            <p className="shortcut-group-note">
              Any command in the command palette can take a key. It runs wherever the key is
              pressed, so it needs {IS_MAC ? '⌘, ⌃ or ⌥' : 'Ctrl or Alt'} (or a key like F5).
            </p>
          )}
          <dl>
            {PALETTE_SHORTCUTS.filter(
              // The apps list their own Settings… and Find tab (#1169).
              s => s.group === group && !(s.browserOnly && native),
            ).map(row)}
          </dl>
        </section>
      ))}
      {/* The app's own commands (#1169): its menus take the key. */}
      {[...new Set(appRows.filter(a => a.rebindable).map(a => a.group))].map(group => (
        <section key={`app:${group}`}>
          <h3>{`${group} commands (app)`}</h3>
          <dl>{appRows.filter(a => a.rebindable && a.group === group).map(row)}</dl>
        </section>
      ))}
    </div>
  );
  const resetAll = Object.keys(overrides).length > 0 && (
    <button type="button" className="push-button reset-all" onClick={() => resetKeys()}>
      Reset All
    </button>
  );

  if (embedded) {
    return (
      <div className="shortcuts-page" aria-label="Keyboard Shortcuts">
        {list}
        {resetAll && <div className="sheet-buttons">{resetAll}</div>}
      </div>
    );
  }

  return (
    <div className="sheet-backdrop" onClick={e => e.target === e.currentTarget && onClose()}>
      <div className="sheet shortcuts-sheet" role="dialog" aria-labelledby="shortcuts-title">
        <h2 id="shortcuts-title">Keyboard Shortcuts</h2>
        {list}
        <div className="sheet-buttons">
          {resetAll}
          <button ref={done} type="button" className="push-button primary" onClick={onClose}>
            Done
          </button>
        </div>
      </div>
    </div>
  );
}
