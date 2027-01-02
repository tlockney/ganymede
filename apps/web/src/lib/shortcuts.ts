import { IS_APPLE } from './apple-keys';
import { CommandRegistry } from '@lumino/commands';
import { DisposableDelegate, DisposableSet, type IDisposable } from '@lumino/disposable';
import { PALETTE_COMMANDS, paletteRowId } from './palette-commands';
import {
  canRunAppCommands,
  nativeChrome,
  postAppCommandKeys,
  postPageCommandKeys,
  type AppCommand,
} from './native';

/**
 * Every keyboard shortcut the app binds, in one table: the notebook's
 * commands (JupyterLab's defaults, bound in `createCommands` and
 * `attachEditing`), find, and the app's own. Keys are Lumino keystrokes
 * ("Accel" is ⌘ on a Mac, Ctrl elsewhere); a shortcut can have several
 * bindings, and a binding can be a sequence ("D D"). Where a shortcut
 * applies (edit mode, command mode) is up to the code that binds it.
 */
export type ShortcutGroup = 'Notebook' | 'Command mode' | 'Edit mode' | 'App';

export type Shortcut = {
  /** The command id it runs. */
  id: string;
  label: string;
  group: ShortcutGroup;
  keys: readonly (readonly string[])[];
  /**
   * Bound and listed only in a browser (#1166): the apps draw their own
   * sidebar, on the app's own keys, so the page's would be a second
   * toggle of the wrong one.
   */
  browserOnly?: true;
  /**
   * Bound and listed wherever the app doesn't run its own commands (#1183):
   * a browser and the iPhone, which has no `appCommand` handler
   * (`canRunAppCommands`). The Mac and iPad apps own it, so it is hidden
   * there. The list follows the page's own binding of the key.
   */
  appOwned?: true;
};

