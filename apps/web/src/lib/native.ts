import type { KernelSpec, Session } from '@jupyterlab/services';
import type {
  AgentSnapshot,
  ApprovalDecision,
  ApprovalMode,
  EditDecision,
} from '@ganymede-ui/agent/types';
import type { KernelsRemote } from './kernel-place';
import type { SearchState } from './search';
import type { OutlineItem } from './outline';
import type { NotebookFind } from './notebook-find';
import {
  expandControls,
  shownVariableNodes,
  type VariableNode,
  type VariablePageInfo,
  type VariablesState,
} from './useVariables';
import {
  DEFAULT_PAGE_SIZE,
  PAGE_SIZES,
  compactValueText,
  valueTone,
  variableBadge,
  type CollectionKind,
  type CollectionSortBy,
  type EntryKind,
  type InspectorCapabilities,
  type RootSort,
  type SortDir,
  type ValueTone,
} from './variables';
/**
 * The Mac app's document window (#132): the page tells it which notebook is
 * open and whether it has unsaved edits, through the `document` script
 * message handler the app registers, and the app asks the page to save
 * (File > Save, and before a window closes or the app quits) through
 * `window.ganymede.save()`. In a browser there is no handler and these do
 * nothing.
 */

/** What the page posts: the notebook's path on the server, or null. */
export type DocumentMessage = { path: string | null; dirty: boolean };

/**
 * What the app calls. `save` saves the open notebook; true when it is
 * saved. `command` runs one of the page's commands (#205): an id from
 * `PAGE_COMMANDS` or the shortcuts table, with an argument for those that
 * take one; false when the page has no such command or nothing to run it on.
 * `before`, in milliseconds since the epoch (`Date.now()`), is when the app
 * stops waiting for the answer: `insert-snippet` inserts nothing after it and
 * answers false (#1487). Other commands ignore it.
 */
export type NativeHooks = {
  save(): Promise<boolean>;
  command(id: string, arg?: string, before?: number): Promise<boolean>;
  /**
   * A call that answers with a value: the agent's settings for the app
   * (#210, `native-agent.ts`), or `add-examples`, which copies the examples
   * into `Examples` in the folder it takes unless one is there and answers
   * its path or null (#463).
   */
  call(id: string, arg?: string): Promise<unknown>;
};

/**
 * The commands the page runs for the app beside the notebook's own (the
 * shortcuts table's ids, such as `run-cell` or `move-up`). Those marked
 * `arg` take one: a path, a folder, a new name, a cell type or a kernel
 * name. `shutdown-kernel` takes a running session's id or its notebook's
 * path; `shutdown-others` shuts down every kernel but the open notebook's.
 * `search` takes a `SearchRequest` as JSON (an empty query ends it), and
 * `clear-recents` empties the Recents list (#240). `refresh-kernels` asks
 * the server for its kernelspecs again (#350). `go-to-cell` takes a
 * cell's index, as `PageState.outline` gives it (#212); `find-in-notebook`
 * takes the query the Mac or iPad app's Find field holds (an empty one clears
 * it) and answers with `PageState.notebookFind` (#879).
 * `close-notebook` closes the open notebook after saving it, and asks first when
 * the save fails, as opening another does; `close` doesn't ask (#1168).
 * `go-to-cell-number` takes the number a person counts by (1 is the first
 * cell) and goes to that cell, quietly doing nothing for text that isn't one in
 * range (#1168); `search-files` opens the page's own sidebar on its file search
 * and focuses the field, which the apps' sidebars don't have (#1168).
 * `show-reference` shows the API Reference over the page's main view in a
 * browser, which the apps open in a tab of their own (#1178).
 * `watch-memory` takes `on` or `off`: whether the app's Running list shows,
 * so the page asks the server for each kernel's memory and posts it in
 * `RunningSession.memory` (#241).
 * `new-text-file` makes an empty text file, named by its argument, in the
 * page's current folder and opens it in the text editor (#1599); without an
 * argument it asks for the name in the command palette.
 * `open-examples` copies the example notebooks into a new folder in the
 * folder it takes, and opens the first (#414).
 * `new-duckdb-console` opens the DuckDB console in the page, for the folder
 * it takes ('' is the root), and closes the open notebook (#679). In a page
 * that can open tabs (`canOpenTabs`, the Mac app) it asks the app for a new
 * console tab instead (`openTab`, #729) and the page's own content stays.
 * `open-console` takes the id of a recent console (`PageState.consoles`) and
 * opens it again, as a tab or in the page (#735); `clear-recent-consoles`
 * empties that list. `rename` names the console while one shows, as it
 * renames the open notebook.
 * `toggle-type-errors` turns type errors in TypeScript and JavaScript cells
 * on or off (#669). `toggle-live-markdown` does the same for the live
 * Markdown preview in Markdown cells (#672). `toggle-wrap-code` turns the
 * wrapping of long lines in cells on or off (#813). `toggle-emmet-tab` turns
 * Emmet's Tab on or off, and `expand-abbreviation` and `wrap-with-abbreviation`
 * (which takes the abbreviation, and without one asks for it) act at the
 * cursor of the code cell or text file (#1526).
 * `window-active` takes `on` or `off`: whether the app's window for this page
 * is in front and key, which `document.hasFocus()` can't say in a web view
 * (journal notifications stay quiet for the journal in view, #1391).
 * `on-screen-keyboard` takes `on` or `off`: whether the iPhone app sees the
 * on-screen keyboard up, which decides the key row in place of the page's
 * own measure, as the app's bars hide with it (`PageState.editingCell`,
 * ganymede#1241). Only the iPhone app sends it, and always as the page becomes
 * ready: that is how the page knows it is there (`appFollowsKeyboard`).
 * `restart-run-all` restarts the kernel, then runs every cell (#812).
 * `insert-snippet` takes `{ code, language }` as JSON (the API reference's
 * example) and adds it as a code cell below the active cell (#1186).
 * `toggle-journal` switches the open notebook between the journal view and
 * the notebook (#184); `PageState.journal` says which shows (#724).
 * `go-to-definition` and `rename-symbol` act on the name at the open
 * notebook's active cell, through the kernel's language service (#676);
 * `rename-symbol` takes the new name, and without one asks for it.
 * `inspect-variables` takes `on` or `off`: whether the app's inspector
 * shows the Variables view, so the page reads the variables and posts them
 * as `PageState.variables` (#249). `toggle-variable` expands or collapses
 * a row: its `path`, as JSON. `page-variable` pages an expanded or focused
 * collection: `{ path, start, count? }` as JSON (#1085). `focus-variable`
 * drills into a collection (or returns to Globals with `[]`): its `path`
 * as JSON (#1085). `expand-all-variables` expands every expandable row the
 * inspector shows, and the pinned watches, three levels down, loading at most
 * 100 containers per press; `collapse-all-variables` collapses them all. Neither
 * takes an argument or touches the expression result (#1195).
 * `toggle-agent` shows or hides the browser Agent panel (#123).
 * `app-commands` takes a JSON array of the app's own commands (`AppCommand`)
 * for the command palette (#1166); `toggle-sidebar` and `toggle-inspector`
 * show or hide the page's own sidebar and inspector. The page's sidebar is
 * a browser's, since the apps draw theirs; its inspector is a browser's and
 * the iPhone's, which has no app command handler (`canRunAppCommands`).
 * `agent-open` takes `on` or `off`: whether the app's inspector shows the
 * Agent tab, so the page posts `AgentSnapshot` updates to the `agent`
 * handler (#123, #249). `agent-send` takes a prompt string, `agent-stop`
 * aborts the active run, `agent-approve` takes `{ id, decision }` JSON,
 * `agent-edit` takes `{ id, decision }` JSON, `agent-mode` takes an approval
 * mode (`ask` | `notebook` | `full`, #1121), and `agent-reset` starts a new
 * conversation.
 */
