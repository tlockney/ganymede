import { EXPORT_FORMATS, EXPORT_LABELS } from './export';

/**
 * The palette's fixed commands that are not in the shortcuts table (#1169):
 * each gets a row in Settings › Shortcuts, with no key until the person
 * assigns one. The palette takes its label and group for these rows from
 * here too, so the two can't drift apart. The state-dependent labels (View
 * as Journal, Open as Notebook) stay in `palette.ts`; the label here is
 * the neutral one Settings shows.
 *
 * Left out: the per-item rows (open a recent notebook or console, change
 * the kernel to each kernel), the app's own `app:` commands (the app runs
 * those on its menus' keys), and the commands that already have a row in
 * `SHORTCUTS`.
 */
export type PaletteCommand = {
  /** The page command it runs. */
  id: string;
  /** Its fixed argument: the format of an export row. */
  arg?: string;
  label: string;
  /** The palette's group for it, and Settings' section. */
  group: string;
  /**
   * Listed only in a browser: the apps draw their own, so the page's row
   * would name a key that does something else there.
   */
  browserOnly?: true;
  /**
   * Its key before the person changes it, as Lumino keystrokes (`Accel` is
   * ⌘ on a Mac, Ctrl elsewhere). Most have none (#1170).
   */
  keys?: readonly (readonly string[])[];
};

export const PALETTE_COMMANDS: readonly PaletteCommand[] = [
  { id: 'new-notebook', label: 'New Notebook', group: 'File' },
  { id: 'open-examples', label: 'Open Example Notebooks', group: 'File' },
  { id: 'new-duckdb-console', label: 'New DuckDB Console', group: 'File' },
  { id: 'clear-recent-consoles', label: 'Clear Recent Consoles', group: 'File' },
  { id: 'rename', label: 'Rename Notebook…', group: 'File' },
  { id: 'download', label: 'Download Notebook', group: 'File' },
  { id: 'publish', label: 'Publish as Web Page…', group: 'File' },
  ...EXPORT_FORMATS.map(f => ({
    id: 'export',
    arg: f,
    label: EXPORT_LABELS[f],
    group: 'File',
  })),
  { id: 'trust', label: 'Trust Notebook', group: 'File' },
  { id: 'notebook-access', label: 'Notebook Access…', group: 'File' },
  { id: 'close-notebook', label: 'Close Notebook', group: 'File' },
  { id: 'clear-recents', label: 'Clear Recent Notebooks', group: 'File' },
  // The page's own sidebar; the apps have their own Find tab.
  { id: 'search-files', label: 'Search Files…', group: 'File', browserOnly: true },

  { id: 'run-all', label: 'Run All Cells', group: 'Cell' },
  { id: 'run-with-params', label: 'Run with Parameters…', group: 'Cell' },
  { id: 'clear-outputs', label: 'Clear All Outputs', group: 'Cell' },
  { id: 'insert-code', label: 'Insert Code Cell', group: 'Cell' },
  { id: 'insert-markdown', label: 'Insert Markdown Cell', group: 'Cell' },
  { id: 'expand-source', label: 'Expand Source', group: 'Cell' },
  // Asks for the number, so its key opens the palette on that prompt.
  { id: 'go-to-cell-number', label: 'Go to Cell…', group: 'Cell' },

  { id: 'interrupt', label: 'Interrupt Kernel', group: 'Kernel' },
  { id: 'restart', label: 'Restart Kernel', group: 'Kernel' },
  { id: 'restart-run-all', label: 'Restart Kernel and Run All Cells', group: 'Kernel' },
  { id: 'shutdown-kernel', label: 'Shut Down Kernel', group: 'Kernel' },
  { id: 'shutdown-others', label: 'Shut Down Other Kernels', group: 'Kernel' },
  { id: 'refresh-kernels', label: 'Refresh Kernel List', group: 'Kernel' },

  { id: 'toggle-journal', label: 'Toggle Journal View', group: 'View' },
  { id: 'toggle-variables', label: 'Show or Hide Variables', group: 'View' },
  { id: 'toggle-agent', label: 'Show or Hide Agent', group: 'View' },
  { id: 'toggle-type-errors', label: 'Show or Hide Type Errors', group: 'View' },
  { id: 'toggle-live-markdown', label: 'Show or Hide Live Markdown Preview', group: 'View' },
  { id: 'toggle-wrap-code', label: 'Wrap Code', group: 'View' },

  { id: 'agent-stop', label: 'Stop Agent', group: 'Agent' },
  { id: 'agent-reset', label: 'New Agent Conversation', group: 'Agent' },

  { id: 'show-settings', label: 'Settings…', group: 'App', browserOnly: true },
  // The page's own view; the apps open the reference in a tab (#1178).
  { id: 'show-reference', label: 'Show API Reference', group: 'Help', browserOnly: true },
  { id: 'connect', label: 'Connect to a Server…', group: 'App' },

  // The read-only list of every key (#1170). It works everywhere, in a cell
  // too; the notebook's H and ? open it in command mode, and Help ›
  // Keyboard Shortcuts in the apps.
  { id: 'show-shortcuts', label: 'Keyboard Shortcuts', group: 'Help', keys: [['Accel Alt /']] },
];

/** The id of a palette command's row in the shortcuts overrides: `palette:<id>[:<arg>]`. */
export const paletteRowId = (c: { id: string; arg?: string }): string =>
  c.arg === undefined ? `palette:${c.id}` : `palette:${c.id}:${c.arg}`;

/** The palette groups that have a row, in the table's order. */
export const PALETTE_GROUPS: readonly string[] = [...new Set(PALETTE_COMMANDS.map(c => c.group))];