export const SHORTCUTS: readonly Shortcut[] = [
  {
    id: 'run-and-advance',
    label: 'Run cell, select below',
    group: 'Notebook',
    keys: [['Shift Enter']],
  },
  { id: 'run-cell', label: 'Run cell', group: 'Notebook', keys: [['Accel Enter']] },
  {
    id: 'run-and-insert',
    label: 'Run cell, insert below',
    group: 'Notebook',
    keys: [['Alt Enter']],
  },
  { id: 'find', label: 'Find', group: 'Notebook', keys: [['Accel F']] },
  { id: 'find-next', label: 'Find next', group: 'Notebook', keys: [['Accel G']] },
  { id: 'find-previous', label: 'Find previous', group: 'Notebook', keys: [['Accel Shift G']] },

  { id: 'edit-mode', label: 'Edit cell', group: 'Command mode', keys: [['Enter']] },
  {
    id: 'select-above',
    label: 'Select cell above',
    group: 'Command mode',
    keys: [['ArrowUp'], ['K']],
  },
  {
    id: 'select-below',
    label: 'Select cell below',
    group: 'Command mode',
    keys: [['ArrowDown'], ['J']],
  },
  {
    id: 'extend-above',
    label: 'Extend selection above',
    group: 'Command mode',
    keys: [['Shift ArrowUp'], ['Shift K']],
  },
  {
    id: 'extend-below',
    label: 'Extend selection below',
    group: 'Command mode',
    keys: [['Shift ArrowDown'], ['Shift J']],
  },
  { id: 'select-all', label: 'Select all cells', group: 'Command mode', keys: [['Accel A']] },
  { id: 'insert-above', label: 'Insert cell above', group: 'Command mode', keys: [['A']] },
  { id: 'insert-below', label: 'Insert cell below', group: 'Command mode', keys: [['B']] },
  { id: 'delete', label: 'Delete cells', group: 'Command mode', keys: [['D', 'D']] },
  { id: 'cut', label: 'Cut cells', group: 'Command mode', keys: [['X']] },
  { id: 'copy', label: 'Copy cells', group: 'Command mode', keys: [['C']] },
  { id: 'paste', label: 'Paste cells below', group: 'Command mode', keys: [['V']] },
  { id: 'undo', label: 'Undo cell operation', group: 'Command mode', keys: [['Z']] },
  { id: 'redo', label: 'Redo cell operation', group: 'Command mode', keys: [['Shift Z']] },
  { id: 'move-up', label: 'Move cells up', group: 'Command mode', keys: [['Ctrl Shift ArrowUp']] },
  {
    id: 'move-down',
    label: 'Move cells down',
    group: 'Command mode',
    keys: [['Ctrl Shift ArrowDown']],
  },
  { id: 'to-code', label: 'Change to code', group: 'Command mode', keys: [['Y']] },
  { id: 'to-markdown', label: 'Change to Markdown', group: 'Command mode', keys: [['M']] },
  { id: 'to-raw', label: 'Change to raw', group: 'Command mode', keys: [['R']] },
  // Fold and Unfold in VS Code and Xcode's editors (#564).
  { id: 'collapse-code', label: 'Collapse code', group: 'Command mode', keys: [['Accel Alt [']] },
  { id: 'expand-code', label: 'Expand code', group: 'Command mode', keys: [['Accel Alt ]']] },
  {
    id: 'collapse-all-code',
    label: 'Collapse all code',
    group: 'Command mode',
    keys: [['Accel Alt Shift [']],
  },
  {
    id: 'expand-all-code',
    label: 'Expand all code',
    group: 'Command mode',
    keys: [['Accel Alt Shift ]']],
  },
  // `?` is Shift and the / key, as Lumino's keyboard layout names it (#1170).
  {
    id: 'show-shortcuts',
    label: 'Show keyboard shortcuts',
    group: 'Command mode',
    keys: [['H'], ['Shift /']],
  },

  {
    id: 'command-mode',
    label: 'Leave the cell (command mode)',
    group: 'Edit mode',
    keys: [['Escape'], ['Ctrl M']],
  },
  { id: 'completer:invoke', label: 'Complete', group: 'Edit mode', keys: [['Tab']] },
  { id: 'tooltip:launch', label: 'Show documentation', group: 'Edit mode', keys: [['Shift Tab']] },
  // Through the kernel's language service (#676); bound in `language-editor.ts`.
  { id: 'go-to-definition', label: 'Go to Definition', group: 'Edit mode', keys: [['F12']] },
  { id: 'rename-symbol', label: 'Rename Symbol…', group: 'Edit mode', keys: [['F2']] },

  { id: 'save', label: 'Save', group: 'App', keys: [['Accel S']] },
  // A text file in the editor, by its language servers (#1513, #1541); bound
  // in `lsp/file-servers.ts`.
  { id: 'format-file', label: 'Format File', group: 'App', keys: [['Alt Shift F']] },
  { id: 'find-references', label: 'Find References', group: 'App', keys: [['Shift F12']] },
  {
    id: 'command-palette',
    label: 'Command palette',
    group: 'App',
    keys: [['Accel Shift P']],
  },
  {
    id: 'toggle-sidebar',
    label: 'Toggle Sidebar',
    group: 'App',
    keys: [['Ctrl Alt S']],
    browserOnly: true,
  },
  {
    id: 'toggle-inspector',
    label: 'Toggle Inspector',
    group: 'App',
    keys: [['Ctrl Alt 0']],
    appOwned: true,
  },
];

export const GROUPS: readonly ShortcutGroup[] = ['Notebook', 'Command mode', 'Edit mode', 'App'];

/**
 * What each group's mode is and how to get there: single-letter shortcuts
 * work only outside a cell's editor, which is not obvious.
 */
export const GROUP_NOTES: Readonly<Partial<Record<ShortcutGroup, string>>> = {
  'Command mode':
    'When no cell is being edited: press Esc, or click beside the editor, to leave it. ' +
    'Letter keys act on the selected cells here, so M makes a cell Markdown.',
  'Edit mode':
    'While typing in a cell: press Enter or click into a code cell; double-click a Markdown cell.',
};

/**
 * Dispatched on `window` to open the read-only shortcuts overlay (#1170):
 * by the notebook's H and ? commands.
 */
export const SHOW_SHORTCUTS_EVENT = 'ganymede:show-shortcuts';

/**
 * The palette's other commands (#1169), as rows with no key by default (one has a default, #1170):
 * the id is `palette:<command>` (and `:<arg>` for an export format). They
 * fire while typing, so they count as `typed` in `problemWith`, and they
 * overlap every group.
 */
export type PaletteShortcut = {
  id: string;
  label: string;
  /** The palette's group: File, Cell, Kernel, View, Agent or App. */
  group: string;
  /** The page command it runs, and its fixed argument. */
  command: string;
  arg?: string;
  keys: Keys;
  /** Listed only in a browser, as `Shortcut.browserOnly`. */
  browserOnly?: true;
};