export const PAGE_COMMANDS = {
  open: 'arg',
  close: '',
  'close-notebook': '',
  rename: 'arg',
  'shutdown-kernel': 'arg',
  'shutdown-others': '',
  'new-notebook': 'arg',
  'new-text-file': 'arg',
  'open-examples': 'arg',
  'new-duckdb-console': 'arg',
  'open-console': 'arg',
  'clear-recent-consoles': '',
  save: '',
  download: '',
  publish: '',
  export: 'arg',
  'notebook-access': '',
  trust: '',
  run: '',
  'run-all': '',
  'clear-outputs': '',
  'run-with-params': '',
  interrupt: '',
  restart: '',
  'restart-run-all': '',
  'insert-code': '',
  'insert-markdown': '',
  'insert-snippet': 'arg',
  'cell-type': 'arg',
  'change-kernel': 'arg',
  'show-shortcuts': '',
  'show-settings': '',
  'command-palette': '',
  'toggle-journal': '',
  'toggle-variables': '',
  'toggle-agent': '',
  'toggle-type-errors': '',
  'go-to-definition': '',
  'rename-symbol': 'arg',
  'toggle-live-markdown': '',
  'toggle-wrap-code': '',
  'toggle-emmet-tab': '',
  'expand-abbreviation': '',
  'wrap-with-abbreviation': 'arg',
  connect: '',
  search: 'arg',
  'clear-recents': '',
  'refresh-kernels': '',
  'file-moved': 'arg',
  'go-to-cell': 'arg',
  'go-to-cell-number': 'arg',
  'search-files': '',
  'show-reference': '',
  'find-in-notebook': 'arg',
  'watch-memory': 'arg',
  'window-active': 'arg',
  'on-screen-keyboard': 'arg',
  'inspect-variables': 'arg',
  'toggle-variable': 'arg',
  'page-variable': 'arg',
  'focus-variable': 'arg',
  'expand-all-variables': '',
  'collapse-all-variables': '',
  'query-variables': 'arg',
  'eval-variable': 'arg',
  'dismiss-eval-variable': '',
  'pin-variable': 'arg',
  'unpin-variable': 'arg',
  'expand-variable': 'arg',
  'app-commands': 'arg',
  'toggle-sidebar': '',
  'toggle-inspector': '',
  'agent-open': 'arg',
  'agent-send': 'arg',
  'agent-stop': '',
  'agent-approve': 'arg',
  'agent-edit': 'arg',
  'agent-mode': 'arg',
  'agent-reset': '',
  'review-recovery': '',
} as const;

/** What the app's sidebar searches for (#240): the `search` command's argument. */
export type SearchRequest = {
  query: string;
  /** The folder to search in and below, as a server path; '' for the root. */
  dir?: string;
  /** Also search what the notebooks say. */
  contents?: boolean;
};

/** The `search` command's argument, or null when it isn't one. */
export function searchRequest(arg: string | undefined): SearchRequest | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { query, dir, contents } = value as Record<string, unknown>;
    if (typeof query !== 'string') return null;
    return {
      query,
      dir: typeof dir === 'string' ? dir.replace(/^\/+|\/+$/g, '') : '',
      contents: contents === true,
    };
  } catch {
    return null;
  }
}

