import { SHORTCUTS, formatKeys, isOwnedAppItem, keysFor } from './shortcuts';
import { EXPORT_FORMATS } from './export';
import { DEVICE_LABEL, DEVICE_MARK } from './kernel-device';
import { type AppCommand } from './native';
import { PALETTE_COMMANDS, paletteRowId } from './palette-commands';

/**
 * The command palette's entries (#211): every command in the shortcuts
 * table that makes sense outside a cell editor, the app's own (save,
 * rename, new notebook, kernels), and the recent notebooks to open. Each
 * runs as the app's menus run it, through the page's `command(id, arg)`.
 */
export type PaletteEntry = {
  /** The page command it runs. */
  id: string;
  /** Its argument, if fixed. */
  arg?: string;
  label: string;
  /** Where it belongs, shown beside it. */
  group: string;
  /** Its first binding, as this platform writes it; '' with none. */
  keys: string;
  /**
   * Asks for text first (a new name), shown as the field's placeholder;
   * the text becomes the argument.
   */
  prompt?: string;
  /** Typed text to start that prompt with. */
  initial?: string;
  /** Accessible name when different from `label` (such as the ◆ device mark). */
  ariaLabel?: string;
  /** Tooltip text, if any. */
  title?: string;
  /** Why it can't run now; it is listed but can't be picked. */
  disabled?: boolean;
};

/** What the entries depend on. */
export type PaletteContext = {
  /** The open notebook's path, if any. */
  path?: string;
  /** The folder new notebooks go in ('' for the root). */
  folder: string;
  /** The kernels a notebook can switch to. */
  kernels: { name: string; displayName: string; device?: boolean }[];
  /** The running kernel's name, if any. */
  kernel?: string;
  /** Recent notebooks, newest first. */
  recents: string[];
  /** Recent DuckDB consoles, most recent first (#735); the one shown is left out. */
  consoles?: { id: string; name: string; folder: string }[];
  /** Whether the open notebook shows as a journal (#184). */
  journal?: boolean;
  /** Whether the open notebook is read-only because another server owns it (#839). */
  readOnly?: boolean;
  /** Whether the open notebook is trusted. */
  trusted: boolean;
  /** Whether the backend keeps host API grants (a Ganymede server). */
  hostGrants?: boolean;
  /** Whether the backend publishes and exports notebooks (a server). */
  publish?: boolean;
  /** Whether the server can run the notebook with parameters. */
  runParams?: boolean;
  /** Whether the current folder accepts new notebooks; false when read-only. */
  canCreate?: boolean;
  /** Whether a backend is connected. */
  connected: boolean;
  /** Whether the open notebook has a running kernel session (#1168). */
  hasSession?: boolean;
  /** How many running kernel sessions belong to other notebooks (#1168). */
  otherSessions?: number;
  /** Whether the built-in agent is on in Settings and its session has loaded (#1168). */
  agentAvailable?: boolean;
  /** Whether the agent is mid-run (#1168). */
  agentRunning?: boolean;
  /** Whether the page's sidebar is open (#1166), for the toggle's label. */
  sidebarOpen?: boolean;
  /** Whether the page's inspector is open (#1166), for the toggle's label. */
  inspectorOpen?: boolean;
  /** The API Reference is over the notebook: the inspector toggles show, never hide (#1307). */
  reference?: boolean;
  /** The app's own commands, from its `app-commands` message (#1166). */
  appCommands?: AppCommand[];
  /** Whether the app draws the chrome (#1166): its own sidebar and inspector. */
  native?: boolean;
  /**
   * Whether the app runs the commands it owns itself (#1166,
   * `canRunAppCommands`): the Mac and iPad apps list their own View
   * commands in the palette. The iPhone registers no handler, so the
   * page's inspector toggle stays its own.
   */
  appCommandsAvailable?: boolean;
};

/**
 * The shortcuts table's commands the palette leaves out: those that only
 * make sense in a cell editor, and those it lists as its own.
 */
const LEFT_OUT = new Set([
  'edit-mode',
  'command-mode',
  'completer:invoke',
  'tooltip:launch',
  'command-palette',
  'save',
  'show-shortcuts',
  // Listed below, one of them with a prompt, and the two with their state.
  'go-to-definition',
  'rename-symbol',
  'toggle-sidebar',
  'toggle-inspector',
]);

const keysOf = (id: string) => {
  const first = keysFor(id)[0];
  return first ? formatKeys(first) : '';
};

/** The table's row for a fixed command (#1169): its label and group. */
const tableRow = (id: string, arg?: string) => {
  const row = PALETTE_COMMANDS.find(c => c.id === id && c.arg === arg);
  if (!row) throw new Error(`Not in PALETTE_COMMANDS: ${id}`);
  return row;
};