export const PALETTE_SHORTCUTS: readonly PaletteShortcut[] = PALETTE_COMMANDS.map(c => ({
  id: paletteRowId(c),
  label: c.label,
  group: c.group,
  command: c.id,
  ...(c.arg === undefined ? {} : { arg: c.arg }),
  ...(c.browserOnly ? { browserOnly: true as const } : {}),
  keys: c.keys ?? [],
}));

type Row = {
  id: string;
  label: string;
  group: ShortcutGroup | 'Palette';
  keys: Keys;
} & Pick<Shortcut, 'browserOnly' | 'appOwned'>;
const byId = new Map<string, Row>([
  ...SHORTCUTS.map((s): [string, Row] => [s.id, s]),
  ...PALETTE_SHORTCUTS.map((s): [string, Row] => [s.id, { ...s, group: 'Palette' }]),
]);

export type Keys = readonly (readonly string[])[];

/**
 * One of the app's own commands (#1169), a row `app:<id>` in Settings ›
 * Shortcuts. The app draws its menus, so the menu takes the key as its key
 * equivalent and the page doesn't bind it; the page keeps the key with the
 * others and tells the app (`syncAppKeys`). `keys` is the app's own key,
 * what Reset restores.
 */
export type AppShortcut = {
  id: string;
  label: string;
  group: string;
  keys: Keys;
  /** False for the system's own menu items: listed in no row, but their key is taken. */
  rebindable: boolean;
};

const APP_PREFIX = 'app:';

/**
 * Palette commands whose key the iPad app's menu owns (#1345), by row id,
 * with the app command id that names the menu item. WebKit takes a hardware
 * key before the page sees it unless a text field is active, so only a
 * native menu key reaches the page's overlay reliably. The app lists the
 * item (`appOwned`) and, while it does, the person's key for the palette row
 * moves the menu's key and the page no longer acts on it. A browser and the
 * Mac, which don't list it, keep the page's.
 */
const APP_OWNED_PALETTE: Readonly<Record<string, string>> = {
  'palette:show-shortcuts': 'menu:keyboard-shortcuts',
};

let appOwnedPalette: ReadonlySet<string> = new Set();

/** Whether the app's menu, not the page, acts on the key of the palette row `id` (#1345). */
export function appOwnsKey(id: string): boolean {
  return appOwnedPalette.has(id);
}

/** Whether `id` names an app item that stands for a palette row (#1345): no row of its own. */
export function isOwnedAppItem(id: string): boolean {
  return Object.values(APP_OWNED_PALETTE).includes(id);
}

/**
 * Whether the row `id` takes one keystroke because a native menu item holds
 * it: the app's own commands, and the palette rows the app owns (#1345).
 */
export function isMenuKey(id: string): boolean {
  return id.startsWith(APP_PREFIX) || appOwnsKey(id);
}

let appShortcutList: readonly AppShortcut[] = [];
const appById = new Map<string, Row>();

/** The rows the app's commands give Settings: those that can take a key. */
export function appShortcuts(): readonly AppShortcut[] {
  return appShortcutList;
}

/** The app's menu keys are one keystroke, and SwiftUI has no function keys. */
const FUNCTION_KEY = /^F\d{1,2}$/;

/**
 * The app's commands, from its `app-commands` message (#1169), known for the
 * conflict check and listed in Settings. Does nothing when they are as
 * before, since the app resends them whenever its menus change.
 */