/**
 * The `file-moved` command's argument: a file or folder the app renamed
 * (`to`) or deleted (`to: null`) itself, not through the contents API, so
 * the page's Recents follow it (#240). `at` is when, in ms: a page still
 * loading hears of it late (#1226). `id`, from the Mac app, is what the page
 * confirms once it has applied it (#1232). Null when it isn't one.
 */
export function fileMove(
  arg: string | undefined,
): { from: string; to: string | null; at?: number; id?: string } | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { from, to, at, id } = value as Record<string, unknown>;
    if (typeof from !== 'string' || !from) return null;
    if (to !== null && (typeof to !== 'string' || !to)) return null;
    return {
      from,
      to,
      ...(typeof at === 'number' ? { at } : {}),
      ...(typeof id === 'string' && id ? { id } : {}),
    };
  } catch {
    return null;
  }
}

/**
 * The `insert-snippet` command's argument (#1186): a fenced example the app's
 * API Reference posted for the notebook to insert as a code cell, as JSON
 * `{ code, language }`. Null when it isn't one.
 */
export function referenceSnippet(
  arg: string | undefined,
): { code: string; language: string } | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { code, language } = value as Record<string, unknown>;
    if (typeof code !== 'string') return null;
    return { code, language: typeof language === 'string' ? language : 'typescript' };
  } catch {
    return null;
  }
}

/**
 * A command the app's menus own, listed in the palette (#1166). The app
 * sends a JSON array of them with its `app-commands` command, and the page
 * runs one by its `id` through the `appCommand` handler.
 */
export type AppCommand = {
  /** e.g. 'toggle-sidebar', 'toggle-inspector'. */
  id: string;
  /** Its current label: 'Hide Sidebar' or 'Show Sidebar'. */
  label: string;
  /** The palette group: 'View'. */
  group: string;
  /** The menu's key as the app writes it now (the person's, if set): '⌃⌘S'; '' for none. */
  keys: string;
  enabled: boolean;
  /**
   * The menu's own key as a Lumino keystroke ('Accel Ctrl S'), what Reset
   * restores (#1169); '' for none. An app that sends none can't take keys.
   */
  keystroke?: string;
  /**
   * Whether the person can give it a key in Settings (#1169): false for the
   * system's own menu items, which the app doesn't draw.
   */
  rebindable?: boolean;
};

/**
 * The `app-commands` command's argument (#1166): the app's commands for the
 * palette, or null when it isn't an array. Items missing a field, or with one
 * of the wrong type, are dropped; the rest are kept.
 */
export function appCommands(arg: string | undefined): AppCommand[] | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!Array.isArray(value)) return null;
    const commands: AppCommand[] = [];
    for (const item of value) {
      if (!item || typeof item !== 'object') continue;
      const { id, label, group, keys, enabled } = item as Record<string, unknown>;
      if (typeof id !== 'string' || !id) continue;
      if (typeof label !== 'string' || !label) continue;
      if (typeof group !== 'string') continue;
      if (typeof keys !== 'string') continue;
      if (typeof enabled !== 'boolean') continue;
      const { keystroke, rebindable } = item as Record<string, unknown>;
      commands.push({
        id,
        label,
        group,
        keys,
        enabled,
        keystroke: typeof keystroke === 'string' ? keystroke : '',
        // An app that doesn't say can't apply a key.
        rebindable: rebindable === true,
      });
    }
    return commands;
  } catch {
    return null;
  }
}

/**
 * What the page posts to the app's `state` handler whenever any of it
 * changes, so native toolbars and menus can show and enable themselves.
 */
