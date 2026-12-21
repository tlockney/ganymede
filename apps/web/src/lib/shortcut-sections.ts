import {
  GROUPS,
  GROUP_NOTES,
  PALETTE_SHORTCUTS,
  SHORTCUTS,
  formatKeys,
  keysFor,
} from './shortcuts';
import type { AppShortcut, Keys } from './shortcuts';

/** One row of the read-only shortcuts overlay (#1170). */
export type OverlayRow = {
  id: string;
  label: string;
  /** The person's current bindings, as the Lumino keystrokes `keysFor` gives. */
  keys: Keys;
};

export type OverlaySection = {
  /** The heading: the data's own group, with the app's `Window` named for what it holds. */
  title: string;
  note?: string;
  rows: OverlayRow[];
};

/** The app's group names that read better as a heading. */
const TITLES: Readonly<Record<string, string>> = { Window: 'Window and tabs' };

/**
 * The system's own menu keys (Quit, Hide, the Edit menu): they are fixed
 * rows the app sends only so the conflict check knows them, and every Mac
 * app has them, so the overlay leaves them out.
 */
const SYSTEM_KEYS = new Set([
  'key:quit',
  'key:hide',
  'key:hide-others',
  'key:minimize',
  'key:enter-full-screen',
  'key:copy',
  'key:paste',
  'key:cut',
  'key:undo',
  'key:redo',
  'key:select-all',
]);

const APP_PREFIX = 'app:';

/** The key's searchable text: as shown ("⌘S", "Ctrl+S") and as Lumino names it ("Accel S"), so either matches. */
export function keyText(keys: Keys): string {
  return keys.map(k => `${formatKeys(k)} ${k.join(' ')}`).join(' ');
}

/**
 * Every shortcut that has a key now, grouped, for the overlay: the
 * notebook's own (all of them, with "None" for one whose key was removed),
 * then the palette's commands and the app's menu commands that have a key,
 * merged into a section by group name. The browser-only rows go when the
 * app draws the chrome (`native`), as in Settings. Built from the same
 * tables as the editing sheet, so there is one list of what exists.
 */
export function overlaySections(
  appRows: readonly AppShortcut[],
  native: boolean,
  appCommands: boolean,
): OverlaySection[] {
  const sections = new Map<string, OverlaySection>();
  const section = (group: string): OverlaySection => {
    const title = TITLES[group] ?? group;
    let s = sections.get(title);
    if (!s) {
      s = { title, rows: [] };
      sections.set(title, s);
    }
    return s;
  };

  for (const group of GROUPS) {
    const s = section(group);
    const note = GROUP_NOTES[group];
    if (note) s.note = note;
    for (const row of SHORTCUTS) {
      if (row.group !== group || (row.browserOnly && native) || (row.appOwned && appCommands))
        continue;
      s.rows.push({ id: row.id, label: row.label, keys: keysFor(row.id) });
    }
  }
  for (const row of PALETTE_SHORTCUTS) {
    if (row.browserOnly && native) continue;
    const keys = keysFor(row.id);
    if (keys.length) section(row.group).rows.push({ id: row.id, label: row.label, keys });
  }
  // Keys the page already lists (Save, Command Palette…) aren't named twice.
  const listed = new Set(
    [...sections.values()].flatMap(s => s.rows.flatMap(r => r.keys.map(k => formatKeys(k)))),
  );
  for (const row of appRows) {
    const keys = keysFor(row.id);
    if (!keys.length || SYSTEM_KEYS.has(row.id.slice(APP_PREFIX.length))) continue;
    if (!row.rebindable && keys.every(k => listed.has(formatKeys(k)))) continue;
    section(row.group).rows.push({ id: row.id, label: row.label, keys });
  }
  return [...sections.values()].filter(s => s.rows.length > 0);
}

/** The rows of `sections` that match `query`: every word is in the label, group or keys. */
export function filterSections(sections: OverlaySection[], query: string): OverlaySection[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return sections;
  return sections
    .map(s => ({
      ...s,
      rows: s.rows.filter(r => {
        const text = `${r.label} ${s.title} ${keyText(r.keys)}`.toLowerCase();
        return words.every(w => text.includes(w));
      }),
    }))
    .filter(s => s.rows.length > 0);
}