export function registerAppCommands(commands: readonly AppCommand[]): void {
  // The palette rows the app's menu owns (#1345) have their own row, so the
  // app's item gets none.
  const ownedNow = new Set(
    Object.entries(APP_OWNED_PALETTE)
      .filter(([, app]) => commands.some(c => c.id === app))
      .map(([row]) => row),
  );
  const ownerChanged =
    ownedNow.size !== appOwnedPalette.size || [...ownedNow].some(id => !appOwnedPalette.has(id));
  appOwnedPalette = ownerChanged ? ownedNow : appOwnedPalette;
  const next = commands
    .filter(c => !isOwnedAppItem(c.id))
    // An app that sends no `keystroke` field has no key to restore.
    .filter(c => c.rebindable || c.keystroke)
    .map((c): AppShortcut => ({
      id: `${APP_PREFIX}${c.id}`,
      label: c.label,
      group: c.group,
      keys: c.keystroke ? [[c.keystroke]] : [],
      rebindable: c.rebindable === true,
    }));
  const same =
    next.length === appShortcutList.length &&
    next.every((a, i) => {
      const b = appShortcutList[i]!;
      return (
        a.id === b.id &&
        a.label === b.label &&
        a.group === b.group &&
        a.rebindable === b.rebindable &&
        sameKeys(a.keys, b.keys)
      );
    });
  if (!same || ownerChanged) {
    appShortcutList = next;
    appById.clear();
    for (const a of next) appById.set(a.id, { ...a, group: 'Palette' });
    notify();
  }
  if (!next.length && !appOwnedPalette.size) {
    lastSentKeys = '';
    lastSentPageKeys = '';
  }
  syncAppKeys();
}

let lastSentKeys = '';
let lastSentPageKeys = '';

/**
 * The commands that have a native control in the apps and a key in the page
 * (#1684): Run Cell, Trust, Notebook Access, the agent's New, the
 * Notebook/Journal control and Interrupt.
 */
export const PAGE_COMMAND_KEYS = [
  'run-and-advance',
  'palette:trust',
  'palette:notebook-access',
  'palette:agent-reset',
  'palette:toggle-journal',
  'palette:interrupt',
] as const;

/**
 * Tells the app the key of each of `PAGE_COMMAND_KEYS` as a tooltip writes
 * it, `''` for none, once its list has arrived and again after a change. The
 * key can be one no menu takes (a sequence, a function key), so it goes as
 * text, not as a keystroke.
 */
function syncPageKeys(): void {
  if (!appShortcutList.length && !appOwnedPalette.size) return;
  const keys = Object.fromEntries(PAGE_COMMAND_KEYS.map(id => [id, keyLabel(id)]));
  const text = JSON.stringify(keys);
  if (text === lastSentPageKeys) return;
  if (postPageCommandKeys(keys)) lastSentPageKeys = text;
}

/**
 * Tells the app the keys the person gave its commands: a keystroke, `''`
 * for none, `null` for the app's own. Once after the app's list arrives
 * and again whenever they change. The page's own keys go first
 * (`syncPageKeys`).
 */
function syncAppKeys(): void {
  syncPageKeys();
  const keys: Record<string, string | null> = {};
  for (const a of appShortcutList) {
    if (!a.rebindable) continue;
    const own = overrides[a.id];
    keys[a.id.slice(APP_PREFIX.length)] = own === undefined ? null : (own[0]?.[0] ?? '');
  }
  // A palette row the menu owns sends its key the same way (#1345).
  for (const row of appOwnedPalette) {
    const bindings = keysFor(row);
    const first = bindings[0];
    // The menu's own key stands only while the default is in effect. A
    // default another command took (keysFor drops it), a key that isn't a
    // single menu key, or none: send '' so the menu doesn't fall back to
    // its fixed key and take it from the command that has it.
    if (overrides[row] === undefined && first) keys[APP_OWNED_PALETTE[row]!] = null;
    else if (!first || menuKeyProblem(first)) keys[APP_OWNED_PALETTE[row]!] = '';
    else keys[APP_OWNED_PALETTE[row]!] = first[0]!;
  }
  const text = JSON.stringify(keys);
  if (!Object.keys(keys).length || text === lastSentKeys) return;
  if (postAppCommandKeys(keys)) lastSentKeys = text;
}

/** A row of the table, the palette's or the app's. */
const lookup = (id: string): Row | undefined => byId.get(id) ?? appById.get(id);

/**
 * The user's own bindings, by command id, replacing that command's
 * defaults. Kept in local storage, so per origin; the Apple apps keep
 * their origin across launches.
 */
type Overrides = Readonly<Record<string, Keys>>;

const KEY = 'ganymede-ui:shortcuts';

function load(): Overrides {
  try {
    const raw: unknown = JSON.parse(localStorage.getItem(KEY) ?? '{}');
    if (!raw || typeof raw !== 'object') return {};
    const valid = Object.entries(raw as Record<string, unknown>).filter(
      ([id, keys]) =>
        // An app command's row is known once the app has listed it.
        (byId.has(id) || id.startsWith(APP_PREFIX)) &&
        Array.isArray(keys) &&
        keys.every(k => Array.isArray(k) && k.length > 0 && k.every(s => typeof s === 'string')),
    );
    return Object.fromEntries(valid) as Overrides;
  } catch {
    return {};
  }
}