export type PageState = {
  /** The open notebook's server path, or null. */
  path: string | null;
  /**
   * The open notebook's display title when it has one (#867, #892): its
   * `metadata.title`, else its first `#` heading's text; null otherwise,
   * for the file's name. What the app's window calls it, where the file's
   * name isn't the title.
   */
  title: string | null;
  dirty: boolean;
  /** The kernel's state (`idle`, `busy`, `none`, …); null with no notebook open. */
  status: string | null;
  /** The running kernel or the one that will be started, by name. */
  kernel: string | null;
  /** That kernel's display name, or what the file asks for when it isn't installed. */
  kernelDisplayName: string | null;
  /**
   * The notebook's language, from the running kernel's kernelspec, else the
   * file's `metadata.kernelspec.language`, else its
   * `metadata.language_info.name` (#867): what the app's Mac chip calls it,
   * as "TypeScript" where the kernel's display name says "TypeScript
   * (in app)". Null when neither names one.
   */
  kernelLanguage: string | null;
  /**
   * The running kernel's implementation and version, from its
   * `kernel_info_reply` ("cdp-kernel 0.14.0 · node 24.11.0", #693); null
   * with no kernel running or none reported.
   */
  kernelVersionLine: string | null;
  /** True when the file's kernel isn't installed here. */
  kernelMissing: boolean;
  /**
   * Saving is locked because the file changed on disk (#367): the status
   * line's "Locked" (#812).
   */
  locked: boolean;
  /**
   * Read-only because another Ganymede server on this machine owns the
   * notebook (#839): the native toolbar disables Run and cell edits.
   */
  readOnly: boolean;
  /** Room save failed or a server recovery copy needs review (#831). */
  saveAttention?: boolean;
  /** A save write is currently in flight (#808). */
  saving?: boolean;
  /** Offline/disconnected with unsaved or local-recovery edits not yet synced (#808). */
  offlineEdits?: boolean;
  /**
   * What the open notebook's or journal's room says of its machine's server
   * (#1464): `true` = stopped, as the page's banner says (#1383: shut down,
   * or unreachable for 30 s); `false` = the room is live; absent = no news
   * (no room, or down but not yet stopped). The sidebar's caption follows it.
   */
  serverStopped?: boolean;
  /** A save attempt timed out or dropped before confirmation, until a later save succeeds (#808). */
  saveUnconfirmed?: boolean;
  trusted: boolean;
  /** Whether Notebook Access works here: a Ganymede server that runs the kernels. */
  hostGrants: boolean;
  /**
   * Whether Publish as Web Page (#563) and Export as Markdown or Script
   * (#582) work here: a server, which makes them from the file.
   */
  publish: boolean;
  /** Whether Run with Parameters works here: a Ganymede server that runs the kernels. */
  runParams: boolean;
  /** What the notebook asks for that its grant doesn't give (`missingWants`). */
  accessWanted: string[];
  /** The active cell's type. */
  cellType: string | null;
  /**
   * Whether a cell's editor has the focus in edit mode and the key row can
   * show for it (ganymede#1241): with the on-screen keyboard up, the iPhone
   * app then hides its bars. False while the page is pinch zoomed, when the
   * row hides, and in the journal and a read-only notebook.
   */
  editingCell?: boolean;
  /**
   * Whether the page's own text editor has the focus and can show the key row
   * (ganymede#1624): with the on-screen keyboard up, the iPhone app then
   * leaves out the system's form bar. Its own bars stay.
   */
  editingText?: boolean;
  /**
   * The Wrap Code switch (#813), which the app keeps for its own text editor
   * (file.html, ganymede#1502): that page is another origin, without this
   * one's storage.
   */
  wrapCode?: boolean;
  /** Expand Emmet Abbreviations with Tab (#1526), kept by the app as Wrap Code is. */
  emmetTab?: boolean;
  /** Show Type Errors (#669), which the text editor's marks follow too (#1570). */
  typeErrors?: boolean;
  /**
   * The 0-based index of the active cell in Notebook view, or the current
   * visible reading cell in Journal view (#913); null when no notebook is open
   * or it has no cells.
   */
  activeCell: number | null;
  /** Total number of cells in the open notebook (#913); 0 when none is open. */
  cellCount: number;
  /**
   * Whether the notebook at `path` has opened (#1211): false while it is
   * still opening, when `path` is already set but no command can act on it.
   */
  notebookOpen: boolean;
  /** Number of code cells whose `execution_count != null` (#913); 0 when none is open. */
  ranCellCount: number;
  /** Whether the open notebook shows as a journal (#184, #724): the app's View as Journal / Open as Notebook. */
  journal: boolean;
  /** Whether the open notebook is a journal (`metadata.ganymede.journal` or agent cells): gates the toolbar's Notebook | Journal switch. */
  isJournal: boolean;
  /** Whether Live Markdown preview is on in Markdown cells (#672, #673): the View menu toggle. */
  liveMarkdown: boolean;
  /**
   * The kernels a notebook can switch to; `device` marks those that offer
   * the device API (#648), and `gateway` names the remote a kernel runs on
   * (#832) — absent for this server's own.
   */
  kernels: { name: string; displayName: string; device: boolean; gateway?: string }[];
  /**
   * The remote the server runs kernels on, as `/api/kernelspecs` says
   * (ganymede#969, #832), or null when they run here, the page hasn't
   * asked yet, or the server predates it.
   */
  kernelsRemote: KernelsRemote | null;
  /** Where kernels run: the backend's label and detail, or null before it connects. */
  backend: { label: string; detail: string } | null;
  /** The backend's running sessions: each notebook with a kernel (#225). */
  running: RunningSession[];
  /** The notebooks opened last on this backend, newest first (#240). */
  recents: string[];
  /** The DuckDB console the page shows, or null (#735): its record's id and its name. */
  console: { id: string; name: string } | null;
  /** The recent DuckDB consoles on this backend, most recent first (#735). */
  consoles: { id: string; name: string; folder: string }[];
  /** The app's sidebar search and what it found, or null with none (#240). */
  search: PageSearch | null;
  /** The open notebook's headings, for the app's Outline (#212); empty with none. */
  outline: OutlineItem[];
  /**
   * The open notebook's matches for the Mac and iPad apps' Find tab (#879), or
   * null while its field is empty; the `find-in-notebook` command's answer.
   */
  notebookFind: NotebookFind | null;
  /** The kernel's variables while the app's inspector shows them (#249), or null. */
  variables: PageVariables | null;
  /**
   * The ids of the sidebar moves this page has applied, or found applied
   * (#1232): the app then forgets them. Left out when there are none.
   */
  heardMoves?: string[];
};

/** Pagination state for an expanded or focused container in `PageState.variables` (#1085). */
export type PageVariablePager = VariablePageInfo & {
  /** The container's path from the top: `page-variable` takes this with `start`. */
  path: string[];
};

/** Filter, sort, and visibility snapshot posted to the native Variables inspector (#1087). */
export type PageVariablesQuery = {
  rootFilter: string;
  rootSort: RootSort;
  hideFunctions: boolean;
  collectionFilter: string;
  collectionSortBy: CollectionSortBy;
  collectionSortDir: SortDir;
  hiddenFunctionCount?: number;
  collectionClientFallback?: boolean;
};

/** Ephemeral read-only expression bar result posted to the native inspector (#1087). */
export type PageVariableEval = {
  kind: 'loading' | 'result' | 'error';
  expression: string;
  rows?: PageVariable[];
  message?: string;
  hint?: string;
  sideEffect?: boolean;
};

/** Pinned watch expression entry posted to the native inspector (#1087). */
export type PagePinnedVariable = {
  id: string;
  expression: string;
  loading?: boolean;
  rows?: PageVariable[];
  error?: string;
  hint?: string;
  sideEffect?: boolean;
};