const nameOf = (path: string) =>
  path
    .split('/')
    .pop()!
    .replace(/\.ipynb$/, '');

const READ_ONLY_SHORTCUTS = new Set([
  'select-above',
  'select-below',
  'extend-above',
  'extend-below',
  'select-all',
  'copy',
  'find',
  'find-next',
  'find-previous',
]);

/** Every entry for `context`, in the palette's order. Pure but for the user's key bindings. */
export function paletteEntries(context: PaletteContext): PaletteEntry[] {
  const open = !!context.path;
  const readOnly = !!context.readOnly;
  // The journal view hides the cells; a read-only notebook edits and runs none (#839).
  const cells = open && !context.journal;
  const editCells = cells && !readOnly;
  const app = (
    id: string,
    label: string,
    group: string,
    more: Partial<PaletteEntry> = {},
  ): PaletteEntry => ({ id, label, group, keys: keysOf(id), ...more });

  // A command of `PALETTE_COMMANDS`: its label and group come from there,
  // its key from the person's own `palette:` row. `arg` picks an export
  // format's row; a context-dependent argument goes in `more`.
  const fixed = (id: string, more: Partial<PaletteEntry> = {}, arg?: string): PaletteEntry => {
    const row = tableRow(id, arg);
    return {
      id,
      ...(arg === undefined ? {} : { arg }),
      label: row.label,
      group: row.group,
      keys: keysOf(paletteRowId(row)),
      ...more,
    };
  };

  const entries: PaletteEntry[] = [
    fixed('new-notebook', {
      arg: context.folder,
      disabled: !context.connected || context.canCreate === false,
      ...(context.connected && context.canCreate === false
        ? { title: 'Open a writable folder to create a notebook' }
        : {}),
    }),
    fixed('open-examples', {
      arg: context.folder,
      disabled: !context.connected,
    }),
    fixed('new-duckdb-console', {
      arg: context.folder,
      disabled: !context.connected,
    }),
    // The console's name and folder tell two of them apart, and filter (#735).
    ...(context.consoles ?? []).map(c =>
      app('open-console', `Open Recent Console: ${c.name}`, `Console · ${c.folder || '/'}`, {
        arg: c.id,
        disabled: !context.connected,
      }),
    ),
    ...(context.consoles?.length ? [fixed('clear-recent-consoles')] : []),
    ...(context.recents.length ? [fixed('clear-recents')] : []),
    fixed('close-notebook', { disabled: !open }),
    // The page's own sidebar; the apps' Find tab is ui#1193 (#1168).
    ...(context.native ? [] : [fixed('search-files', { disabled: !context.connected })]),
    app('save', 'Save', 'File', { disabled: !open || readOnly }),
    // The page's own view; the apps open the reference in a tab (#1178).
    ...(context.native ? [] : [fixed('show-reference')]),
    fixed('rename', {
      prompt: 'New name',
      initial: context.path ? nameOf(context.path) : undefined,
      disabled: !open || readOnly,
    }),
    fixed('download', { disabled: !open }),
    fixed('publish', { disabled: !open || !context.publish }),
    ...EXPORT_FORMATS.map(f => fixed('export', { disabled: !open || !context.publish }, f)),
    fixed('trust', { disabled: !open || context.trusted }),
    fixed('notebook-access', {
      disabled: !open || !context.hostGrants,
    }),
    fixed('run-all', { disabled: !editCells }),
    fixed('run-with-params', {
      disabled: !open || readOnly || !context.runParams,
    }),
    fixed('clear-outputs', { disabled: !editCells }),
    fixed('insert-code', { disabled: !editCells }),
    fixed('insert-markdown', { disabled: !editCells }),
    fixed('expand-source', { disabled: !cells }),
    // Counted from 1, as people count; `go-to-cell` itself takes an index (#1168).
    fixed('go-to-cell-number', {
      prompt: 'Cell number',
      disabled: !cells,
    }),
    fixed('interrupt', { disabled: !open }),
    fixed('restart', { disabled: !open }),
    fixed('restart-run-all', { disabled: !editCells }),
    // By the open notebook's path, as `shutdown-kernel` takes it (#1168).
    fixed('shutdown-kernel', {
      arg: context.path,
      disabled: !open || !context.hasSession,
    }),
    fixed('shutdown-others', {
      disabled: !context.otherSessions,
    }),
    fixed('refresh-kernels', { disabled: !context.connected }),
    ...context.kernels.map(k =>
      app(
        'change-kernel',
        `Change Kernel to ${k.device ? `${k.displayName} ${DEVICE_MARK}` : k.displayName}`,
        'Kernel',
        {
          arg: k.name,
          disabled: !open || readOnly || k.name === context.kernel,
          ...(k.device
            ? {
                ariaLabel: `Change Kernel to ${k.displayName}, ${DEVICE_LABEL}`,
                title: DEVICE_LABEL,
              }
            : {}),
        },
      ),
    ),
    ...SHORTCUTS.filter(s => !LEFT_OUT.has(s.id)).map(s =>
      app(s.id, sentence(s.label), s.group === 'Notebook' ? 'Cell' : s.group, {
        disabled: READ_ONLY_SHORTCUTS.has(s.id) ? !cells : !editCells,
      }),
    ),
    ...context.recents
      .filter(p => p !== context.path)
      // The folder tells two notebooks of one name apart, and filters.
      .map(p => app('open', `Open ${nameOf(p)}`, recentGroup(p), { arg: p, keys: '' })),
    // Through the kernel's language service (#676); F12 and F2 in a cell by default.
    app('go-to-definition', 'Go to Definition', 'Cell', { disabled: !cells }),
    app('rename-symbol', 'Rename Symbol…', 'Cell', { disabled: !editCells, prompt: 'New name' }),
    fixed('toggle-journal', {
      label: context.journal ? 'Open as Notebook' : 'View as Journal',
      disabled: !open,
    }),
    // With the reference up a press shows the tab (#1307), so the row says so.
    fixed('toggle-variables', {
      disabled: !open,
      ...(context.reference ? { label: 'Show Variables' } : {}),
    }),
    fixed('toggle-agent', {
      disabled: !open,
      ...(context.reference ? { label: 'Show Agent' } : {}),
    }),
    fixed('agent-stop', {
      disabled: !context.agentAvailable || !context.agentRunning,
    }),
    fixed('agent-reset', { disabled: !context.agentAvailable }),
    // Switches type errors on or off (#669); the page remembers which.
    fixed('toggle-type-errors'),
    // Switches the live Markdown preview on or off (#672); the page remembers which.
    fixed('toggle-live-markdown'),
    // Wraps long lines in cells instead of scrolling them sideways (#813); the page remembers which.
    fixed('toggle-wrap-code'),
    // The page's own sidebar and inspector (#1166). The apps draw their
    // sidebar, on the app's keys, and send their View commands as `app:`
    // below; the iPhone keeps the page's inspector, since it has no app
    // command handler. The inspector needs a notebook to show anything.
    ...(context.native
      ? []
      : [app('toggle-sidebar', context.sidebarOpen ? 'Hide Sidebar' : 'Show Sidebar', 'View')]),
    ...(context.appCommandsAvailable
      ? []
      : [
          app(
            'toggle-inspector',
            context.inspectorOpen ? 'Hide Inspector' : 'Show Inspector',
            'View',
            { disabled: !open },
          ),
        ]),
    // The app's menus' own commands (#1166), which replace those above.
    ...(context.appCommands ?? [])
      // `key:` rows only name a fixed menu key for the conflict check (#1169).
      .filter(c => !c.id.startsWith('key:') && !isOwnedAppItem(c.id))
      .map(c => ({
        id: `app:${c.id}`,
        label: c.label,
        group: c.group,
        keys: c.keys,
        disabled: !c.enabled,
      })),
    fixed('show-shortcuts'),
    // The Mac lists its own Settings… among `appCommands` (#1167), in its
    // place; the iPad and iPhone, which send none, keep the page's.
    ...((context.appCommands ?? []).some(c => c.id === 'menu:settings')
      ? []
      : [fixed('show-settings')]),
    fixed('connect'),
  ];
  return entries;
}