let overrides: Overrides = load();
const listeners = new Set<() => void>();
let revision = 0;

function notify(): void {
  revision++;
  listeners.forEach(l => l());
}

/**
 * Counts the changes `subscribe` reports: the app's commands change without
 * changing `customizations()`.
 */
export function shortcutsRevision(): number {
  return revision;
}

// Another page of this origin changed them: the Apple apps' Settings
// window (#332), or another browser tab.
if (typeof window !== 'undefined') {
  window.addEventListener('storage', e => {
    if (e.key !== KEY && e.key !== null) return;
    overrides = load();
    notify();
    syncAppKeys();
  });
}

function update(next: Overrides) {
  overrides = next;
  try {
    if (Object.keys(next).length) localStorage.setItem(KEY, JSON.stringify(next));
    else localStorage.removeItem(KEY);
  } catch {
    // Private mode: the change lasts for this page only.
  }
  notify();
  syncAppKeys();
}

/** The key bindings of the shortcut `id`, the user's if set; none for an unknown id. */
export function keysFor(id: string): Keys {
  const own = overrides[id];
  if (own) return own;
  const keys = lookup(id)?.keys ?? [];
  if (!keys.length) return keys;
  // A default key that came after the person's own bindings (#1170): a
  // palette command's, a text file's, and the notebook's `?`. One they gave another command
  // keeps it, and this one goes without.
  const late = (k: Keys[number]) =>
    id.startsWith('palette:') ||
    id === 'format-file' ||
    id === 'find-references' ||
    (id === 'show-shortcuts' && sameKeys([k], [['Shift /']]));
  if (!keys.some(late)) return keys;
  const taken = Object.entries(overrides).flatMap(([other, ks]) => (other === id ? [] : ks));
  return keys.filter(k => !late(k) || !taken.some(t => sameKeys([t], [k])));
}

export function isCustomized(id: string): boolean {
  return id in overrides;
}

/** The current overrides; a new object after every change. */
export function customizations(): Overrides {
  return overrides;
}

const sameKeys = (a: Keys, b: Keys) =>
  a.length === b.length &&
  a.every((k, i) => k.length === b[i]!.length && k.every((s, j) => same(s, b[i]![j]!)));
const same = (a: string, b: string) =>
  CommandRegistry.normalizeKeystroke(a) === CommandRegistry.normalizeKeystroke(b);

/** Bind `id` to `keys`; back to the defaults when they are the defaults. */
export function setKeys(id: string, keys: Keys): void {
  const shortcut = lookup(id);
  if (!shortcut) return;
  const { [id]: _, ...rest } = overrides;
  update(sameKeys(keys, shortcut.keys) ? rest : { ...rest, [id]: keys });
}

/** Back to the defaults: for `id`, or for every shortcut. */
export function resetKeys(id?: string): void {
  if (id === undefined) {
    update({});
  } else if (isCustomized(id)) {
    const { [id]: _, ...rest } = overrides;
    update(rest);
  }
}

/** Call `listener` after every change; returns the unsubscribe. */
export function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/**
 * Whether ⌘ is the page's Accel key: a Mac, iPad, iPhone or iPod, the same
 * test as `apple-keys.ts` makes of Lumino's `Platform.IS_MAC`, which this
 * agrees with (#1378).
 */
export const IS_MAC = IS_APPLE;

/** Groups whose shortcuts can fire on the same keydown. */
const overlap = (a: Row['group'], b: Row['group']) =>
  !((a === 'Command mode' && b === 'Edit mode') || (a === 'Edit mode' && b === 'Command mode'));

/** Keys that edit text or move the cursor, as Lumino names them. */
const EDITING_KEYS = new Set([
  'Enter',
  'Escape',
  'Tab',
  'Backspace',
  'Delete',
  'Space',
  'ArrowUp',
  'ArrowDown',
  'ArrowLeft',
  'ArrowRight',
  'Home',
  'End',
  'PageUp',
  'PageDown',
]);

/**
 * Why the binding `keys` can't be a native menu key, or undefined if it can:
 * the menu takes one keystroke, and SwiftUI has no function keys (#1169).
 */