/** The Variables view's rows, flattened in order, for the app's inspector (#249, #1085, #1087). */
export type PageVariables = {
  state: VariablesState['kind'];
  /** What went wrong, with `state` `error`. */
  message: string | null;
  rows: PageVariable[];
  /** Focused container's breadcrumb path from the top; absent or empty at Globals (#1085). */
  focusPath?: string[];
  /** Pager pinned to the footer when focused on a multi-page collection (#1085). */
  focusPager?: PageVariablePager;
  /** True while the focused container's current page is loading (#1085). */
  focusLoading?: boolean;
  /** Optional inspector capabilities advertised by the kernel (#1085). */
  capabilities?: InspectorCapabilities;
  /** Active filter, sort, and function-visibility state (#1087). */
  query?: PageVariablesQuery;
  /** Ephemeral expression bar evaluation state (#1087). */
  evalResult?: PageVariableEval | null;
  /** Pinned watch expressions (#1087). */
  pinned?: PagePinnedVariable[];
  /** A shown row or pinned watch can be expanded and Expand All isn't running (#1195). */
  canExpandAll?: boolean;
  /** A shown row, a descendant, or a pinned tree has an expanded row (#1195). */
  canCollapseAll?: boolean;
  /** Expand All is running; present only then (#1195). The native apps don't read it: `canExpandAll` already accounts for it. */
  expandingAll?: boolean;
};

export type PageVariable = {
  name: string;
  type: string;
  value: string;
  /** Its names from the top: the `toggle-variable` command's argument. */
  path: string[];
  depth: number;
  /** It has members to show. */
  expandable: boolean;
  expanded: boolean;
  /** `'variable'` (default when absent) or `'pager'` for an inline pager row (#1085). */
  rowKind?: 'variable' | 'pager';
  /** Compact container count badge (`[5]`, `Map(5,000)`, `{6}`, `DF`). */
  badge?: string;
  /** Compact display value without repeating a bare type/size badge. */
  displayValue?: string;
  /** Semantic color tone for the value preview. */
  tone?: ValueTone;
  collectionKind?: CollectionKind;
  entryKind?: EntryKind;
  evaluateName?: string;
  loading?: boolean;
  /** Present when `rowKind === 'pager'`. */
  pager?: PageVariablePager;
};

function flattenVariableNodes(
  nodes: VariableNode[],
  expanded: (node: VariableNode) => boolean,
  startDepth = 0,
): PageVariable[] {
  const rows: PageVariable[] = [];
  const add = (list: VariableNode[], depth: number) => {
    for (const node of list) {
      const open = !!node.variablesReference && expanded(node);
      const badge = variableBadge(node);
      const displayValue = compactValueText(node);
      const tone = valueTone(node);
      rows.push({
        name: node.name,
        type: node.type,
        value: node.value,
        path: node.path,
        depth,
        expandable: !!node.variablesReference,
        expanded: open,
        ...(badge ? { badge } : {}),
        ...(displayValue !== node.value ? { displayValue } : {}),
        tone,
        ...(node.collectionKind ? { collectionKind: node.collectionKind } : {}),
        ...(node.entryKind ? { entryKind: node.entryKind } : {}),
        ...(node.evaluateName ? { evaluateName: node.evaluateName } : {}),
        ...(node.loading ? { loading: true } : {}),
      });
      if (open && node.children) {
        add(node.children, depth + 1);
        if (node.page && node.page.total > node.page.pageSize) {
          rows.push({
            rowKind: 'pager',
            name: '',
            type: '',
            value: '',
            path: node.path,
            depth: depth + 1,
            expandable: false,
            expanded: false,
            ...(node.loading ? { loading: true } : {}),
            pager: { path: node.path, ...node.page },
          });
        }
      }
    }
  };
  add(nodes, startDepth);
  return rows;
}

/** `PageState.variables` from the Variables hook's state. Pure. */
export function pageVariables(
  state: VariablesState,
  expanded: (node: VariableNode) => boolean,
  expandingAll = false,
): PageVariables {
  if (state.kind !== 'ready') {
    return {
      state: state.kind,
      message: state.kind === 'error' ? state.message : null,
      rows: [],
    };
  }

  const q = state.query;
  const shown = shownVariableNodes(state);
  const { focused, hiddenFunctionCount, collectionClientFallback } = shown;
  const visibleNodes = shown.nodes;

  const rows = flattenVariableNodes(visibleNodes, expanded, 0);

  const { canExpandAll, canCollapseAll } = expandControls(
    state,
    expanded,
    expandingAll,
    visibleNodes,
  );

  const focusPager =
    focused?.page &&
    (focused.page.total > PAGE_SIZES[0] ||
      focused.page.pageSize !== DEFAULT_PAGE_SIZE ||
      (focused.page.unfilteredTotal !== undefined && focused.page.unfilteredTotal > PAGE_SIZES[0]))
      ? { path: focused.path, ...focused.page }
      : undefined;

  const queryPayload: PageVariablesQuery | undefined = q
    ? {
        ...q,
        ...(hiddenFunctionCount !== undefined ? { hiddenFunctionCount } : {}),
        ...(collectionClientFallback ? { collectionClientFallback: true } : {}),
      }
    : undefined;

  const evalResult: PageVariableEval | undefined = state.evalState
    ? state.evalState.kind === 'loading'
      ? { kind: 'loading', expression: state.evalState.expression }
      : state.evalState.kind === 'result'
        ? {
            kind: 'result',
            expression: state.evalState.expression,
            rows: flattenVariableNodes([state.evalState.node], expanded, 0),
          }
        : {
            kind: 'error',
            expression: state.evalState.expression,
            message: state.evalState.message,
            ...(state.evalState.hint ? { hint: state.evalState.hint } : {}),
            sideEffect: state.evalState.sideEffect,
          }
    : undefined;

  const pinned: PagePinnedVariable[] | undefined =
    state.pinned && state.pinned.length > 0
      ? state.pinned.map(entry => ({
          id: entry.id,
          expression: entry.expression,
          ...(entry.loading ? { loading: true } : {}),
          ...(entry.node ? { rows: flattenVariableNodes([entry.node], expanded, 0) } : {}),
          ...(entry.error ? { error: entry.error } : {}),
          ...(entry.hint ? { hint: entry.hint } : {}),
          ...(entry.sideEffect ? { sideEffect: true } : {}),
        }))
      : undefined;

  return {
    state: state.kind,
    message: null,
    rows,
    ...(focused ? { focusPath: focused.path } : {}),
    ...(focusPager ? { focusPager } : {}),
    ...(focused?.loading ? { focusLoading: true } : {}),
    ...(state.capabilities ? { capabilities: state.capabilities } : {}),
    ...(queryPayload ? { query: queryPayload } : {}),
    ...(evalResult ? { evalResult } : {}),
    ...(pinned ? { pinned } : {}),
    canExpandAll,
    canCollapseAll,
    ...(expandingAll ? { expandingAll: true } : {}),
  };
}