/** "Recent", with the notebook's folder when it has one. */
function recentGroup(path: string): string {
  const folder = path.split('/').slice(0, -1).join('/');
  return folder ? `Recent · ${folder}` : 'Recent';
}

/** The shortcuts table's label with its first letter raised. */
function sentence(label: string): string {
  return label.charAt(0).toUpperCase() + label.slice(1);
}

/**
 * The entries matching `query`, best first: every word of the query must
 * start a word of the label or group, or appear in the label. Entries
 * whose label starts with the query come first, then those where every
 * word starts a word, then the rest; ties keep the palette's order.
 */
export function filterEntries(entries: PaletteEntry[], query: string): PaletteEntry[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return entries;
  const scored: { entry: PaletteEntry; score: number; index: number }[] = [];
  entries.forEach((entry, index) => {
    const label = entry.label.toLowerCase();
    const haystack = `${label} ${entry.group.toLowerCase()}`;
    const starts = haystack.split(/[^\p{L}\p{N}]+/u).filter(Boolean);
    let score = 0;
    for (const word of words) {
      if (starts.some(s => s.startsWith(word))) score += 2;
      else if (haystack.includes(word)) score += 1;
      else return;
    }
    if (label.startsWith(query.trim().toLowerCase())) score += 10;
    scored.push({ entry, score, index });
  });
  return scored.sort((a, b) => b.score - a.score || a.index - b.index).map(s => s.entry);
}