function menuKeyProblem(keys: readonly string[]): string | undefined {
  if (keys.length > 1) return 'A menu key is a single keystroke.';
  const parts = CommandRegistry.parseKeystroke(keys[0]!);
  if (FUNCTION_KEY.test(parts.key)) {
    return `${formatKeys(keys)} can't be a menu key in the app.`;
  }
  // AppKit matches a menu key by the character it types, so ⇧ with a
  // symbol or digit (⇧= is +, ⇧9 is "(") would never fire as written.
  if (parts.shift && parts.key.length === 1 && !/^[A-Za-z]$/.test(parts.key)) {
    return `${formatKeys(keys)} can't be a menu key: the menu matches the character Shift types. Use the key without ${IS_MAC ? '⇧' : 'Shift'}.`;
  }
  return undefined;
}

/**
 * Why `keys` can't be added to the shortcut `id`, or undefined if it can:
 * a plain character where text is typed, or a binding another shortcut
 * that can fire at the same time already has.
 */
export function problemWith(id: string, keys: readonly string[]): string | undefined {
  const shortcut = lookup(id);
  if (!shortcut || !keys.length) return 'Not a shortcut.';
  if (isMenuKey(id)) {
    const bad = menuKeyProblem(keys);
    if (bad) return bad;
  }
  const typed = shortcut.group !== 'Command mode';
  if (typed) {
    for (const k of keys) {
      const parts = CommandRegistry.parseKeystroke(k);
      // A palette command fires in a cell too, so the keys that edit or
      // move the cursor are as taken as a letter, with or without Shift
      // (#1169). Function keys stay free.
      if (
        shortcut.group === 'Palette' &&
        !parts.ctrl &&
        !parts.alt &&
        !parts.cmd &&
        EDITING_KEYS.has(parts.key)
      ) {
        return `${formatKeys([k])} edits or moves in a cell; add ${IS_MAC ? '⌘, ⌃ or ⌥' : 'Ctrl or Alt'}.`;
      }
      // Shift alone still types: ⇧A is "A".
      if (!parts.ctrl && !parts.alt && !parts.cmd && parts.key.length === 1) {
        return `${formatKeys([k])} types a character in a cell; add ${IS_MAC ? '⌘, ⌃ or ⌥' : 'Ctrl or Alt'}.`;
      }
    }
  }
  if (keysFor(id).some(k => sameKeys([k], [keys]))) return undefined;
  const taken = [...byId.values(), ...appById.values()].find(
    other =>
      overlap(shortcut.group, other.group) && keysFor(other.id).some(k => sameKeys([k], [keys])),
  );
  return taken && `${formatKeys(keys)} is already ${taken.label}.`;
}

/**
 * Add `commands`' bindings for the shortcuts `scopes` names, each in the
 * selectors given, and keep them in step with the user's changes. A selector
 * that depends on the key is a function of the binding's keys. Dispose to
 * remove them.
 */
export function bindShortcuts(
  commands: CommandRegistry,
  scopes: readonly (readonly [
    id: string,
    selectors: readonly (string | ((keys: readonly string[]) => string))[],
  ])[],
): IDisposable {
  let bound = new DisposableSet();
  const bind = () => {
    bound.dispose();
    bound = new DisposableSet();
    for (const [id, selectors] of scopes) {
      for (const keys of keysFor(id)) {
        for (const selector of selectors) {
          bound.add(
            commands.addKeyBinding({
              keys: [...keys],
              command: id,
              selector: typeof selector === 'string' ? selector : selector(keys),
            }),
          );
        }
      }
    }
  };
  bind();
  const unsubscribe = subscribe(bind);
  return new DisposableDelegate(() => {
    unsubscribe();
    bound.dispose();
  });
}

/** A binding as this platform writes it: "⇧↩" on a Mac, "Shift+Enter" elsewhere. */
export function formatKeys(keys: readonly string[]): string {
  return keys.map(k => CommandRegistry.formatKeystroke(k)).join(' ');
}

/** The rows that interrupt the kernel: the person's, else the app's menu's. */
export const INTERRUPT_SHORTCUTS = ['palette:interrupt', 'app:key:interrupt'] as const;

/**
 * The key of the first of `ids` that has one now, as a tooltip writes it
 * ("⇧↩"); `''` when none does. A key the page doesn't bind here
 * (`browserOnly`, `appOwned`) is not named.
 */