/** The `toggle-variable` command's argument: a row's path, or null when it isn't one. */
export function variablePath(arg: string | undefined): string[] | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!Array.isArray(value) || !value.length) return null;
    return value.every(v => typeof v === 'string') ? (value as string[]) : null;
  } catch {
    return null;
  }
}

/** The `focus-variable` command's argument: a path (`[]` for Globals), or null when invalid. */
export function variableFocusPath(arg: string | undefined): string[] | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!Array.isArray(value)) return null;
    return value.every(v => typeof v === 'string') ? (value as string[]) : null;
  } catch {
    return null;
  }
}

export type VariablePageRequest = {
  path: string[];
  start: number;
  count?: number;
};

/** The `page-variable` command's argument: `{ path, start, count? }`, or null when invalid. */
export function variablePageRequest(arg: string | undefined): VariablePageRequest | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { path, start, count } = value as Record<string, unknown>;
    if (!Array.isArray(path) || !path.length || !path.every(v => typeof v === 'string')) {
      return null;
    }
    if (typeof start !== 'number' || !Number.isInteger(start) || start < 0) return null;
    if (
      count !== undefined &&
      (typeof count !== 'number' || !Number.isInteger(count) || count < 1)
    ) {
      return null;
    }
    return { path: path as string[], start, ...(count !== undefined ? { count } : {}) };
  } catch {
    return null;
  }
}

export type VariableQueryUpdate = {
  rootFilter?: string;
  rootSort?: RootSort;
  hideFunctions?: boolean;
  collectionFilter?: string;
  collectionSortBy?: CollectionSortBy;
  collectionSortDir?: SortDir;
};

const ROOT_SORTS = new Set<string>(['name-asc', 'name-desc', 'type', 'size']);
const COLLECTION_SORTS = new Set<string>(['natural', 'key', 'value']);
const SORT_DIRS = new Set<string>(['asc', 'desc']);

/** The `query-variables` command's argument: partial filter/sort/visibility update, or null when invalid (#1087). */
export function variableQueryUpdate(arg: string | undefined): VariableQueryUpdate | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
    const raw = value as Record<string, unknown>;
    const update: VariableQueryUpdate = {};
    if (raw.rootFilter !== undefined) {
      if (typeof raw.rootFilter !== 'string') return null;
      update.rootFilter = raw.rootFilter;
    }
    if (raw.rootSort !== undefined) {
      if (typeof raw.rootSort !== 'string' || !ROOT_SORTS.has(raw.rootSort)) return null;
      update.rootSort = raw.rootSort as RootSort;
    }
    if (raw.hideFunctions !== undefined) {
      if (typeof raw.hideFunctions !== 'boolean') return null;
      update.hideFunctions = raw.hideFunctions;
    }
    if (raw.collectionFilter !== undefined) {
      if (typeof raw.collectionFilter !== 'string') return null;
      update.collectionFilter = raw.collectionFilter;
    }
    if (raw.collectionSortBy !== undefined) {
      if (typeof raw.collectionSortBy !== 'string' || !COLLECTION_SORTS.has(raw.collectionSortBy)) {
        return null;
      }
      update.collectionSortBy = raw.collectionSortBy as CollectionSortBy;
    }
    if (raw.collectionSortDir !== undefined) {
      if (typeof raw.collectionSortDir !== 'string' || !SORT_DIRS.has(raw.collectionSortDir)) {
        return null;
      }
      update.collectionSortDir = raw.collectionSortDir as SortDir;
    }
    return Object.keys(update).length > 0 ? update : null;
  } catch {
    return null;
  }
}

const APPROVAL_DECISIONS: ReadonlySet<string> = new Set<ApprovalDecision>([
  'allow_once',
  'allow_session',
  'deny',
]);

/** The `agent-approve` command's argument: `{ id, decision }`, or null when invalid. */
export function agentApprovalArg(
  arg: string | undefined,
): { id: string; decision: ApprovalDecision } | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { id, decision } = value as Record<string, unknown>;
    if (typeof id !== 'string' || !id) return null;
    if (typeof decision !== 'string' || !APPROVAL_DECISIONS.has(decision)) return null;
    return { id, decision: decision as ApprovalDecision };
  } catch {
    return null;
  }
}

const EDIT_DECISIONS: ReadonlySet<string> = new Set<EditDecision>(['accept', 'reject']);

/** The `agent-edit` command's argument: `{ id, decision }`, or null when invalid. */
export function agentEditArg(
  arg: string | undefined,
): { id: string; decision: EditDecision } | null {
  if (!arg) return null;
  try {
    const value: unknown = JSON.parse(arg);
    if (!value || typeof value !== 'object') return null;
    const { id, decision } = value as Record<string, unknown>;
    if (typeof id !== 'string' || !id) return null;
    if (typeof decision !== 'string' || !EDIT_DECISIONS.has(decision)) return null;
    return { id, decision: decision as EditDecision };
  } catch {
    return null;
  }
}

const APPROVAL_MODES_SET: ReadonlySet<string> = new Set<ApprovalMode>(['ask', 'notebook', 'full']);

/** The `agent-mode` command's argument (`'ask' | 'notebook' | 'full'`), or null when invalid (#1121). */
export function agentModeArg(arg: string | undefined): ApprovalMode | null {
  if (typeof arg !== 'string') return null;
  return APPROVAL_MODES_SET.has(arg) ? (arg as ApprovalMode) : null;
}

/** A sidebar search's results, as the page's sidebar shows them (#215, #240). */
export type PageSearch = {
  query: string;
  matches: { path: string; name: string; type: string; snippet: string | null }[];
  searching: boolean;
  /** A limit stopped the search short. */
  truncated: boolean;
  error: string | null;
  /**
   * Whether the app can open a file that isn't a notebook: only from its
   * own server, as the page's sidebar offers it (`editsFiles`).
   */
  opensFiles: boolean;
};

/** `PageState.search` from the search hook's state, for `query`. */
export function pageSearch(
  query: string,
  state: SearchState,
  opensFiles = false,
): PageSearch | null {
  if (!query.trim()) return null;
  return {
    query,
    opensFiles,
    matches: state.matches.map(m => ({
      path: m.item.path,
      name: m.item.name,
      type: m.item.type,
      snippet: m.snippet ?? null,
    })),
    searching: state.searching,
    truncated: state.truncated,
    error: state.error ?? null,
  };
}

export type RunningSession = {
  id: string;
  /** The notebook's server path. */
  path: string;
  /** The kernel's display name, or its name when it has no spec here. */
  kernel: string | null;
  /** The kernel's execution state as the server last reported it, or null. */
  state: string | null;
  /** The kernel's id, for its log (#248), or null with no kernel. */
  kernelId: string | null;
  /**
   * The kernel's memory in bytes while the app's Running list asks for it
   * (#241); null otherwise, or when the server can't say.
   */
  memory: number | null;
};

/** `PageState.running` from the backend's sessions. */
export function runningSessions(
  sessions: Iterable<Session.IModel>,
  specs?: KernelSpec.ISpecModels | null,
  memory?: ReadonlyMap<string, number>,
): RunningSession[] {
  return [...sessions].map(s => {
    const name = s.kernel?.name;
    return {
      id: s.id,
      path: s.path,
      kernel: name ? (specs?.kernelspecs[name]?.display_name ?? name) : null,
      state: (s.kernel as { execution_state?: string } | null)?.execution_state ?? null,
      kernelId: s.kernel?.id ?? null,
      memory: (s.kernel && memory?.get(s.kernel.id)) ?? null,
    };
  });
}

declare global {
  interface Window {
    ganymede?: NativeHooks;
  }
}

type MessageHandler = { postMessage(message: unknown): void };

function handler(name: string): MessageHandler | undefined {
  const webkit = (globalThis as { webkit?: { messageHandlers?: Record<string, MessageHandler> } })
    .webkit;
  return webkit?.messageHandlers?.[name];
}

export function postDocument(message: DocumentMessage): void {
  handler('document')?.postMessage(message);
}

/**
 * The tabs of the Apple apps' Settings (#332): the app keeps the agent's
 * settings, the keyboard shortcuts and where kernels run in one place.
 */
export type SettingsTab =
  'general' | 'appearance' | 'kernels' | 'remotes' | 'agent' | 'shortcuts' | 'device';

/**
 * Asks the app to show its Settings at `tab`; false in a browser, which
 * has no `settings` handler, so the page shows its own sheet instead.
 */
export function showAppSettings(tab: SettingsTab): boolean {
  const h = handler('settings');
  if (!h) return false;
  h.postMessage(tab);
  return true;
}

/** The tabs of the Apple apps' native inspector (#123, #249, #276). */
export type InspectorTab = 'variables' | 'agent';

/**
 * Asks the app to toggle its native inspector on `tab`; false in a browser
 * (or on iPhone, which has no `inspector` handler), so the page toggles its
 * own inspector panel instead.
 */
export function showNativeInspector(tab: InspectorTab): boolean {
  const h = handler('inspector');
  if (!h) return false;
  h.postMessage(tab);
  return true;
}

/** Tells the app what it shows: see `PageState`. */
export function postState(state: PageState): void {
  handler('state')?.postMessage(state);
}

/**
 * Asks the app to run one of its own commands (#1166), the palette's
 * `app:<id>` entries: false in a browser, which has no `appCommand` handler
 * and runs the page's own commands instead.
 */
export function runAppCommand(id: string): boolean {
  const h = handler('appCommand');
  if (!h) return false;
  h.postMessage({ id });
  return true;
}

/**
 * Tells the app the keys the person gave its own commands (#1169): by
 * command id, a Lumino keystroke for a key, `''` for none, and `null` for
 * the app's own key. Only the ids it names change. False when there is no
 * `appCommand` handler, as in a browser.
 */