export function keyLabel(...ids: readonly string[]): string {
  for (const id of ids) {
    const row = lookup(id);
    if (row?.browserOnly && nativeChrome()) continue;
    if (row?.appOwned && canRunAppCommands()) continue;
    const first = keysFor(id)[0];
    if (!first) continue;
    // Lumino spaces a Mac's glyphs (⌃ ⇧ ↑), which a menu writes together,
    // and writes Return as ⏎ where a menu has ↩; the space between a
    // sequence's keystrokes stays.
    return IS_MAC
      ? first.map(k => formatKeys([k]).replaceAll(' ', '').replaceAll('⏎', '↩')).join(' ')
      : formatKeys(first);
  }
  return '';
}

/** A tooltip: `label`, with `keyLabel(...ids)` when there is one, as "Run Cell (⇧↩)". */
export function withKeys(label: string, ...ids: readonly string[]): string {
  const written = keyLabel(...ids);
  return written ? `${label} (${written})` : label;
}

/** Whether a keydown is one of the single-keystroke bindings of `id`. */
export function matches(event: KeyboardEvent, id: string): boolean {
  const pressed = CommandRegistry.keystrokeForKeydownEvent(event);
  if (!pressed) return false;
  return keysFor(id).some(
    keys => keys.length === 1 && CommandRegistry.normalizeKeystroke(keys[0]!) === pressed,
  );
}

/**
 * Whether a keydown with a modifier can be a command's, not typing, in a
 * text field that isn't a cell editor (#1169): ⌘ or ⌃ on a Mac, where ⌥
 * types characters (⌥E, ⌥2); Ctrl, Alt or ⌘ elsewhere.
 */
export function firesInTextField(
  event: Pick<KeyboardEvent, 'ctrlKey' | 'altKey' | 'metaKey'>,
  mac = IS_MAC,
): boolean {
  return mac ? event.metaKey || event.ctrlKey : event.ctrlKey || event.altKey || event.metaKey;
}

/**
 * Whether a keydown is AltGr typing a character instead of a Ctrl+Alt
 * binding of the shortcut `id` (#1166). Windows reports AltGr as Ctrl+Alt,
 * so AltGr+0 would look like the inspector's default binding and AltGr+S
 * the sidebar's, swallowing `}` on a German layout, `@` on a French one
 * and `ś` on a Polish one. The binding's own key comes from the shortcut's
 * current bindings, so a rebound key still works.
 *
 * Where the browser reports `getModifierState('AltGraph')`, that decides.
 * Otherwise a Ctrl+Alt keydown whose character isn't the binding's own is
 * AltGr, except on a non-Latin layout (#1183): a real Ctrl+Alt+S on a
 * Russian or Greek layout reports `ы` or `σ`, a letter of a non-Latin
 * script, but its physical key (`e.code`, `KeyS`) is the binding's own, so
 * it is the binding. AltGr on a Latin layout types a Latin or symbol
 * character, and a non-Latin letter on another physical key is text.
 */
export function isAltGrText(event: KeyboardEvent, id: string): boolean {
  // A Mac browser may report AltGraph for Option; with ⌘ down nothing types.
  if (event.getModifierState?.('AltGraph')) return !(IS_MAC && event.metaKey);
  // Off a Mac, a Ctrl+Alt keydown whose character isn't the binding's own
  // is the layout's AltGr; a Mac's ⌃⌥ types nothing, so it never is.
  if (IS_MAC || !event.ctrlKey || !event.altKey || event.key.length !== 1) return false;
  const own = keysFor(id)
    .filter(keys => keys.length === 1)
    .map(keys => keys[0]!.trim().split(/\s+/).pop()!.toLowerCase());
  if (own.includes(event.key.toLowerCase())) return false;
  const nonLatinLetter = /^\p{L}$/u.test(event.key) && !/^\p{Script=Latin}$/u.test(event.key);
  return !(nonLatinLetter && own.some(k => physicalCode(k) === event.code));
}

/** The `KeyboardEvent.code` of a letter or digit key, or undefined for other keys. */
function physicalCode(key: string): string | undefined {
  if (/^[a-z]$/.test(key)) return `Key${key.toUpperCase()}`;
  if (/^[0-9]$/.test(key)) return `Digit${key}`;
  return undefined;
}