export function postAppCommandKeys(keys: Record<string, string | null>): boolean {
  const h = handler('appCommand');
  if (!h) return false;
  h.postMessage({ id: 'app-command-keys', keys });
  return true;
}

/**
 * Tells the app the keys of the page's commands that its own controls run
 * (#1684): by row id, the key as a tooltip writes it, `''` for none. False
 * when there is no `appCommand` handler.
 */
export function postPageCommandKeys(keys: Record<string, string>): boolean {
  const h = handler('appCommand');
  if (!h) return false;
  h.postMessage({ id: 'page-command-keys', keys });
  return true;
}

/**
 * Whether the app runs its own commands through an `appCommand` handler
 * (#1166): the Mac and iPad apps do, and list the View commands they own in
 * the palette in place of the page's. The iPhone registers none (it has no
 * sidebar column to toggle and keeps the page's inspector), so there the
 * page's own `toggle-inspector` stays.
 */
export function canRunAppCommands(): boolean {
  return !!handler('appCommand');
}

/**
 * Asks the app to give the keyboard back to the page's web view (#1170): on
 * the iPad, WebKit resigns the web view as first responder when the field
 * that had focus goes away, and focusing a non-editable element does not
 * bring it back, so no key reaches the page until a tap. The app does it on
 * the next turn of its run loop. False when there is no `appCommand`
 * handler, as in a browser.
 */
export function returnKeyboardToPage(): boolean {
  return runAppCommand('focus-page');
}

/**
 * Asks the app for a fresh `app-commands` list (#1167): its menus' state can
 * change without the window's, so the palette asks when it opens. It posts
 * the id `app-commands` to the `appCommand` handler; false when there is
 * none, as in a browser.
 */
export function requestAppCommands(): boolean {
  return runAppCommand('app-commands');
}

/**
 * Posts the built-in agent's state snapshot to the app's dedicated `agent`
 * handler so large transcripts stay out of `PageState` (#123, #249).
 */
export function postAgent(snapshot: AgentSnapshot): void {
  handler('agent')?.postMessage(snapshot);
}

/**
 * Whether the app draws the sidebar, toolbar and menus itself (#205): it
 * loads the page with `chrome=native`, and the page then shows only the
 * notebook. The parameter stays in the URL, so a reload keeps it.
 */
export function nativeChrome(search: string = window.location.search): boolean {
  return new URLSearchParams(search).get('chrome') === 'native';
}

/**
 * Script message handlers registered by the native Apple apps (Mac, iPad,
 * iPhone) across local and connected-machine windows (`Place.handlerNames`).
 * Checking our own handler names avoids false positives from third-party
 * WKWebView browsers on iOS, which inject their own `webkit.messageHandlers`.
 */
const APP_HANDLERS = [
  'state',
  'document',
  'settings',
  'inspector',
  'appCommand',
  'openFile',
  'openTab',
  'notify',
  'agent',
  'agentKeys',
  'kernelRelay',
  'deviceRemote',
] as const;

/**
 * Whether this page is hosted inside one of the native Apple apps (Mac, iPad
 * or iPhone), including connected-machine windows (#826).
 */
export function isNativeApp(search: string = window.location.search): boolean {
  return nativeChrome(search) || APP_HANDLERS.some(name => !!handler(name));
}

/**
 * Whether the app opens text files in its own editor (#122): the Mac and
 * iPad apps register an `openFile` handler, a browser has none.
 */
export function canOpenFiles(): boolean {
  return !!handler('openFile');
}

/** Asks the app to open the file at `path` on its server in its editor. */
export function openFile(path: string): void {
  handler('openFile')?.postMessage({ path });
}

/**
 * Whether the app opens notebooks, data files and DuckDB consoles in tabs of
 * its window (#729): the Mac app registers an `openTab` handler, a browser
 * and the iPad app have none.
 */
export function canOpenTabs(): boolean {
  return !!handler('openTab');
}

/**
 * Asks the app for a tab (`openTab`, #729): a notebook or data file at
 * `path` on its server, or a DuckDB console on `folder` (a server path,
 * '' for the root): a new one, or with `session` (the id of a recent
 * console, #735) that one again. The app brings forward the tab that already
 * shows a notebook, file or console. Nothing without the handler.
 */
export function openTab(
  request: { path: string } | { console: 'duckdb'; folder: string; session?: string },
): void {
  handler('openTab')?.postMessage(request);
}

/** A local notification for the app to show (#1391). */
export type NativeNotification = {
  /** Which notification: the app replaces one it showed with the same id. */
  id: string;
  title: string;
  body: string;
  /** The notebook a tap opens, a path on the page's server (`ganymede://open?path=`). */
  path: string;
};

/**
 * Whether the app shows local notifications (#1391): the Mac, iPad and
 * iPhone apps register a `notify` handler in every window, a connected
 * machine's too (a tap opens the journal on that machine); a browser has
 * none.
 */
export function canNotifyNatively(): boolean {
  return !!handler('notify');
}

/**
 * Asks the app to show a notification, which asks the person's permission
 * the first time one is needed. False when there is no `notify` handler.
 */
export function postNotification(notification: NativeNotification): boolean {
  const h = handler('notify');
  if (!h) return false;
  h.postMessage(notification);
  return true;
}

/** Exposes `hooks` to the app until the returned function is called. */
export function exposeHooks(hooks: NativeHooks): () => void {
  window.ganymede = hooks;
  return () => {
    if (window.ganymede === hooks) delete window.ganymede;
  };
}
