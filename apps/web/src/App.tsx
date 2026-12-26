import {
  Suspense,
  lazy,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type SetStateAction,
} from 'react';
import {
  NotAnswering,
  type Backend,
  type BackendConfig,
  connect,
  SAME_ORIGIN,
  saveConfig,
  signedInHere,
} from './lib/backends';
import { initialConfig, isAppOrMountedServer, isAppServer, sameBackend } from './lib/app-config';
import { offersDevice } from './lib/kernel-device';
import { useKernelPlaces } from './lib/kernel-place';
import { reportDeleted, reportMoved } from './lib/kernel-relay';
import { useColorScheme } from './lib/useColorScheme';
import { TOUCH_QUERY, useMedia, useNarrow } from './lib/useNarrow';
import { useJupyterLabTheme } from './lib/theme';
import { Sidebar } from './components/Sidebar';
import { Toolbar } from './components/Toolbar';
import { placeOf } from './lib/header-status';
import { DataPane } from './components/DataPane';
import { DuckdbConsole } from './components/DuckdbConsole';
import {
  clearConsoles,
  listedConsoles,
  loadConsoles,
  moveConsoleFolders,
  renameConsole,
  startConsole,
  useConsoles,
} from './lib/console-recents';
import { NotebookPane, type NotebookController } from './components/NotebookPane';
import { dataKind } from './lib/data-files';
import { ConnectSheet } from './components/ConnectSheet';
import { UnsavedSheet } from './components/UnsavedSheet';
import { EmptyState } from './components/EmptyState';
import { ReferencePane } from './components/ReferencePane';
import { isTypeScriptLanguage, type ReferenceTarget } from './lib/reference-frame';
import { ShortcutsOverlay } from './components/ShortcutsOverlay';
import { ShortcutsSheet } from './components/ShortcutsSheet';
import { HostAccessSheet } from './components/HostAccessSheet';
import { PublishSheet } from './components/PublishSheet';
import { publishAvailable } from './lib/publish';
import {
  NoGrantsRoute,
  hostGrantsAvailable,
  loadHostGrants,
  missingWants,
  saveHostGrant,
} from './lib/host-grants';
import { SettingsSheet } from './components/SettingsSheet';
import {
  loadAgentSettings,
  onAgentSettingsChange,
  providerInfo,
  SHOW_SETTINGS_EVENT,
  type AgentSettings,
} from '@ganymede-ui/agent/settings';
import type {
  AgentSnapshot,
  ApprovalDecision,
  ApprovalMode,
  EditDecision,
} from '@ganymede-ui/agent/types';
import type { AgentSessionHandle } from './lib/agent-runtime';
import {
  agentLocalRoot,
  isThisMacPage,
  mappedAgentStorageKey,
  moveAgentStorageKeys,
  openAgentStorageKey,
  resolveAgentWorkspaceRoot,
} from './lib/agent-workspace';
import {
  PALETTE_SHORTCUTS,
  appOwnsKey,
  registerAppCommands,
  SHOW_SHORTCUTS_EVENT,
  firesInTextField,
  isAltGrText,
  matches,
} from './lib/shortcuts';
import {
  LAUNCH_PARAMS,
  clean,
  type Launch,
  isReload,
  readLaunch,
  titleFor,
  withDir,
  withOpen,
  launchMove,
  unheardMoves,
} from './lib/launch';
import {
  agentApprovalArg,
  agentEditArg,
  agentModeArg,
  appCommands as parseAppCommands,
  canOpenFiles,
  canOpenTabs,
  canRunAppCommands,
  exposeHooks,
  nativeChrome,
  openFile,
  openTab,
  postAgent,
  postDocument,
  postState,
  fileMove,
  pageSearch,
  pageVariables,
  variableFocusPath,
  variablePageRequest,
  variablePath,
  variableQueryUpdate,
  runningSessions,
  requestAppCommands,
  runAppCommand,
  searchRequest,
  referenceSnippet,
  showAppSettings,
  showNativeInspector,
  type AppCommand,
  type RunningSession,
  type PageState,
  type SearchRequest,
} from './lib/native';
import { agentCall } from './lib/native-agent';
import { sendTestReport } from './lib/crash-reports';
import { useSignals } from './lib/useSignal';
import { fileActions, within } from './lib/file-actions';
import { nextCheckDelay } from './lib/places';
import { moveChosenViews, movePositions } from './lib/journal';
import { moveNotifyFinished } from './lib/journal-notify-settings';
import { isMoveApplied, isMoveAppliedHere, markMoveApplied } from './lib/applied-moves';
import { setAppKeyboardUp } from './lib/on-screen-keyboard';
import { setWindowActive } from './lib/window-activity';
import { getLocalRecoveryStore } from './lib/local-recovery';
import { useFileSearch } from './lib/search';
import {
  clearRecents,
  forgetRecent,
  loadRecents,
  moveRecent,
  recentsKey,
  useRecents,
} from './lib/recents';
import { type PaletteContext, type PaletteEntry, paletteEntries } from './lib/palette';
import {
  liveMarkdownEnabled,
  onLiveMarkdownChange,
  setLiveMarkdownEnabled,
} from './lib/markdown-preview';
import { setWrapCodeEnabled, wrapCodeEnabled } from './lib/wrap-code';
import { setTypeErrorsEnabled, typeErrorsEnabled } from './lib/type-errors';
import { CommandPalette } from './components/CommandPalette';
import { VariableModal } from './components/VariableModal';
import { VariablesPanel } from './components/VariablesPanel';
import { useKernelMemory } from './lib/kernel-usage';
import {
  type VariableNode,
  findVariableNode,
  nodeAt,
  pinSucceeded,
  useVariables,
} from './lib/useVariables';
import { type InspectorCapabilities, isSyntheticVariablePath } from './lib/variables';
import { copyIntoFolder, useFileDrop } from './lib/file-drop';
import {
  type Mount,
  type MountEvent,
  fetchMounts,
  mountsSettings,
  pickWritableMount,
  resolveWritableRoot,
  useMounts,
} from './lib/mounts';
import { copySample } from './lib/sample';
import { hostLabel } from './lib/backend-host';
import { handoffFailureOrigin, pendingHandoffs, shownHandoff, wasShown } from './lib/rename';
import { SERVER_TIMEOUT_MS } from './lib/server-request';
import { refreshKernelsOnReturn } from './lib/kernel-refresh';
import { StorageNotice } from './components/StorageNotice';
import { UpdateNotice } from './components/UpdateNotice';
import { useServerUpdate } from './lib/update-notice';
import { useServerCapabilities } from './lib/server-capabilities';
import { RunSheet } from './components/RunSheet';
import { runAvailable, runWithParams } from './lib/run';
import { EXPORT_FORMATS, type ExportFormat } from './lib/export';

type InspectorTab = 'variables' | 'agent';

/** Loaded strictly on demand once the built-in agent is enabled and opened (#123). */
const LazyAgentPanel = lazy(() =>
  import('./components/AgentPanel').then(m => ({ default: m.AgentPanel })),
);

function emptyAgentSnapshot(settings: AgentSettings): AgentSnapshot {
  const providerName = providerInfo(settings.provider).name;
  const model = settings.model.trim();
  return {
    enabled: settings.enabled,
    status: 'idle',
    messages: [],
    pendingApproval: null,
    pendingEdits: [],
    sessionAllowed: settings.approvalMode !== 'ask',
    approvalMode: settings.approvalMode,
    sessionScopes: [],
    autoRunCount: 0,
    maxAutoRuns: settings.maxAutoRuns,
    modelLabel: settings.enabled ? (model ? `${providerName} · ${model}` : providerName) : '',
  };
}

/** How long a machine's 404 counts as not mounted yet (#1224). */
const UNKNOWN_MACHINE_MS = 60_000;

/** Keeps the token out of history and the referrer. `open` is kept in step instead. */
function stripLaunchParams(): void {
  const params = new URLSearchParams(window.location.search);
  if (!LAUNCH_PARAMS.some(p => params.has(p))) return;
  LAUNCH_PARAMS.forEach(p => params.delete(p));
  const rest = params.toString();
  history.replaceState(null, '', window.location.pathname + (rest ? `?${rest}` : ''));
}

type PendingStart = { kind: 'try' } | { kind: 'open'; file: File };

/**
 * Races saving `open` against `SERVER_TIMEOUT_MS` so switching away can either
 * finish cleanly or hand the choice back (#792, #808).
 */
async function saveWithTimeout(open: NotebookController): Promise<boolean | 'late'> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<'late'>(resolve => {
    timer = setTimeout(() => resolve('late'), SERVER_TIMEOUT_MS);
  });
  return Promise.race([open.save().catch(() => false), late]).finally(() => clearTimeout(timer));
}

/**
 * With the API Reference over the notebook (#1178), a command shows the
 * notebook first, whatever it does to it or its panels. These alone leave the
 * reference up: ones for the page's own chrome, the palette and sheets, and
 * what saves or lists without showing anything.
 */
const KEEPS_REFERENCE = new Set([
  'show-reference',
  'command-palette',
  'app-commands',
  'show-shortcuts',
  'show-settings',
  'toggle-sidebar',
  'search-files',
  'search',
  'save',
  'download',
  'refresh-kernels',
  'clear-recents',
  'clear-recent-consoles',
  'file-moved',
  'toggle-type-errors',
  'toggle-live-markdown',
  'toggle-wrap-code',
  'watch-memory',
  'window-active',
  'on-screen-keyboard',
  'inspect-variables',
  'shutdown-kernel',
  'shutdown-others',
  'connect',
  'set-dir',
]);

/** Keys the page notices for failed last saves (#1289), one per save. */
let nextSwitchSaveError = 0;

/**
 * Whether `config` is the server whose files the app's sidebar beside this
 * page lists: one of this Mac where the app gave its root, else the app's own.
 */
function isSidebarServer(config: BackendConfig): boolean {
  const root = agentLocalRoot();
  return root ? isThisMacPage(config, root) : isAppServer(config);
}

export function App() {
  const scheme = useColorScheme();
  useJupyterLabTheme(scheme);
  const [config, setConfig] = useState<BackendConfig | undefined>(initialConfig);
  // A connected machine's window (#701): its name. The app's native menus
  // switch places (the page's sidebar is not drawn there, `chrome=native`).
  const machineName =
    config?.kind === 'ganymede' && config.machine ? (config.machineName ?? 'machine') : undefined;
  // The notebook and folder the URL asks for (`?open=`, `?dir=`): a window
  // the Apple apps open on one file.
  const [launch] = useState<Launch>(() => readLaunch(window.location.search));
  // The Apple apps draw the sidebar, toolbar and menus themselves (#205).
  const [native] = useState(() => nativeChrome());
  // The Mac and iPad apps run the View commands they own themselves (#1166);
  // the iPhone has no such handler, so the page's inspector stays its own.
  const [appCommandsAvailable] = useState(() => canRunAppCommands());
  const [liveMarkdown, setLiveMarkdown] = useState(liveMarkdownEnabled);
  useEffect(() => onLiveMarkdownChange(setLiveMarkdown), []);
  // On the root, so the sheets (outside the window) lose the toolbar's offset too.
  useEffect(() => {
    document.documentElement.classList.toggle('chrome-native', native);
  }, [native]);
  /**
   * The notebook to open on the first connection, until it is opened or
   * the connect sheet picks another backend.
   */
  const pendingOpen = useRef(launch.open);
  /**
   * That notebook's move while the app was closed (#1224): where it was, and
   * when, as the app said before the page loaded, until the first
   * connection moves what is kept by its path.
   */
  const pendingMove = useRef(launchMove(window.ganymedeMoved, launch.open));
  /**
   * The app's sidebar moves no page had confirmed (#1232), and those it told
   * of while the page wasn't connected to that server: its next connection
   * there applies them.
   */
  const pendingUnheard = useRef(unheardMoves(window.ganymedeUnheardMoves));
  /** The ids of the moves applied: the app keeps each until it reads it here. */
  const [heardMoves, setHeardMoves] = useState<string[]>([]);
  /**
   * The Mac app opens a DuckDB console in a tab of its own (#729): its page
   * is loaded with `console=duckdb`, shows the console for `dir` once
   * connected, and asks the app for a tab to open a notebook or a new
   * console, so the console keeps running. A browser or the iPad app, with
   * no `openTab` handler, opens them in the page as before.
   */
  const [consoleTab] = useState(() => launch.console === 'duckdb' && canOpenTabs());
  /** The folder of the console to show on the first connection. */
  const pendingConsole = useRef(launch.console === 'duckdb' ? launch.dir : undefined);
  /** The record of the console to show on the first connection: the tab's own id (#735). */
  const pendingSession = useRef(launch.session);
  const [openPath, setOpenPathState] = useState<string>();
  const openPathRef = useRef(openPath);
  openPathRef.current = openPath;
  /**
   * The DuckDB console (#679) shows in the page where a notebook would, in
   * this folder. It has no path: the app's state says no notebook is open,
   * so its notebook menus disable, as they do for a data file. Opening
   * anything closes it, except in a console tab (`consoleTab`), where the
   * app opens a tab for it.
   */
  const [duckFolder, setDuckFolder] = useState<string>();
  const duckFolderRef = useRef(duckFolder);
  duckFolderRef.current = duckFolder;
  /**
   * Sets the open path; a path opened closes the console, here and now, not
   * from an effect after the render: an effect could run after a console
   * shown since and close that one.
   */
  const setOpenPath = useCallback((next: SetStateAction<string | undefined>) => {
    if (typeof next === 'string' && next) setDuckFolder(undefined);
    setOpenPathState(next);
  }, []);
  /** Opens a path in the page or a new tab without prompting to save first. */
  const revealPath = useCallback(
    (path: string) => (consoleTab ? openTab({ path }) : setOpenPath(path)),
    [consoleTab, setOpenPath],
  );
  /** The folder the sidebar starts in; the server root once the sheet picks a backend. */
  const [sidebarRoot, setSidebarRoot] = useState(launch.dir);
  const sidebarRootRef = useRef(sidebarRoot);
  sidebarRootRef.current = sidebarRoot;
  /** The folder the sidebar shows, where new notebooks go. */
  const [folder, setFolder] = useState(launch.dir);
  /** Whether `folder` accepts new files/notebooks (`listing.writable`). */
  const [folderWritable, setFolderWritable] = useState(true);
  /** Why the last New Notebook failed, until dismissed or the next one. */
  const [newError, setNewError] = useState<string>();
  /**
   * Last saves that failed for a notebook closed on a server the page has
   * left (#1289), until dismissed. Apart from `newError`, which goes when
   * something else opens.
   */
  const [switchSaveErrors, setSwitchSaveErrors] = useState<{ id: number; message: string }[]>([]);
  const [backend, setBackend] = useState<Backend>();
  const backendRef = useRef(backend);
  backendRef.current = backend;
  /**
   * A move of the console's folder, or one it is in, keeps the console and
   * moves it along; a delete closes it, as it closes an open data file.
   */
  const followFolder = useCallback(
    (
      from: string,
      to: string | null,
      {
        unlinked = false,
        at,
        keptSince,
        on: b = backendRef.current,
        stored = true,
      }: {
        unlinked?: boolean;
        at?: number;
        keptSince?: number;
        on?: Backend;
        /** False when another page has moved what is kept by path: only this page's own follows. */
        stored?: boolean;
      } = {},
    ) => {
      // The view chosen for a notebook goes with it.
      if (b) {
        const scope = recentsKey(b.config);
        moveChosenViews(scope, from, to);
        if (stored) {
          movePositions(scope, from, to, keptSince);
          moveNotifyFinished(scope, from, to);
          // The recent consoles in it follow, as the one shown does (#735).
          moveConsoleFolders(scope, from, to);
          // A folder unlinked from the app can come back, and its notebooks'
          // conversations with it (#1226): their keys stay.
          if (!unlinked) {
            const late = keptSince !== undefined;
            moveAgentStorageKeys(b.config, from, to, agentLocalRoot(), at, late);
          }
          const localRecovery = getLocalRecoveryStore();
          if (to === null) void localRecovery.removeUnder(scope, from, keptSince);
          else void localRecovery.moveUnder(scope, from, to, keptSince);
        }
      }
      setDuckFolder(f =>
        f === undefined || !within(f, from)
          ? f
          : to === null
            ? undefined
            : to + f.slice(from.length),
      );
    },
    [],
  );
  const [mountEvents, setMountEvents] = useState<Array<{ seq: number; event: MountEvent }>>([]);
  const mounts = useMounts(backend, event => {
    setMountEvents(prev => {
      const nextSeq = (prev.at(-1)?.seq ?? 0) + 1;
      return [...prev.slice(-63), { seq: nextSeq, event }];
    });
    if (event.action === 'removed') {
      if (within(openPathRef.current, event.name)) {
        closeTry.current++;
        setBlockedClose(undefined);
        controllerRef.current?.discard();
        setOpenPath(undefined);
      }
      followFolder(event.name, null, { unlinked: true });
      setFolder(f => (within(f, event.name) ? '' : f));
      setSidebarRoot(r => (within(r, event.name) ? '' : r));
      setRunFor(r => (r && within(r.path, event.name) ? undefined : r));
      setPublishFor(p => (p && within(p.path, event.name) ? undefined : p));
      setAccessFor(a => (a && within(a.path, event.name) ? undefined : a));
      const b = backendRef.current;
      if (b) {
        forgetRecent(recentsKey(b.config), event.name);
        void b.services.sessions.refreshRunning().catch(() => undefined);
      }
    }
  });
  const mountsState = useRef<{ backend?: Backend; mounts: readonly Mount[] | null }>({
    backend,
    mounts,
  });
  mountsState.current = { backend, mounts };
  const nativeWritableFolder = folder || (pickWritableMount(mounts) ?? '');
  const effectiveFolder = native ? nativeWritableFolder : folder;
  const [error, setError] = useState<string>();
  const [connecting, setConnecting] = useState(false);
  /**
   * The machine didn't answer and the page keeps trying (#1224). `unknown`:
   * the app's server has had no machine with that id for a while.
   */
  const [waiting, setWaiting] = useState<false | 'silent' | 'unknown'>(false);
  /** Ends the wait between two tries now; the Retry button. */
  const retryNow = useRef<() => void>(undefined);
  // Never open at the start: with nothing saved, the start screen offers
  // Try a Notebook, Open a Notebook… and Connect to a Server… (#815), and
  // the sheet opens behind the last. The Apple apps always have a config.
  const [sheetOpen, setSheetOpen] = useState(false);
  /**
   * What the start screen asked for, to run once its browser backend
   * connects: the sample, or a notebook file the person picked. Dropped when
   * the sheet picks a backend (a retry after a failed connection too), so a
   * later connection never runs a start nobody is waiting for.
   */
  const pendingStart = useRef<PendingStart | undefined>(undefined);
  // With nothing to connect to yet, first check whether this page's server
  // has us signed in; the start screen waits for the answer.
  const [probing, setProbing] = useState(() => !config);
  // A window opened on one notebook starts on the notebook alone; a reload
  // of any page keeps the usual layout.
  const narrow = useNarrow();
  const [sidebarOpen, setSidebarOpen] = useState(() => !(launch.open && !isReload()) && !narrow);
  // On a phone the sidebar floats over the notebook: it closes when it
  // has done its job (a notebook opened), on a tap outside it, and on Esc.
  // The app draws its own sidebar with `chrome=native`, so the page's never floats.
  // Bumped by `search-files`: the sidebar shows its file search and focuses it (#1168).
  const [searchFocus, setSearchFocus] = useState(0);
  const sidebarFloats = !native && narrow && sidebarOpen;
  // The cells' touch controls (#200): on a touch screen, or in a narrow
  // window. Not for narrowness with `chrome=native`, where the web view
  // beside the Mac app's sidebar can be under 720px in a wide window.
  const touch = useMedia(TOUCH_QUERY);
  useEffect(() => {
    document.documentElement.classList.toggle('touch-ui', touch || (narrow && !native));
  }, [touch, narrow, native]);
  const afterPick = useCallback(() => {
    if (narrow) setSidebarOpen(false);
  }, [narrow]);
  /**
   * The API Reference shown over the main view (#1178), or undefined. Each
   * pick is a new object, so the one frame goes there again.
   */
  const [reference, setReference] = useState<ReferenceTarget>();
  const referenceRef = useRef(reference);
  referenceRef.current = reference;
  const showReference = useCallback((target: ReferenceTarget) => setReference({ ...target }), []);
  /**
   * Bumped by each New DuckDB Console: a new console is a new engine with
   * nothing read, even on the same folder. A move of the folder keeps it.
   */
  const [duckId, setDuckId] = useState(0);
  /** The shown console's record (#735): its id, which is the tab's on the Mac, and its name. */
  const [duck, setDuck] = useState<{ id: string; name: string }>();
  /** Shows a console in the page, on `folder`: a fresh engine, for the record `of` names. */
  const showConsole = useCallback(
    (of: { id: string; name: string }, folder: string) => {
      setOpenPath(undefined);
      setDuck({ id: of.id, name: of.name });
      setDuckFolder(folder);
      setDuckId(n => n + 1);
    },
    [setOpenPath],
  );
  // Not if another notebook was opened while it renamed.
  // A run going on keeps going through a rename or move (of the notebook
  // or a folder it's in): its sheet and parameters follow the name.
  // (Despite the name, this moves the Access and Publish sheets too.)
  const followRun = useCallback((from: string, to: string) => {
    const moved = (p: string) => to + p.slice(from.length);
    setRunFor(r => (r && within(r.path, from) ? { ...r, path: moved(r.path) } : r));
    // The Notebook Access and Publish sheets follow too, so a rename doesn't
    // close them (even mid-publish).
    setAccessFor(a => (a && within(a.path, from) ? { ...a, path: moved(a.path) } : a));
    setPublishFor(p => (p && within(p.path, from) ? { ...p, path: moved(p.path) } : p));
    for (const [p, params] of [...lastParams.current]) {
      if (!within(p, from)) continue;
      lastParams.current.delete(p);
      lastParams.current.set(moved(p), params);
    }
  }, []);
  const followRename = useCallback(
    (from: string, to: string) => {
      const b = backendRef.current;
      if (b) {
        const scope = recentsKey(b.config);
        moveChosenViews(scope, from, to);
        movePositions(scope, from, to);
        moveNotifyFinished(scope, from, to);
        moveAgentStorageKeys(b.config, from, to, agentLocalRoot());
        void getLocalRecoveryStore().moveUnder(scope, from, to);
      }
      setOpenPath(p => (p === from ? to : p));
      followRun(from, to);
    },
    [followRun, setOpenPath],
  );
  /**
   * Moves what is kept by a file's or folder's path along with a move or
   * delete (`to` null) the app made on `on`'s server: from its sidebar
   * (`file-moved`), while it was closed (`ganymedeMoved`, #1224), or that no
   * page has confirmed (`ganymedeUnheardMoves`, #1232).
   * `report`: whether the app's device ledger still has to hear of it.
   * `atLaunch`: this page hears of the move only now, as it loads, so drafts
   * and reading positions saved at the old path after `at` stay there, of a
   * notebook made since (#1232). Not for `file-moved`: a page with the moved
   * notebook open may save one under the old path after the move, before it
   * hears.
   * `stored`: false when another page has applied it, so only what this page
   * shows follows.
   */
  const followMove = useCallback(
    (
      on: Backend,
      move: { from: string; to: string | null; at?: number },
      {
        report = true,
        atLaunch = false,
        stored = true,
      }: { report?: boolean; atLaunch?: boolean; stored?: boolean } = {},
    ) => {
      const key = recentsKey(on.config);
      const keptSince = atLaunch ? move.at : undefined;
      followFolder(move.from, move.to, { at: move.at, keptSince, on, stored });
      if (move.to === null) {
        if (!stored) return;
        forgetRecent(key, move.from);
        if (report) reportDeleted(move.from);
      } else {
        if (stored) {
          moveRecent(key, move.from, move.to);
          // Kept device permissions follow too (#383).
          if (report) reportMoved(move.from, move.to);
        }
        // The app opens the moved notebook next, in a later task: move
        // the open path now, so no render between the two sees the
        // run's sheet on another path and closes it. A run keeps going.
        const { from, to } = move;
        setOpenPath(p => (p && within(p, from) ? to + p.slice(from.length) : p));
        followRun(from, to);
      }
    },
    [followFolder, followRun, setOpenPath],
  );
  /** Marks a move applied, for the other pages of this origin and the app (#1232). */
  const confirmMove = useCallback((id: string) => {
    markMoveApplied(id);
    setHeardMoves(ids => [...ids, id]);
  }, []);
  const [controller, setController] = useState<NotebookController>();
  const controllerRef = useRef(controller);
  controllerRef.current = controller;
  /** Bumped by each close guard, backend switch, close, or Keep Editing. */
  const closeTry = useRef(0);
  /**
   * A notebook close or switch that couldn't save (#808): shows UnsavedSheet
   * with Keep Editing, Download a Copy, or Switch Without Saving.
   */
  const [blockedClose, setBlockedClose] = useState<{
    controller: NotebookController;
    why?: string;
    proceed: () => boolean | Promise<boolean> | void;
  }>();
  useEffect(() => {
    setBlockedClose(b => (b && openPath !== b.controller.path ? undefined : b));
  }, [openPath]);
  /**
   * Saves a dirty open notebook before replacing it (#808). Runs `proceed`
   * once saved (or at once when nothing dirty is open); on save failure or
   * timeout, blocks the switch behind the unsaved-edits prompt.
   */
  const guardClose = useCallback(
    async (proceed: () => boolean | Promise<boolean> | void): Promise<boolean> => {
      const attempt = ++closeTry.current;
      const open = controllerRef.current;
      if (open && open.path === openPathRef.current && (open.dirty || open.saveUnconfirmed)) {
        const saved = await saveWithTimeout(open);
        if (closeTry.current !== attempt) return false;
        if (saved !== true) {
          setBlockedClose({
            controller: open,
            why: saved === 'late' ? 'The server didn’t answer in time.' : undefined,
            proceed,
          });
          return false;
        }
      }
      return (await proceed()) !== false;
    },
    [],
  );
  /**
   * Opens a notebook or data file: in the page after saving any dirty open
   * notebook (#808), or in a tab of its own from a console tab (#729).
   */
  const openNotebook = useCallback(
    async (path: string): Promise<boolean> => {
      if (consoleTab) {
        openTab({ path });
        return true;
      }
      if (path === openPathRef.current && duckFolderRef.current === undefined) return true;
      const currentBackend = backendRef.current;
      return guardClose(() => {
        if (backendRef.current !== currentBackend) return false;
        setOpenPath(path);
        return true;
      });
    },
    [consoleTab, guardClose, setOpenPath],
  );
  const paneKey =
    backend && openPath && !dataKind(openPath) ? `${backend.config.kind}:${openPath}` : undefined;
  const [failedPane, setFailedPane] = useState<string>();
  const openFailed = !!paneKey && failedPane === paneKey;
  const onLoadError = useCallback(
    (failed: boolean) => setFailedPane(failed ? paneKey : undefined),
    [paneKey],
  );
  const [shortcutsOpen, setShortcutsOpen] = useState(false);
  /** The read-only list of every key (#1170); the sheet above is the editing view. */
  const [overlayOpen, setOverlayOpen] = useState(false);
  const [paletteOpen, setPaletteOpen] = useState(false);
  /** Whether the palette shows, for the key handler (#1169). */
  const paletteOpenRef = useRef(false);
  paletteOpenRef.current = paletteOpen;
  /** A command a key opened the palette on, to ask for its text (#1169). */
  const [paletteStart, setPaletteStart] = useState<PaletteEntry>();
  /** The app's own commands for the palette, from its `app-commands` message (#1166). */
  const [appCommands, setAppCommands] = useState<AppCommand[]>([]);
  // The app's menus can change without the window's state: when the palette
  // opens, ask for a fresh list (#1167). It shows the one it has meanwhile.
  useEffect(() => {
    if (paletteOpen && appCommandsAvailable) requestAppCommands();
  }, [paletteOpen, appCommandsAvailable]);
  /** The right-hand inspector beside the notebook: Variables (#242) or built-in Agent (#123). */
  const [inspectorOpen, setInspectorOpen] = useState(false);
  const [inspectorTab, setInspectorTab] = useState<InspectorTab>('variables');
  const inspectorTabRef = useRef(inspectorTab);
  inspectorTabRef.current = inspectorTab;
  const toggleInspectorTab = useCallback((tab: InspectorTab) => {
    // With the API Reference up, a press shows the tab, as ⌃⌥0 does (#1307):
    // the pane the toggle would hide is one the person can't see, so hiding
    // it would look like a no-op. The reference goes, then the tab shows.
    // The callers clear the reference themselves.
    const referenceUp = !!referenceRef.current;
    // In the Mac and iPad apps, route to the native inspector instead of
    // opening a duplicate web Variables / Agent panel (#123, #249, #276).
    if (showNativeInspector(tab)) return;
    setInspectorOpen(open => {
      if (open && inspectorTabRef.current === tab && !referenceUp) return false;
      setInspectorTab(tab);
      return true;
    });
  }, []);
  /**
   * The inspector shows or hides on the tab it last had; it sits beside the
   * notebook, which shows first (#1178). With the reference up, the key only
   * uncovers the notebook and leaves the inspector shown, open or not before
   * (#1259): the press shows it, never hides what the person couldn't see.
   */
  const toggleInspector = useCallback(() => {
    if (referenceRef.current) {
      setReference(undefined);
      setInspectorOpen(true);
      return;
    }
    setInspectorOpen(open => !open);
  }, []);
  /** The app's Running list shows (#241): the page asks for each kernel's memory for it. */
  const [watchMemory, setWatchMemory] = useState(false);
  /** The app's inspector shows its Variables view (#249): the page reads them for it. */
  const [appVariables, setAppVariables] = useState(false);
  /** Expanded full-window Variable modal (#1105), opened from web VariablesPanel or native Inspector. */
  const expandedVariableSeqRef = useRef(0);
  const [expandedVariable, setExpandedVariable] = useState<{
    seq: number;
    variable: VariableNode;
    rootPath: string[];
    capabilities: InspectorCapabilities;
  }>();
  const openExpandedVariable = useCallback(
    (variable: VariableNode, rootPath: string[], capabilities: InspectorCapabilities) => {
      setExpandedVariable({
        seq: ++expandedVariableSeqRef.current,
        variable,
        rootPath,
        capabilities,
      });
    },
    [],
  );
  const closeExpandedVariable = useCallback(() => setExpandedVariable(undefined), []);
  /** The app's inspector shows its Agent tab (#123, #249): the page posts snapshots to `agent`. */
  const [appAgent, setAppAgent] = useState(false);
  /** Built-in agent settings (off by default: zero Pi code loaded until enabled). */
  const [agentSettings, setAgentSettings] = useState<AgentSettings>(() => loadAgentSettings());
  useEffect(() => onAgentSettingsChange(() => setAgentSettings(loadAgentSettings())), []);
  const agentSessionRef = useRef<AgentSessionHandle | null>(null);
  const agentReadyRef = useRef<Promise<AgentSessionHandle | null> | null>(null);
  const otherSheetShown = useRef(false);
  const closeShortcuts = useCallback(() => setShortcutsOpen(false), []);
  // The ref changes with the state, not at render: two `show-shortcuts`
  // calls before the next render each see the other's change (#1248).
  const overlayOpenRef = useRef(false);
  const closeOverlay = useCallback(() => {
    overlayOpenRef.current = false;
    setOverlayOpen(false);
  }, []);
  const showOverlay = useCallback(() => {
    overlayOpenRef.current = true;
    setOverlayOpen(true);
  }, []);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const closeSettings = useCallback(() => setSettingsOpen(false), []);
  /** Notebook Access, for the notebook open when it was asked for. */
  const [accessFor, setAccessFor] = useState<{ path: string; name: string; wants: string[] }>();
  /** Publish as Web Page, for the notebook open when it was asked for (#563). */
  const [publishFor, setPublishFor] = useState<{ path: string; name: string }>();
  const closePublish = useCallback(() => setPublishFor(undefined), []);
  const [runFor, setRunFor] = useState<{ path: string; name: string; params: string }>();
  const closeRun = useCallback(() => setRunFor(undefined), []);
  // Closing the notebook (or opening another) closes its sheet, which
  // stops a run in progress.
  useEffect(() => {
    if (runFor && runFor.path !== openPath) setRunFor(undefined);
    // The same for Notebook Access and Publish: their server calls would
    // otherwise reach whichever backend is current for the old path.
    setAccessFor(a => (a && a.path !== openPath ? undefined : a));
    setPublishFor(p => (p && p.path !== openPath ? undefined : p));
  }, [runFor, openPath]);
  /** The parameters each notebook last ran with from the sheet, by path. */
  const lastParams = useRef(new Map<string, string>());
  // Paths are the server's: another server's notebook starts afresh.
  useEffect(() => {
    lastParams.current.clear();
  }, [backend]);
  const closeAccess = useCallback(() => {
    setAccessFor(undefined);
    setAccessChecked(n => n + 1);
  }, []);
  // What the open notebook asks for that its grant doesn't give: the
  // toolbar shows Notebook Access while there is any. Checked again when
  // the sheet closes.
  const [accessMissing, setAccessMissing] = useState<string[]>([]);
  const [accessChecked, setAccessChecked] = useState(0);
  // Whether the open notebook's machine answers for its grant (#868): the
  // probe below sets it, and undefined until then, so a machine's window
  // offers no Notebook Access while the app checks. A 404 from the mount
  // sets it too: the sheet opens and says which side needs a newer
  // version, rather than the person finding the item dimmed for good.
  const [machineGrants, setMachineGrants] = useState<boolean | undefined>(undefined);
  // In the Apple apps these are tabs of the app's one Settings (#332); the
  // page's sheets are for the browser.
  // The editing view: the overlay's Customize… (#1170).
  const openShortcuts = useCallback(() => {
    overlayOpenRef.current = false;
    setOverlayOpen(false);
    if (!showAppSettings('shortcuts')) setShortcutsOpen(true);
  }, []);
  const openSettings = useCallback(() => {
    if (!showAppSettings('agent')) setSettingsOpen(true);
  }, []);
  // The app picks where kernels run in Settings › Kernels.
  const openConnect = useCallback(() => {
    if (!blockedClose && !showAppSettings('kernels')) setSheetOpen(true);
  }, [blockedClose]);

  useEffect(stripLaunchParams, []);

  useEffect(() => {
    if (!probing) return;
    let cancelled = false;
    void signedInHere().then(ok => {
      if (cancelled) return;
      if (ok) {
        setConfig(SAME_ORIGIN);
        setSheetOpen(false);
      }
      setProbing(false);
    });
    return () => {
      cancelled = true;
    };
  }, [probing]);

  useEffect(() => {
    if (!config) return;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let failures = 0;
    const started = Date.now();
    setConnecting(true);
    setWaiting(false);
    setError(undefined);
    setOpenPath(undefined);
    // A console is of the server it started on: its folder is that one's.
    setDuckFolder(undefined);
    const attempt = () => {
      connect(config)
        .then(b => {
          if (cancelled) {
            b.services.dispose();
            return;
          }
          saveConfig(config);
          // The old backend's services go once the panes closed on it are
          // done with them (the effect on `backend` below).
          setBackend(b);
          setSheetOpen(false);
          setWaiting(false);
          const moved = pendingMove.current;
          pendingMove.current = undefined;
          // The sidebar's paths, so only for its server, as with `file-moved`.
          const unheard = isSidebarServer(b.config) ? pendingUnheard.current.splice(0) : [];
          // `report: false`: the app told its ledger when it moved each file,
          // and a report now has no time, so it could take the permissions of
          // a newer notebook at the old path away (#1232).
          const follow = (m: (typeof unheard)[number]) => {
            const stored = !isMoveApplied(m.id);
            // Marked before anything changes, so no other page applies it too.
            confirmMove(m.id);
            followMove(b, m, { report: false, atLaunch: true, stored });
          };
          // All before anything opens, so it finds what was kept for it. The
          // launch's own move goes in among them by its time. Picking another
          // server drops `pendingOpen` (`switchBackend`), so that one is of
          // the app's server or its mount.
          const launched =
            pendingOpen.current && moved ? { ...moved, to: pendingOpen.current } : undefined;
          const earlier = (m: (typeof unheard)[number]) =>
            launched?.at === undefined || m.at <= launched.at;
          unheard.filter(earlier).forEach(follow);
          if (launched) followMove(b, launched, { atLaunch: true });
          unheard.filter(m => !earlier(m)).forEach(follow);
          if (pendingOpen.current) {
            setOpenPath(pendingOpen.current);
            pendingOpen.current = undefined;
          } else {
            // Whatever the page opened on the old backend while this one was
            // slow closes (#1282): the pane would re-key to the new backend
            // and load the same path from a server that may not have it. The
            // pane's last save goes through the old backend's services (#792).
            setOpenPath(undefined);
            // And so does a close still waiting on that notebook's save: its
            // Unsaved edits dialog would be for a notebook already gone.
            closeTry.current++;
            // Mirrors `switchBackend` (the openPath effect clears it too).
            setBlockedClose(undefined);
            if (pendingConsole.current !== undefined) {
              // A tab's own record, if it has one (a restored tab, a reopened
              // console), else a new console with the tab's id (#735).
              const c = startConsole(
                recentsKey(b.config),
                pendingSession.current,
                pendingConsole.current,
              );
              setDuck({ id: c.id, name: c.name });
              setDuckFolder(c.folder);
            } else {
              setDuckFolder(undefined);
            }
          }
          pendingConsole.current = undefined;
          pendingSession.current = undefined;
        })
        .catch(e => {
          if (cancelled) return;
          if (config.kind === 'ganymede' && config.machine && e instanceof NotAnswering) {
            // A machine is mounted soon after launch: still none after a
            // minute, the app may not have it at all.
            const unknown = e.status === 404 && Date.now() - started >= UNKNOWN_MACHINE_MS;
            setWaiting(unknown ? 'unknown' : 'silent');
            timer = setTimeout(tryNow, nextCheckDelay(++failures));
            return;
          }
          setWaiting(false);
          setError(e instanceof Error ? e.message : String(e));
          setSheetOpen(true);
        })
        .finally(() => !cancelled && setConnecting(false));
    };
    // Only between tries: a second press while one is out starts no other.
    const tryNow = () => {
      if (timer === undefined) return;
      clearTimeout(timer);
      timer = undefined;
      attempt();
    };
    retryNow.current = tryNow;
    attempt();
    return () => {
      cancelled = true;
      clearTimeout(timer);
      timer = undefined;
    };
  }, [config, setOpenPath, followMove, confirmMove]);

  // The start screen's pick, once its browser backend is up (#815). An
  // effect on the backend rather than a step of the connection's success
  // path: it runs once per backend whatever the connection effect's
  // StrictMode reruns or cancellations did, and a backend replaced while
  // the copy runs (the cleanup) drops the notebook it would open. The copy
  // is async, so a failure is set after the effect that clears the last
  // notice has run. A failed connection leaves the pick in place: the next
  // connection comes from the start screen (a new pick) or the sheet
  // (`switchBackend`, which drops it).
  useEffect(() => {
    const start = pendingStart.current;
    if (!backend || !start) return;
    pendingStart.current = undefined;
    let current = true;
    const { contents, kernelspecs } = backend.services;
    void (async () => {
      try {
        if (start.kind === 'try') {
          const path = await copySample(contents, '', kernelspecs.specs);
          if (current) revealPath(path);
        } else {
          const { paths, errors } = await copyIntoFolder(contents, '', [start.file]);
          if (!current) return;
          if (errors.length) setNewError(errors.join('\n'));
          if (paths.length) revealPath(paths[0]);
        }
      } catch (e) {
        if (current) {
          const what = start.kind === 'try' ? 'the sample notebook' : `“${start.file.name}”`;
          setNewError(`Couldn’t start with ${what}: ${e instanceof Error ? e.message : String(e)}`);
        }
      }
    })();
    return () => {
      current = false;
    };
  }, [backend, revealPath]);

  // A backend another took the place of is disposed once the last saves
  // of the panes that closed on it are done (#792): they save through its
  // services. The cleanup runs after the commit that showed the new
  // backend, so those panes have handed off their saves by then. Not on
  // unmount, or StrictMode's second run, where the backend is still the
  // current one.
  useEffect(() => {
    const b = backend;
    if (!b) return;
    return () => {
      if (backendRef.current === b) return;
      // Not forever: a save the server never answers would keep the old
      // services polling it.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const late = new Promise<void>(resolve => {
        timer = setTimeout(resolve, SERVER_TIMEOUT_MS);
      });
      // A last save that fails is told here, naming the server it was for:
      // the pane that made it is gone. Not if the person went back to that
      // server meanwhile: the pane that opens the file there tells them.
      const scope = recentsKey(b.config);
      const server = hostLabel(b.config) || 'this browser';
      const handoffs = pendingHandoffs(scope);
      // The saves this disposal has told, by the save each reports the
      // failure of (#1294): a pane closing mid-rename leaves one save under
      // two paths, in two promises, and the person needs it once. Two
      // notebooks named alike failing alike are two saves, and two notices.
      const told = new Set<object>();
      const tell = async (h: Promise<string | undefined>, why: string | undefined) => {
        const now = backendRef.current;
        // Once per save: this runs again for it when the next switch
        // finds it pending too, and a reload may have shown it.
        if (!why || wasShown(h) || (now && recentsKey(now.config) === scope)) return;
        shownHandoff(h);
        const origin = await handoffFailureOrigin(h);
        if (!origin || told.has(origin)) return;
        told.add(origin);
        const said = `On ${server}: ${why}${/[.!?]$/.test(why) ? '' : '.'} Any edits kept on this device come back when you open the notebook on ${server} again.`;
        setSwitchSaveErrors(list => [...list, { id: nextSwitchSaveError++, message: said }]);
      };
      for (const h of handoffs) {
        void h.then(
          why => tell(h, why),
          // A save that rejects, as a reload reports one.
          (e: unknown) => tell(h, e instanceof Error ? e.message : String(e)),
        );
      }
      void Promise.race([Promise.allSettled(handoffs), late]).then(() => {
        clearTimeout(timer);
        b.services.dispose();
      });
    };
  }, [backend]);

  const newNotebook = useCallback(
    /** Resolves true once the new notebook opens, false if it wasn't created. */
    async (dir: string): Promise<boolean> => {
      if (!backend) return false;
      const targetDir = dir || (pickWritableMount(mountsState.current.mounts) ?? '');
      // On apps with tabs (`openTab`), open a new notebook in its own tab
      // whenever this tab already shows a notebook, data file, or console; only
      // an empty start-screen tab is reused in place.
      const opensInNewTab = () =>
        canOpenTabs() &&
        (consoleTab || !!openPathRef.current || duckFolderRef.current !== undefined);
      const createAndOpen = async (): Promise<boolean> => {
        if (backendRef.current !== backend) return false;
        setNewError(undefined);
        const { services } = backend;
        let model;
        try {
          model = await services.contents.newUntitled({ type: 'notebook', path: targetDir });
        } catch (e) {
          // Said, not dropped: a click that does nothing reads as a dead button.
          const where = targetDir ? `“${targetDir.split('/').pop()}”` : 'this folder';
          setNewError(
            `Couldn’t create a notebook in ${where}: ${e instanceof Error ? e.message : String(e)}`,
          );
          return false;
        }
        // The default kernel, for the first run. Without it the notebook
        // still opens, and its kernel picker asks.
        try {
          const spec = services.kernelspecs.specs;
          const name = spec?.default;
          if (name && spec?.kernelspecs[name]) {
            const ks = spec.kernelspecs[name]!;
            const nb = await services.contents.get(model.path, { content: true });
            nb.content.metadata = {
              ...nb.content.metadata,
              kernelspec: { name, display_name: ks.display_name, language: ks.language },
            };
            await services.contents.save(model.path, {
              type: 'notebook',
              format: 'json',
              content: nb.content,
            });
          }
        } catch (e) {
          console.warn(`Couldn’t set the kernel of ${model.path}:`, e);
        }
        if (backendRef.current !== backend) return false;
        if (opensInNewTab()) {
          openTab({ path: model.path });
        } else {
          // Claim the empty tab synchronously so a second rapid Cmd-N before
          // React commits opens a new tab instead of replacing this one.
          openPathRef.current = model.path;
          revealPath(model.path);
        }
        return true;
      };
      // Opening in a new tab leaves the open notebook untouched, so don't
      // force-save or prompt to close it first.
      if (opensInNewTab()) return createAndOpen();
      return guardClose(createAndOpen);
    },
    [backend, consoleTab, guardClose, revealPath],
  );

  const resolveMountsFor = useCallback(
    async (b: Backend): Promise<readonly Mount[] | null | undefined> => {
      if (mountsState.current.backend === b && mountsState.current.mounts !== null) {
        return mountsState.current.mounts;
      }
      const settings = mountsSettings(b);
      return settings ? fetchMounts(settings) : undefined;
    },
    [],
  );

  const copyingExamples = useRef(false);
  const openExamples = useCallback(
    /** Copies the examples into a new folder in `dir` and opens the first (#414). */
    async (dir: string): Promise<boolean> => {
      // One copy at a time: a double click shouldn't make two folders.
      if (!backend || copyingExamples.current) return false;
      return guardClose(async () => {
        if (backendRef.current !== backend || copyingExamples.current) return false;
        copyingExamples.current = true;
        setNewError(undefined);
        try {
          const { copyExamples } = await import('./lib/examples');
          const mounts = dir === '' ? await resolveMountsFor(backend) : undefined;
          if (backendRef.current !== backend) return false;
          const { contents, kernelspecs } = backend.services;
          const path = await copyExamples(contents, dir, kernelspecs.specs, mounts);
          // Not if the backend changed while the copy ran.
          if (backendRef.current !== backend) return false;
          revealPath(path);
          return true;
        } catch (e) {
          setNewError(`Couldn’t copy the examples: ${e instanceof Error ? e.message : String(e)}`);
          return false;
        } finally {
          copyingExamples.current = false;
        }
      });
    },
    [backend, guardClose, resolveMountsFor, revealPath],
  );

  // A notebook dropped on the window from Finder or Files is copied into
  // the sidebar's folder (or default writable mount in native multi-root mode) and opened (#216, #465).
  const drop = useFileDrop({
    contents: backend?.services.contents,
    dir: effectiveFolder,
    writable: folderWritable,
    onCopied: (paths, copiedTo) => {
      // Not if the backend changed while the copy ran (#1282).
      if (backendRef.current?.services.contents !== copiedTo) return;
      void openNotebook(paths[0]);
    },
    onError: setNewError,
  });

  // A failed New Notebook's notice goes once something else opens.
  useEffect(() => setNewError(undefined), [openPath, backend]);
  // Without a sidebar (native chrome or disconnected), assume the target folder is writable.
  useEffect(() => {
    if (!backend || native) setFolderWritable(true);
  }, [backend, native]);

  // The window title, which the Apple apps show, and `?open=` and `?dir=`
  // in step with the open notebook and the sidebar's folder, so a reload
  // (⌘R, or WebKit restarting the page) comes back to both. A launch file
  // not opened yet stays in the URL.
  useEffect(() => {
    document.title = titleFor(openPath, machineName);
    if (!openPath && pendingOpen.current) return;
    const search = withDir(withOpen(window.location.search, openPath), folder);
    if (search !== window.location.search) {
      history.replaceState(null, '', window.location.pathname + search);
    }
  }, [openPath, folder, machineName]);

  // The Mac app's window: its title bar's edited dot and proxy icon, and
  // its Save, close and quit prompts.
  /**
   * Connect to what the sheet picked. The launch file and folder belong to
   * the first backend: kept for a retry there (a corrected token) or when
   * this is the first pick, dropped for another.
   */
  const switchBackend = (c: BackendConfig) => {
    closeTry.current++;
    setBlockedClose(undefined);
    // The sheet's pick replaces a start screen pick still connecting (#815).
    pendingStart.current = undefined;
    if (config && !sameBackend(c, config)) {
      pendingOpen.current = undefined;
      setSidebarRoot('');
      history.replaceState(
        null,
        '',
        window.location.pathname + withDir(withOpen(window.location.search, undefined), ''),
      );
    }
    setConfig({ ...c });
  };
  /** Bumped by each Connect and Cancel in the sheet: a save that ends after either is stale. */
  const switchTry = useRef(0);
  /** The open notebook is saving before the sheet connects (#792). */
  const [savingForSwitch, setSavingForSwitch] = useState(false);
  /**
   * A connect the open notebook's save didn't let through (#792): the
   * sheet asks to keep editing, download a copy, or switch without saving.
   * `why` when the pane can't say: the save didn't finish in time.
   */
  const [blockedSwitch, setBlockedSwitch] = useState<{
    config: BackendConfig;
    controller: NotebookController;
    why?: string;
  }>();
  /**
   * Connecting closes the open notebook, and its services with the old
   * backend, so its edits are saved first (#792): only once they are does
   * the sheet connect. A failed save (the pane says why), or one the
   * server doesn't answer in time, leaves the choice to the person.
   */
  const connectFromSheet = async (c: BackendConfig) => {
    const attempt = ++switchTry.current;
    const open = controllerRef.current;
    // The controller outlives its pane: a data file or console opened since has none.
    if (open && open.path === openPath && (open.dirty || open.saveUnconfirmed)) {
      setSavingForSwitch(true);
      const saved = await saveWithTimeout(open);
      if (switchTry.current !== attempt) return;
      setSavingForSwitch(false);
      if (saved !== true) {
        setBlockedSwitch({
          config: c,
          controller: open,
          why: saved === 'late' ? 'The server didn’t answer in time.' : undefined,
        });
        return;
      }
    }
    switchBackend(c);
  };

  // The app's menus and toolbar run the page's commands (#205); a ref, so
  // the hooks stay put while what they act on changes.
  const runCommand = useRef<(id: string, arg?: string) => Promise<boolean>>(async () => false);
  runCommand.current = async (id, arg) => {
    const c = controller;
    // A command shows the notebook first, unless it is one of the few that don't (#1178).
    if (!KEEPS_REFERENCE.has(id)) setReference(undefined);
    switch (id) {
      case 'open': {
        // As `?open=`: the app may pass an absolute path.
        const path = arg && clean(arg);
        if (!backend || !path) return false;
        // A console tab keeps its console: the notebook gets a tab (#729).
        return openNotebook(path);
      }
      case 'new-duckdb-console':
        if (!backend) return false;
        // The app opens a console tab, with a new engine, and this page's
        // own content stays (#729).
        {
          const rawDir = clean(arg ?? folder);
          const dir = rawDir || (pickWritableMount(mountsState.current.mounts) ?? '');
          if (canOpenTabs()) {
            openTab({ console: 'duckdb', folder: dir });
            return true;
          }
          // A notebook open goes the way another notebook's opening takes it.
          const currentBackend = backend;
          return guardClose(() => {
            if (backendRef.current !== currentBackend) return false;
            showConsole(startConsole(recentsKey(currentBackend.config), undefined, dir), dir);
            return true;
          });
        }
      case 'open-console': {
        // A recent console again (#735): a tab on the Mac, else in the page.
        const found = backend
          ? loadConsoles(recentsKey(backend.config)).find(r => r.id === arg)
          : undefined;
        if (!backend || !found) return false;
        if (canOpenTabs()) {
          openTab({ console: 'duckdb', folder: found.folder, session: found.id });
          return true;
        }
        // Already the one shown: it keeps its engine and scrollback.
        if (duck?.id === found.id && !openPath && duckFolder !== undefined) return true;
        const currentBackend = backend;
        return guardClose(() => {
          if (backendRef.current !== currentBackend) return false;
          showConsole(found, found.folder);
          return true;
        });
      }
      case 'clear-recent-consoles':
        if (!backend) return false;
        clearConsoles(recentsKey(backend.config));
        return true;
      case 'rename':
        // The shown console's name; a notebook's is below.
        if (backend && duck && !openPath && duckFolder !== undefined) {
          const name = arg?.trim();
          if (!name) return false;
          renameConsole(recentsKey(backend.config), duck.id, name, duckFolder);
          setDuck({ ...duck, name });
          return true;
        }
        break;
      case 'close':
        // The tab's console stays until the tab closes.
        if (consoleTab) return false;
        if (!openPath && duckFolder !== undefined) {
          setDuckFolder(undefined);
          return true;
        }
        // Without saving: the app closes a notebook it moved to the Trash.
        if (!openPath) return false;
        closeTry.current++;
        setBlockedClose(undefined);
        c?.discard();
        setOpenPath(undefined);
        return true;
      case 'close-notebook': {
        // The palette's Close Notebook (#1168): saves first, and a failed save
        // asks, as opening another notebook does. `close` discards, for the
        // app's trash.
        if (consoleTab || !openPath) return false;
        const currentBackend = backend;
        return guardClose(() => {
          if (backendRef.current !== currentBackend) return false;
          setOpenPath(undefined);
          return true;
        });
      }
      case 'new-notebook':
        if (!backend) return false;
        // A failure shows the page's notice (#195) and returns false.
        return newNotebook(clean(arg ?? ''));
      case 'set-dir':
        setFolder(clean(arg ?? ''));
        return true;
      case 'open-examples':
        return openExamples(clean(arg ?? ''));
      case 'shutdown-kernel': {
        // By session id, or by the notebook's path as `open` takes it.
        const s = running.find(r => r.id === arg || (!!arg && r.path === clean(arg)));
        if (!backend || !s) return false;
        // False, not a rejection: the app runs commands without waiting.
        return backend.services.sessions.shutdown(s.id).then(
          () => true,
          () => false,
        );
      }
      case 'shutdown-others': {
        if (!backend) return false;
        const others = running.filter(r => r.path !== openPath);
        // Each one tried; false when any failed.
        const done = await Promise.allSettled(
          others.map(r => backend.services.sessions.shutdown(r.id)),
        );
        return done.every(d => d.status === 'fulfilled');
      }
      case 'search': {
        // The app's sidebar searches through the page (#240).
        const request = searchRequest(arg);
        if (!request) return false;
        setNativeSearch(request);
        return true;
      }
      case 'go-to-cell': {
        // A heading in the app's Outline (#212): the cell's index.
        const index = Number(arg);
        if (!c || arg === undefined || arg === '' || !Number.isInteger(index)) return false;
        return c.goToCell(index);
      }
      case 'go-to-cell-number': {
        // What the palette asks for (#1168): counted from 1, as people count.
        const text = arg?.trim() ?? '';
        const n = /^\d+$/.test(text) ? Number(text) : NaN;
        if (!c || !Number.isSafeInteger(n) || n < 1 || n > c.cellCount) return false;
        return c.goToCell(n - 1);
      }
      case 'show-reference':
        // The page's own view only; the apps open the reference in a tab (#1178).
        if (native) return false;
        showReference({});
        return true;
      case 'search-files':
        // The page's own sidebar only; the apps draw theirs (#1168).
        if (native || !backend) return false;
        setSidebarOpen(true);
        setSearchFocus(n => n + 1);
        return true;
      case 'find-in-notebook':
        // The Mac and iPad apps' Find tab (#879): what its notebook cells must hold,
        // debounced there; an empty query clears the matches.
        setFindQuery(arg?.trim() ?? '');
        return true;
      case 'refresh-kernels':
        // The app came to the front (#350): kernelspecs may have changed.
        if (!backend) return false;
        return backend.services.kernelspecs.refreshSpecs().then(
          () => true,
          () => false,
        );
      case 'clear-recents':
        if (!backend) return false;
        clearRecents(recentsKey(backend.config));
        return true;
      case 'file-moved': {
        // The app's sidebar renames and deletes with the file system, which
        // the contents manager doesn't hear of (#240).
        // Its sidebar lists the app's own files, so only that server's
        // Recents follow: a remote one may hold the same path. It also tells
        // a window on another server of this Mac, with that server's paths,
        // and has told its own device ledger then (#1226).
        const move = fileMove(arg);
        if (!move) return false;
        if (!backend || !isSidebarServer(backend.config)) {
          // One with an id waits until the page connects to that server (#1232).
          pendingUnheard.current.push(...unheardMoves([move]));
          return false;
        }
        if (move.id && isMoveAppliedHere(move.id)) {
          // The page applied it as it connected, and the command waited in the
          // app's queue: moving what is kept by path a second time could undo
          // a later move (#1232). A console begun since has the old folder.
          followMove(backend, move, { stored: false });
          if (move.to !== null) {
            moveConsoleFolders(recentsKey(backend.config), move.from, move.to);
          }
          return true;
        }
        // Also when another page has applied it: this one may have saved a
        // draft at the old path since.
        followMove(backend, move, { report: isAppServer(backend.config) });
        if (move.id) confirmMove(move.id);
        return true;
      }
      case 'show-shortcuts':
        // The read-only overlay, in the apps too: editing is Customize… (#1170).
        // Not over another sheet or the palette, as `command-palette` isn't: the
        // apps' Help item then opens Settings › Shortcuts, as it did before the
        // overlay, rather than nothing. A browser has no such screen. With the
        // overlay itself up, the item closes it, as its key does: not a swap
        // for Settings, whose close would hand focus back behind it.
        if (overlayOpenRef.current) closeOverlay();
        else if (!otherSheetShown.current && !paletteOpenRef.current) showOverlay();
        else if (showAppSettings('shortcuts')) closeOverlay();
        return true;
      case 'show-settings':
        openSettings();
        return true;
      case 'command-palette':
        if (!otherSheetShown.current) setPaletteOpen(true);
        return true;
      case 'toggle-variables':
        toggleInspectorTab('variables');
        return true;
      case 'toggle-agent':
        toggleInspectorTab('agent');
        return true;
      case 'app-commands': {
        // The app's own menus, for the palette (#1166).
        const list = parseAppCommands(arg);
        if (list === null) return false;
        setAppCommands(list);
        registerAppCommands(list);
        return true;
      }
      case 'toggle-sidebar':
        setSidebarOpen(open => !open);
        return true;
      case 'toggle-inspector':
        // The page's inspector reopens on the tab it last showed, as its
        // key does.
        toggleInspector();
        return true;
      case 'toggle-journal':
        if (!c) return false;
        c.toggleJournal();
        return true;
      case 'toggle-type-errors':
        setTypeErrorsEnabled(!typeErrorsEnabled());
        return true;
      case 'go-to-definition':
        return c ? c.goToDefinition() : false;
      case 'rename-symbol':
        // With a new name when the palette asked for it, else the cursor's input.
        return c ? c.renameSymbol(arg) : false;
      case 'toggle-live-markdown':
        setLiveMarkdownEnabled(!liveMarkdownEnabled());
        return true;
      case 'toggle-wrap-code':
        setWrapCodeEnabled(!wrapCodeEnabled());
        return true;
      case 'watch-memory':
        if (arg !== 'on' && arg !== 'off') return false;
        setWatchMemory(arg === 'on');
        return true;
      case 'window-active':
        if (arg !== 'on' && arg !== 'off') return false;
        setWindowActive(arg === 'on');
        return true;
      case 'on-screen-keyboard':
        if (arg !== 'on' && arg !== 'off') return false;
        setAppKeyboardUp(arg === 'on');
        return true;
      case 'inspect-variables':
        if (arg !== 'on' && arg !== 'off') return false;
        setAppVariables(arg === 'on');
        return true;
      case 'toggle-variable': {
        const path = variablePath(arg);
        const vars = appVariablesRef.current;
        const node = path ? findVariableNode(vars.state, path) : undefined;
        if (!node) return false;
        await vars.toggle(node);
        return true;
      }
      case 'expand-all-variables': {
        const vars = appVariablesRef.current;
        if (vars.state.kind !== 'ready') return false;
        await vars.expandAll();
        return true;
      }
      case 'collapse-all-variables': {
        const vars = appVariablesRef.current;
        if (vars.state.kind !== 'ready') return false;
        vars.collapseAll();
        return true;
      }
      case 'page-variable': {
        const req = variablePageRequest(arg);
        const vars = appVariablesRef.current;
        const node = req ? findVariableNode(vars.state, req.path) : undefined;
        if (!req || !node || !node.variablesReference) return false;
        await vars.setPage(node, req.start, req.count);
        return true;
      }
      case 'focus-variable': {
        const path = variableFocusPath(arg);
        const vars = appVariablesRef.current;
        if (!path || vars.state.kind !== 'ready' || isSyntheticVariablePath(path)) return false;
        if (!path.length) {
          await vars.focus([]);
          return true;
        }
        const node = nodeAt(vars.state.variables, path);
        if (!node || !node.variablesReference) return false;
        await vars.focus(path, node);
        return true;
      }
      case 'query-variables': {
        const update = variableQueryUpdate(arg);
        const vars = appVariablesRef.current;
        if (!update || vars.state.kind !== 'ready') return false;
        if (update.rootFilter !== undefined) vars.setRootFilter(update.rootFilter);
        if (update.rootSort !== undefined) vars.setRootSort(update.rootSort);
        if (update.hideFunctions !== undefined) vars.setHideFunctions(update.hideFunctions);
        if (update.collectionFilter !== undefined) {
          vars.setCollectionFilter(update.collectionFilter);
        }
        if (update.collectionSortBy !== undefined || update.collectionSortDir !== undefined) {
          const current = vars.state.query;
          vars.setCollectionSort(
            update.collectionSortBy ?? current?.collectionSortBy ?? 'natural',
            update.collectionSortDir ?? current?.collectionSortDir ?? 'asc',
          );
        }
        return true;
      }
      case 'eval-variable': {
        const expr = arg?.trim();
        const vars = appVariablesRef.current;
        if (!expr || vars.state.kind !== 'ready') return false;
        await vars.evaluate(expr);
        return true;
      }
      case 'dismiss-eval-variable': {
        const vars = appVariablesRef.current;
        if (vars.state.kind !== 'ready') return false;
        vars.dismissEval();
        return true;
      }
      case 'pin-variable': {
        const expr = arg?.trim();
        const vars = appVariablesRef.current;
        if (!expr || vars.state.kind !== 'ready') return false;
        return pinSucceeded(await vars.pinExpression(expr));
      }
      case 'unpin-variable': {
        const id = arg?.trim();
        const vars = appVariablesRef.current;
        if (!id || vars.state.kind !== 'ready') return false;
        return vars.unpinExpression(id);
      }
      case 'expand-variable': {
        const path = variablePath(arg);
        const vars = appVariablesRef.current;
        if (!path || vars.state.kind !== 'ready') return false;
        const node = findVariableNode(vars.state, path);
        if (!node) return false;
        openExpandedVariable(node, path, vars.state.capabilities);
        return true;
      }
      case 'agent-open':
        if (arg !== 'on' && arg !== 'off') return false;
        setAppAgent(arg === 'on');
        return true;
      case 'agent-send': {
        const prompt = arg?.trim();
        if (!prompt || !agentSettings.enabled) return false;
        const session = agentSessionRef.current ?? (await agentReadyRef.current);
        if (!session) return false;
        await session.send(prompt);
        return true;
      }
      case 'agent-stop': {
        const session = agentSessionRef.current ?? (await agentReadyRef.current);
        if (!session) return false;
        await session.stop();
        return true;
      }
      case 'agent-approve': {
        const parsed = agentApprovalArg(arg);
        if (!parsed || !agentSessionRef.current) return false;
        return agentSessionRef.current.resolveApproval(parsed.id, parsed.decision);
      }
      case 'agent-edit': {
        const parsed = agentEditArg(arg);
        if (!parsed || !agentSessionRef.current) return false;
        return agentSessionRef.current.resolveEdit(parsed.id, parsed.decision);
      }
      case 'agent-mode': {
        const mode = agentModeArg(arg);
        if (!mode) return false;
        const session = agentSessionRef.current ?? (await agentReadyRef.current);
        if (!session) return false;
        session.setApprovalMode(mode);
        return true;
      }
      case 'agent-reset': {
        const session = agentSessionRef.current ?? (await agentReadyRef.current);
        if (!session) return false;
        await session.reset();
        return true;
      }
      case 'connect':
        openConnect();
        return true;
    }
    if (!c) return false;
    switch (id) {
      case 'save':
        return c.save();
      case 'review-recovery':
        if (!c.reviewRecovery) return false;
        c.reviewRecovery();
        return true;
      case 'download':
        c.download();
        return true;
      case 'rename':
        // A new name, as the title takes it: saves first and keeps the
        // kernel, and a failure shows the page's notice.
        if (!arg) return false;
        return c.rename(arg);
      case 'trust':
        await c.trust();
        return true;
      case 'publish':
        if (!publishAvailable(backend)) return false;
        setPublishFor({ path: c.path, name: c.name });
        return true;
      case 'export':
        if (!publishAvailable(backend) || !EXPORT_FORMATS.includes(arg as ExportFormat)) {
          return false;
        }
        await c.exportAs(arg as ExportFormat);
        return true;
      case 'run-with-params':
        if (c.readOnly || !runAvailable(backend)) return false;
        setRunFor({
          path: c.path,
          name: c.name,
          params: lastParams.current.get(c.path) ?? c.recordedParams(),
        });
        return true;
      case 'notebook-access':
        if (!hostGrantsAvailable(backend)) return false;
        setAccessFor({ path: c.path, name: c.name, wants: c.hostWants() });
        return true;
      case 'run':
        await c.run();
        return true;
      case 'run-all':
        await c.runAll();
        return true;
      case 'clear-outputs':
        c.clearOutputs();
        return true;
      case 'interrupt':
        await c.interrupt();
        return true;
      case 'restart':
        await c.restart();
        return true;
      case 'restart-run-all':
        await c.restartAndRunAll();
        return true;
      case 'insert-code':
        c.insert('code');
        return true;
      case 'insert-markdown':
        c.insert('markdown');
        return true;
      case 'insert-snippet': {
        const snippet = referenceSnippet(arg);
        if (!snippet) return false;
        // A woken page's room may still be syncing, or reconnecting: wait
        // for it rather than refuse, up to a limit (#1211).
        if (!(await c.untilEditable())) return false;
        // The notebook shown now, which may have rendered again meanwhile.
        const now = shownRef.current;
        return now?.path === c.path ? now.insert('code', snippet.code) : false;
      }
      case 'cell-type':
        if (arg !== 'code' && arg !== 'markdown' && arg !== 'raw') return false;
        c.changeCellType(arg);
        return true;
      case 'change-kernel':
        if (!arg) return false;
        await c.changeKernel(arg);
        return true;
      default:
        return c.command(id);
    }
  };
  useEffect(
    () =>
      exposeHooks({
        save: async () => {
          const c = controllerRef.current;
          return (!c?.dirty && !c?.saveUnconfirmed) || (await c.save());
        },
        command: (id, arg) => runCommand.current(id, arg),
        call: (id, arg) => {
          // `test-crash-report`: the app's debug menu checks that reports arrive (#318, #319).
          if (id === 'test-crash-report') return sendTestReport();
          // `add-examples`: the iPhone and iPad add the examples to their
          // own folder on first launch (#463). The folder's path, or null.
          if (id === 'add-examples') {
            const b = backendRef.current;
            // Only the app's own server: not a remote the page connected to.
            if (!b || !isAppServer(b.config)) {
              return Promise.reject(new Error('Not connected to the app’s server.'));
            }
            const dir = clean(arg ?? '');
            const { contents, kernelspecs } = b.services;
            return (async () => {
              const [{ addExamples }, mounts] = await Promise.all([
                import('./lib/examples'),
                dir === '' ? resolveMountsFor(b) : Promise.resolve(undefined),
              ]);
              return addExamples(contents, dir, kernelspecs.specs, mounts);
            })();
          }
          return agentCall(id, arg);
        },
      }),
    [resolveMountsFor],
  );
  // The Apple apps edit other files in their own editor, on their own
  // server or its mount of a connected machine: the one this page came
  // from, whatever it mounts (#855).
  const editsFiles = canOpenFiles() && !!backend && isAppOrMountedServer(backend.config);

  const dirty = !!openPath && controller?.path === openPath && controller.dirty;
  useEffect(() => postDocument({ path: openPath ?? null, dirty }), [openPath, dirty]);

  // Everything the app's toolbar and menus show (#205), and its Running
  // list (#225).
  // The kernel list follows kernelspecs installed or removed while the
  // page is open (#350): the manager's poll, a return to the page, or the
  // app's `refresh-kernels`.
  const specs = backend?.services.kernelspecs.specs ?? undefined;
  // Where the server runs kernels when that is a remote, and which specs run
  // there (ganymede#969, #832): JupyterLab's manager drops those keys.
  const places = useKernelPlaces(
    backend?.config.kind === 'ganymede' ? backend.services.serverSettings : undefined,
  );
  // Newer `ganymede` binary reported by `GET /api/update` (#826): web UI only.
  const { update: serverUpdate, dismiss: dismissServerUpdate } = useServerUpdate(backend);
  // Server capabilities (Ganymede vs standard Jupyter server, #706).
  const capabilities = useServerCapabilities(backend);
  useSignals(backend?.services.sessions.runningChanged, backend?.services.kernelspecs.specsChanged);
  useEffect(
    () => (backend ? refreshKernelsOnReturn(backend.services.kernelspecs) : undefined),
    [backend],
  );
  const sessions = [...(backend?.services.sessions.running() ?? [])];
  // Each kernel's memory for the app's Running list (#241), as the page's
  // sidebar asks for it: not from a backend whose kernels all run in the page
  // or a server confirmed to lack jupyter-resource-usage (#706).
  const memory = useKernelMemory(
    backend?.config.kind === 'ganymede' &&
      backend.config.kernels !== 'page' &&
      capabilities?.resourceUsage !== false
      ? backend.services.serverSettings
      : undefined,
    sessions.flatMap(s => (s.kernel ? [s.kernel.id] : [])),
    native && watchMemory,
  );
  const running = runningSessions(sessions, specs, memory);
  const runningKey = JSON.stringify(running);
  const shown = !!openPath && controller?.path === openPath ? controller : undefined;
  const shownPath = shown?.path;
  // The API Reference's Insert takes a TypeScript notebook that can be edited (#1178).
  const insertKernelLanguage =
    (shown?.kernelName ? specs?.kernelspecs[shown.kernelName]?.language : undefined) ??
    shown?.language;
  const canInsertExample =
    !!shown && !shown.readOnly && !shown.journal && isTypeScriptLanguage(insertKernelLanguage);
  const canInsertRef = useRef(false);
  canInsertRef.current = canInsertExample;
  const insertExample = useCallback((code: string): boolean => {
    const c = shownRef.current;
    return !!c && canInsertRef.current && c.insert('code', code);
  }, []);
  // A notebook or console opened from elsewhere replaces the reference (#1178).
  useEffect(() => setReference(undefined), [openPath, duckId]);
  const wantsKey = JSON.stringify(shown?.hostWants() ?? []);
  const accessPath = useRef<string | undefined>(undefined);
  // A connected machine's grants come through the app's mount, which
  // forwards them only when the app bundles a Ganymede with ganymede#973
  // (#868). Its answer below decides: until it answers, and after a
  // failure that isn't the mount's 404, Notebook Access is dimmed in the
  // machine's window. A 404 means the mount has no route at all, so the
  // item opens the sheet, which says the app needs a newer version. A
  // server keeps `hostGrantsAvailable`'s answer, as before.
  const machine = backend?.config.kind === 'ganymede' ? !!backend.config.machine : false;
  const hostGrants = hostGrantsAvailable(backend) && (!machine || machineGrants === true);
  useEffect(() => {
    const wants = JSON.parse(wantsKey) as string[];
    const none = (m: string[]) => (m.length ? [] : m);
    if (!shownPath || !backend || !hostGrantsAvailable(backend)) {
      setAccessMissing(none);
      return;
    }
    // A server's grants matter only while the notebook asks for something.
    // A machine's page needs the answer itself, which says whether the
    // mount forwards them at all (#868).
    if (wants.length === 0 && !machine) {
      setAccessMissing(none);
      return;
    }
    // Another notebook, or another place: drop the last one's list until
    // this one's loads. A recheck of the same notebook keeps it, so the
    // button doesn't flicker.
    const key = `${machine && backend.config.kind === 'ganymede' ? backend.config.machine : ''}:${shownPath}`;
    if (accessPath.current !== key) {
      setAccessMissing(none);
      if (machine) setMachineGrants(undefined);
    }
    accessPath.current = key;
    let cancelled = false;
    loadHostGrants(backend, shownPath).then(
      grants => {
        if (cancelled) return;
        if (machine) setMachineGrants(true);
        setAccessMissing(missingWants(wants, grants));
      },
      (err: unknown) => {
        if (cancelled) return;
        // No grant info: the mount answers 404 when the app's bundled
        // Ganymede predates ganymede#973, and the padlock shows nothing.
        // That 404 keeps Notebook Access available, so the sheet opens
        // and says the app needs a newer version; any other failure
        // leaves a machine without it (#868).
        if (machine) setMachineGrants(err instanceof NoGrantsRoute);
        setAccessMissing(none);
      },
    );
    return () => {
      cancelled = true;
    };
  }, [shownPath, backend, wantsKey, accessChecked, machine]);
  const accessKey = JSON.stringify(accessMissing);
  const showInspector = inspectorOpen && !!shown;
  const shownRef = useRef(shown);
  shownRef.current = shown;
  const agentViewing = (showInspector && inspectorTab === 'agent') || appAgent;
  const agentNotebookPath = openPath && !dataKind(openPath) && !openFailed ? openPath : undefined;
  const [loadedAgentKey, setLoadedAgentKey] = useState<string>();
  // The key is looked up here, not in render: opening the agent may mint and
  // store one (#1226). A rename moves the entry first, here or in another page
  // told of it, so the same key comes back and the session stays.
  useEffect(() => {
    const config = backend?.config;
    if (!agentSettings.enabled || !config || !agentNotebookPath) {
      setLoadedAgentKey(undefined);
      return;
    }
    const root = agentLocalRoot();
    if (agentViewing) {
      setLoadedAgentKey(openAgentStorageKey(config, agentNotebookPath, root));
    } else {
      const mapped = mappedAgentStorageKey(config, agentNotebookPath, root);
      setLoadedAgentKey(prev => (prev === mapped ? prev : undefined));
    }
  }, [agentSettings.enabled, backend, agentNotebookPath, agentViewing]);
  const [agentSnapshot, setAgentSnapshot] = useState<AgentSnapshot>(() =>
    emptyAgentSnapshot(agentSettings),
  );
  useEffect(() => {
    if (loadedAgentKey) return;
    setAgentSnapshot(emptyAgentSnapshot(agentSettings));
  }, [loadedAgentKey, agentSettings]);
  // Lazily load Pi Durable only once the agent is enabled in Settings AND opened (#123).
  useEffect(() => {
    if (!loadedAgentKey || !backend) {
      agentReadyRef.current = null;
      return;
    }
    let cancelled = false;
    let session: AgentSessionHandle | undefined;
    let unsubscribe: (() => void) | undefined;
    /** The open notebook's folder: what `cwd` and `data_query` read from. */
    const agentFolder = () => {
      const currentPath = shownRef.current?.path;
      if (currentPath && currentPath.includes('/')) {
        return currentPath.slice(0, currentPath.lastIndexOf('/'));
      }
      return sidebarRootRef.current ?? '';
    };
    /** The files the agent may read: the sidebar's folder, or the notebook's folder. */
    const agentWorkspaceRoot = () => {
      const b = backendRef.current;
      const macRootServer = !!b && canOpenTabs() && isAppServer(b.config);
      return resolveAgentWorkspaceRoot({
        sidebarRoot: sidebarRootRef.current,
        notebookPath: shownRef.current?.path,
        macRootServer,
      });
    };
    const ready = import('./lib/agent-runtime')
      .then(async ({ createAgentSession }) => {
        if (cancelled) return null;
        session = createAgentSession({
          storageKey: loadedAgentKey,
          target: {
            notebook: () => shownRef.current?.sharedModel,
            kernel: () => shownRef.current?.kernel,
            contents: () => backendRef.current?.services.contents,
            serverSettings: () => mountsSettings(backendRef.current),
            workspaceRoot: agentWorkspaceRoot,
            notebookPath: () => shownRef.current?.path,
            cwd: agentFolder,
            readOnly: () => !!shownRef.current?.readOnly,
            trusted: () => shownRef.current?.trusted ?? true,
            languageService: () => shownRef.current?.languageService?.(),
            // `data_query` (#1157): read-only SQL over the workspace's data
            // files, run on the console's DuckDB reading. The module, and
            // DuckDB with it, load on the first query; it reads the backend
            // and the notebook now, as the other hooks do.
            dataQuery: async (sql, options) => {
              const { createAgentDataQuery } = await import('./lib/agent-data');
              return createAgentDataQuery({
                backend: () => backendRef.current ?? null,
                notebookFolder: agentFolder,
                workspaceRoot: agentWorkspaceRoot,
              })(sql, options);
            },
            runCells: (indices, signal) => {
              const current = shownRef.current;
              if (!current?.runCells) {
                return Promise.resolve({
                  ok: false,
                  results: [],
                  error: 'No notebook is open.',
                });
              }
              return current.runCells(indices, signal);
            },
            restartAndRunAll: signal => {
              const current = shownRef.current;
              if (!current?.restartAndRunCells) {
                return Promise.resolve({
                  ok: false,
                  results: [],
                  error: 'No notebook is open.',
                });
              }
              return current.restartAndRunCells(signal);
            },
            // Only a Ganymede server makes the page (#1150): elsewhere the
            // hook stays undefined and `notebook_publish` refuses. Read the
            // backend now, as the other hooks do, not when the session was
            // made.
            publishPage: publishAvailable(backend)
              ? opts => {
                  const current = shownRef.current;
                  if (!current?.publishedPage) {
                    return Promise.reject(new Error('No notebook is open.'));
                  }
                  if (!publishAvailable(backendRef.current)) {
                    return Promise.reject(
                      new Error("This notebook's backend can't make the page."),
                    );
                  }
                  return current.publishedPage(opts);
                }
              : undefined,
          },
        });
        agentSessionRef.current = session;
        setAgentSnapshot(session.snapshot);
        unsubscribe = session.subscribe(next => {
          if (!cancelled) setAgentSnapshot(next);
        });
        await session.ready();
        if (cancelled) return null;
        return session;
      })
      .catch(err => {
        if (!cancelled) {
          setAgentSnapshot({
            ...emptyAgentSnapshot(loadAgentSettings()),
            status: 'error',
            error: err instanceof Error ? err.message : String(err),
          });
        }
        return null;
      });
    agentReadyRef.current = ready;
    return () => {
      cancelled = true;
      unsubscribe?.();
      if (agentReadyRef.current === ready) agentReadyRef.current = null;
      if (agentSessionRef.current === session) agentSessionRef.current = null;
      if (session) void session.dispose();
    };
  }, [loadedAgentKey, backend]);
  // Refresh the agent snapshot when notebook trust changes so the safety-valve badge stays current.
  useEffect(() => {
    agentSessionRef.current?.refreshTargetState();
  }, [shown?.trusted]);
  // Post agent snapshots to the native app's dedicated `agent` handler while its Agent tab shows.
  useEffect(() => {
    if (!appAgent) return;
    postAgent(agentSnapshot);
  }, [appAgent, agentSnapshot]);
  const handleAgentSend = useCallback((prompt: string) => {
    void (agentSessionRef.current
      ? agentSessionRef.current.send(prompt)
      : agentReadyRef.current?.then(s => s?.send(prompt)));
  }, []);
  const handleAgentStop = useCallback(() => {
    void (agentSessionRef.current
      ? agentSessionRef.current.stop()
      : agentReadyRef.current?.then(s => s?.stop()));
  }, []);
  const handleAgentApprove = useCallback((id: string, decision: ApprovalDecision) => {
    agentSessionRef.current?.resolveApproval(id, decision);
  }, []);
  const handleAgentResolveEdit = useCallback((id: string, decision: EditDecision) => {
    agentSessionRef.current?.resolveEdit(id, decision);
  }, []);
  const handleAgentSetApprovalMode = useCallback((mode: ApprovalMode) => {
    if (agentSessionRef.current) {
      agentSessionRef.current.setApprovalMode(mode);
    } else {
      void agentReadyRef.current?.then(s => s?.setApprovalMode(mode));
    }
  }, []);
  const handleAgentReset = useCallback(() => {
    void (agentSessionRef.current
      ? agentSessionRef.current.reset()
      : agentReadyRef.current?.then(s => s?.reset()));
  }, []);
  // The app's inspector's Variables view (#249), for the notebook shown.
  const inspected = useVariables(shown?.kernel, shown?.status, appVariables);
  const appVariablesRef = useRef(inspected);
  appVariablesRef.current = inspected;
  const variablesKey = useMemo(
    () =>
      appVariables
        ? JSON.stringify(pageVariables(inspected.state, inspected.expanded, inspected.expandingAll))
        : 'null',
    [appVariables, inspected.state, inspected.expanded, inspected.expandingAll],
  );
  // The app's sidebar's search and Recents (#240): the page's sidebar has
  // its own, so these run only with `chrome=native`.
  const [nativeSearch, setNativeSearch] = useState<SearchRequest>({ query: '' });
  // The Mac and iPad apps' Find field (#879): its notebook's matches are computed
  // there, and posted in the native state (`notebookFind`).
  const [findQuery, setFindQuery] = useState('');
  const found = useFileSearch(
    native ? backend?.services.contents : undefined,
    nativeSearch.dir ?? '',
    nativeSearch.query,
    !!nativeSearch.contents,
    mountEvents.at(-1)?.seq ?? 0,
  );
  // The hook's state belongs to the last request until its effect has
  // seen this one: until then this is searching, not the old matches
  // under the new query.
  const [settled, setSettled] = useState(nativeSearch);
  useEffect(() => setSettled(nativeSearch), [nativeSearch]);
  const searchKey = useMemo(
    () =>
      JSON.stringify(
        pageSearch(
          nativeSearch.query,
          settled === nativeSearch ? found : { matches: [], searching: true, truncated: false },
          editsFiles,
        ),
      ),
    [nativeSearch, settled, found, editsFiles],
  );
  const recents = useRecents(native ? backend : undefined, openPath);
  const recentsKeyed = JSON.stringify(recents);
  // The recent consoles (#735): for the app's File > Open Recent Console and the palette.
  const consoles = listedConsoles(useConsoles(backend));
  const consolesKeyed = JSON.stringify(
    consoles.map(c => ({ id: c.id, name: c.name, folder: c.folder })),
  );
  const consoleShown = !!backend && !openPath && duckFolder !== undefined && !!duck;
  const consoleKeyed = JSON.stringify(consoleShown && duck ? duck : null);
  useEffect(() => {
    const kernel = shown?.kernelName ?? null;
    postState({
      path: openPath ?? null,
      title: shown?.title ?? null,
      dirty,
      status: shown?.status ?? null,
      kernel,
      kernelDisplayName:
        shown?.missingKernel ??
        (kernel ? (specs?.kernelspecs[kernel]?.display_name ?? kernel) : null),
      // The running kernel's kernelspec first, then the file's own metadata
      // (#867).
      kernelLanguage:
        (kernel ? specs?.kernelspecs[kernel]?.language : null) ?? shown?.language ?? null,
      kernelVersionLine: shown?.kernelVersionLine ?? null,
      kernelMissing: !!shown?.missingKernel,
      locked: shown?.locked ?? false,
      readOnly: shown?.readOnly ?? false,
      saveAttention: shown?.saveAttention ?? false,
      saving: shown?.saving ?? false,
      offlineEdits: shown?.offlineEdits ?? false,
      serverStopped: shown?.serverStopped,
      saveUnconfirmed: shown?.saveUnconfirmed ?? false,
      trusted: shown?.trusted ?? true,
      hostGrants,
      publish: publishAvailable(backend),
      runParams: runAvailable(backend),
      accessWanted: JSON.parse(accessKey) as string[],
      cellType: shown?.cellType ?? null,
      editingCell: shown?.editingCell ?? false,
      activeCell: shown?.activeCell ?? null,
      cellCount: shown?.cellCount ?? 0,
      notebookOpen: !!shown,
      ranCellCount: shown?.ranCellCount ?? 0,
      journal: shown?.journal ?? false,
      isJournal: shown?.isJournal ?? false,
      liveMarkdown,
      kernels: Object.values(specs?.kernelspecs ?? {}).flatMap(k =>
        k
          ? [
              {
                name: k.name,
                displayName: k.display_name,
                device: offersDevice(k),
                ...(places.gateway.includes(k.name) && places.remote
                  ? { gateway: places.remote.name }
                  : {}),
              },
            ]
          : [],
      ),
      kernelsRemote: places.remote,
      backend: backend ? { label: backend.label, detail: backend.detail } : null,
      running: JSON.parse(runningKey) as RunningSession[],
      recents: JSON.parse(recentsKeyed) as string[],
      console: JSON.parse(consoleKeyed) as PageState['console'],
      consoles: native ? (JSON.parse(consolesKeyed) as PageState['consoles']) : [],
      search: JSON.parse(searchKey) as PageState['search'],
      outline: shown?.outline ?? [],
      // Answer empty only once opening has failed (#891): while the notebook
      // is still opening, leave notebookFind null so the Find tab keeps
      // "Searching…" instead of flashing "No matches".
      notebookFind: shown
        ? shown.notebookFind
        : openFailed && findQuery
          ? { query: findQuery, matches: [], more: 0 }
          : null,
      variables: JSON.parse(variablesKey) as PageState['variables'],
      ...(heardMoves.length ? { heardMoves } : {}),
    });
  }, [
    openPath,
    dirty,
    shown,
    openFailed,
    specs,
    places,
    backend,
    runningKey,
    recentsKeyed,
    consoleKeyed,
    consolesKeyed,
    native,
    searchKey,
    variablesKey,
    accessKey,
    hostGrants,
    findQuery,
    liveMarkdown,
    heardMoves,
  ]);

  // What the command palette lists, now: for its rows, and to find the
  // row a key assigned to one of its commands runs (#1169). A ref, so the
  // key handler below needs no more dependencies.
  const paletteContext = (): PaletteContext => ({
    path: shown?.path,
    folder: effectiveFolder,
    kernels: Object.values(specs?.kernelspecs ?? {}).flatMap(k =>
      k ? [{ name: k.name, displayName: k.display_name, device: offersDevice(k) }] : [],
    ),
    kernel: shown?.kernelName,
    recents: backend ? loadRecents(recentsKey(backend.config)) : [],
    consoles: consoles.filter(c => !(consoleShown && c.id === duck?.id)),
    journal: shown?.journal ?? false,
    readOnly: shown?.readOnly ?? false,
    trusted: shown?.trusted ?? true,
    hostGrants,
    publish: publishAvailable(backend),
    runParams: runAvailable(backend),
    canCreate: folderWritable,
    connected: !!backend,
    hasSession: running.some(r => r.path === openPath),
    otherSessions: running.filter(r => r.path !== openPath).length,
    // As the panel's New button: once the session has loaded.
    agentAvailable: agentSettings.enabled && !!loadedAgentKey,
    agentRunning: agentSnapshot.status === 'running',
    sidebarOpen,
    // With the reference up the inspector can't be seen, and its row shows
    // it (#1259), so the row says Show.
    inspectorOpen: inspectorOpen && !reference,
    reference: !!reference,
    appCommands,
    native,
    appCommandsAvailable,
  });
  const paletteContextRef = useRef(paletteContext);
  paletteContextRef.current = paletteContext;
  /** Runs a palette entry as picking it does: the app's own in the app, else the page's. */
  const runEntry = useRef<(entry: PaletteEntry, arg: string | undefined) => void>(() => {});
  runEntry.current = (entry, arg) => {
    // The app's own commands (#1166) run in the app, not the page.
    if (entry.id.startsWith('app:')) {
      runAppCommand(entry.id.slice('app:'.length));
      return;
    }
    void runCommand.current(entry.id, arg);
  };

  // A key the person assigned to a command of the palette's (#1169): runs
  // that command as picking it does. A disabled command does nothing, but
  // the key is still taken, so it doesn't type.
  const runKeyedPaletteCommand = (e: KeyboardEvent) => {
    const row = PALETTE_SHORTCUTS.find(r => matches(e, r.id));
    if (!row || isAltGrText(e, row.id)) return;
    // The iPad's menu owns this key (#1345): it ran the command before the
    // page saw the press, so the page doesn't toggle again.
    if (appOwnsKey(row.id)) return;
    // A text field outside the notebook (the sidebar's search, a sheet's
    // field) keeps the keys that type: only a modifier's key is the
    // command's there.
    const target = e.target;
    const typing =
      target instanceof HTMLElement &&
      (target.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(target.tagName)) &&
      !target.closest('.cm-editor');
    if (typing && !firesInTextField(e)) return;
    // Not over a sheet or the palette: its own keys come first, as for ⇧⌘P.
    if (otherSheetShown.current || paletteOpenRef.current) return;
    e.preventDefault();
    const entry = paletteEntries(paletteContextRef.current()).find(
      p => p.id === row.command && (row.arg === undefined || p.arg === row.arg),
    );
    if (!entry || entry.disabled) return;
    if (entry.prompt) {
      setPaletteStart(entry);
      setPaletteOpen(true);
      return;
    }
    runEntry.current(entry, entry.arg);
  };

  // ⌘S / Ctrl+S saves, as in any document app; ⇧⌘P opens the command
  // palette (#211); ⌃⌥S and ⌃⌥0 show and hide the page's sidebar and
  // inspector (#1166), where they are the page's: the sidebar in a browser,
  // the inspector in a browser or on the iPhone, which has no app command
  // handler. Windows reports AltGr as Ctrl+Alt, so AltGr+0 and AltGr+S,
  // which type characters on many layouts, are left to the cell.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (matches(e, 'save')) {
        e.preventDefault();
        void controller?.save();
      } else if (matches(e, 'command-palette')) {
        e.preventDefault();
        // Not over another sheet: its Esc would close it, not the palette.
        if (!otherSheetShown.current) setPaletteOpen(true);
      } else if (!native && matches(e, 'toggle-sidebar') && !isAltGrText(e, 'toggle-sidebar')) {
        e.preventDefault();
        setSidebarOpen(open => !open);
      } else if (
        !appCommandsAvailable &&
        matches(e, 'toggle-inspector') &&
        !isAltGrText(e, 'toggle-inspector')
      ) {
        // The inspector is for a notebook, as its palette row is.
        if (!shown) return;
        e.preventDefault();
        toggleInspector();
      } else if (!e.defaultPrevented) {
        runKeyedPaletteCommand(e);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [controller, native, appCommandsAvailable, shown, toggleInspector]);

  // Esc on a sheet opened from the sidebar closes the sheet, not the sidebar.
  // Notebook Access or Publish.
  const notebookSheetOpen = !!accessFor || !!publishFor || !!runFor;
  const shownKernel = shown?.kernel;
  const modalTableKernel = useMemo(
    () => (shownKernel ? () => shownKernel : undefined),
    [shownKernel],
  );
  useEffect(() => {
    setExpandedVariable(undefined);
  }, [shownPath, shownKernel]);

  const sheetShown =
    sheetOpen ||
    !!blockedClose ||
    shortcutsOpen ||
    overlayOpen ||
    settingsOpen ||
    notebookSheetOpen ||
    paletteOpen ||
    !!expandedVariable;
  otherSheetShown.current =
    sheetOpen ||
    !!blockedClose ||
    shortcutsOpen ||
    overlayOpen ||
    settingsOpen ||
    notebookSheetOpen ||
    !!expandedVariable;
  useEffect(() => {
    if (!sidebarFloats || sheetShown) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setSidebarOpen(false);
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [sidebarFloats, sheetShown]);

  // From the notebook's H and ? (#1170). The apps' Help menu runs `show-shortcuts`.
  useEffect(() => {
    window.addEventListener(SHOW_SHORTCUTS_EVENT, showOverlay);
    return () => window.removeEventListener(SHOW_SHORTCUTS_EVENT, showOverlay);
  }, [showOverlay]);

  // From the sidebar, and later the Apple apps' Settings menu (#166).
  useEffect(() => {
    window.addEventListener(SHOW_SETTINGS_EVENT, openSettings);
    return () => window.removeEventListener(SHOW_SETTINGS_EVENT, openSettings);
  }, [openSettings]);

  return (
    <>
      <div
        className={`window ${sidebarOpen ? '' : 'sidebar-collapsed'} ${native ? 'chrome-native' : ''}`}
        data-scheme={scheme}
      >
        {!native && (
          <Sidebar
            backend={backend}
            capabilities={capabilities}
            visible={sidebarOpen}
            searchFocus={searchFocus}
            connecting={connecting}
            openPath={openPath}
            root={sidebarRoot}
            onOpen={path => {
              // Even the notebook already open: it shows over the reference (#1178).
              setReference(undefined);
              void openNotebook(path);
              afterPick();
            }}
            onOpenFile={
              editsFiles
                ? path => {
                    setReference(undefined);
                    openFile(path);
                    afterPick();
                  }
                : undefined
            }
            // Closes once the notebook opens, so a failure leaves the sidebar up.
            onNew={dir => void newNotebook(dir).then(opened => opened && afterPick())}
            onDirChange={setFolder}
            onDirWritableChange={setFolderWritable}
            mounts={mounts}
            outline={shown?.outline}
            onOutline={item => {
              setReference(undefined);
              shown?.goToCell(item.cell);
              if (sidebarFloats) setSidebarOpen(false);
            }}
            onClose={sidebarFloats ? () => setSidebarOpen(false) : undefined}
            onOpenReference={target => {
              showReference(target);
              afterPick();
            }}
            onConnect={openConnect}
            onSettings={openSettings}
            mountEvents={mountEvents}
            actions={
              backend &&
              fileActions({
                contents: backend.services.contents,
                sessions: backend.services.sessions,
                openPath,
                controller,
                setOpenPath,
                // The person may be on another server by the time it is done.
                onMoved: (from, to) => followFolder(from, to, { on: backend }),
              })
            }
          />
        )}
        {sidebarFloats && (
          <div
            className="sidebar-scrim"
            aria-hidden="true"
            data-testid="sidebar-scrim"
            onClick={() => setSidebarOpen(false)}
          />
        )}
        <main className="main">
          {!native && (
            <Toolbar
              onAct={() => setReference(undefined)}
              controller={controller}
              sidebarOpen={sidebarOpen}
              onToggleSidebar={() => setSidebarOpen(o => !o)}
              onShowShortcuts={showOverlay}
              onShowPalette={() => setPaletteOpen(true)}
              onToggleJournal={() => void runCommand.current('toggle-journal')}
              onToggleVariables={() => toggleInspectorTab('variables')}
              variablesOpen={inspectorOpen && !reference && inspectorTab === 'variables'}
              onToggleAgent={() => toggleInspectorTab('agent')}
              agentOpen={inspectorOpen && !reference && inspectorTab === 'agent'}
              specs={specs}
              places={places}
              machine={machineName}
              place={backend ? placeOf(backend.config) : undefined}
              accessMissing={accessMissing}
              onNotebookAccess={() => void runCommand.current('notebook-access')}
              onPublish={
                publishAvailable(backend) ? () => void runCommand.current('publish') : undefined
              }
              onRunWithParams={
                runAvailable(backend) ? () => void runCommand.current('run-with-params') : undefined
              }
              onExport={
                publishAvailable(backend)
                  ? format => void runCommand.current('export', format)
                  : undefined
              }
            />
          )}
          <div
            className={`content${drop.active ? ' drop-active' : ''}${showInspector ? ' with-inspector' : ''}${reference && !native ? ' reference-open' : ''}`}
            {...drop.handlers}
          >
            {backend && openPath && dataKind(openPath) ? (
              // CSV, TSV, JSON and Parquet files show their data (#671).
              <DataPane
                key={`${backend.config.kind}:${openPath}`}
                backend={backend}
                path={openPath}
                onOpenAsText={editsFiles ? () => openFile(openPath) : undefined}
                onOpenNotebook={setOpenPath}
              />
            ) : backend && duckFolder !== undefined && duck ? (
              <DuckdbConsole
                key={`${backend.config.kind}:duck:${duckId}`}
                backend={backend}
                folder={duckFolder}
                id={duck.id}
                name={duck.name}
                onRename={name => void runCommand.current('rename', name)}
                onOpenConsole={id => void runCommand.current('open-console', id)}
                onOpenNotebook={openNotebook}
              />
            ) : backend && openPath ? (
              <NotebookPane
                key={`${backend.config.kind}:${openPath}`}
                backend={backend}
                path={openPath}
                capabilities={capabilities}
                places={places}
                native={native}
                findQuery={findQuery}
                pendingEdits={agentSnapshot.pendingEdits}
                onResolveEdit={handleAgentResolveEdit}
                onController={setController}
                onLoadError={onLoadError}
                onRenamed={followRename}
              />
            ) : waiting ? (
              <div className="pane-message" role="status">
                <p>
                  {waiting === 'unknown'
                    ? `${machineName} isn’t connected in Settings, or its connection hasn’t come up.`
                    : `Couldn’t reach ${machineName}.`}
                </p>
                <p>
                  {pendingOpen.current
                    ? `${pendingOpen.current.split('/').pop()} opens when it answers.`
                    : 'Reconnecting when it answers.'}
                </p>
                <p>
                  <button className="pane-message-action" onClick={() => retryNow.current?.()}>
                    Retry
                  </button>
                </p>
              </div>
            ) : (
              <EmptyState
                backend={backend}
                // Also before the first connection starts, and while the page
                // asks whether this server has us signed in: otherwise the
                // first frames show Connect…, then the welcome.
                connecting={connecting || probing || (!!config && !backend && !error)}
                onNew={() => void newNotebook(effectiveFolder)}
                canCreate={folderWritable}
                canCreateTitle={
                  folder === ''
                    ? 'Open a folder in the sidebar to create a notebook'
                    : 'This folder is read-only'
                }
                onOpenExamples={() => void openExamples(folder)}
                onConnect={openConnect}
                native={native}
                onTry={() => {
                  // As the sheet does for another backend: a launch file or
                  // console belongs to the first one.
                  pendingOpen.current = undefined;
                  pendingConsole.current = undefined;
                  pendingStart.current = { kind: 'try' };
                  setConfig({ kind: 'browser' });
                }}
                onOpenFile={file => {
                  pendingOpen.current = undefined;
                  pendingConsole.current = undefined;
                  pendingStart.current = { kind: 'open', file };
                  setConfig({ kind: 'browser' });
                }}
                folder={effectiveFolder}
                onShowFolder={native || sidebarOpen ? undefined : () => setSidebarOpen(true)}
                onOpenSample={
                  backend &&
                  (async () => {
                    const { contents, kernelspecs } = backend.services;
                    let target = folder;
                    if (folder === '') {
                      const resolvedMounts = await resolveMountsFor(backend);
                      if (backendRef.current !== backend) return;
                      const picked = await resolveWritableRoot(contents, resolvedMounts);
                      if (backendRef.current !== backend) return;
                      if (picked === null) {
                        throw new Error('No writable folder is available for the sample notebook.');
                      }
                      target = picked;
                    }
                    const path = await copySample(contents, target, kernelspecs.specs);
                    // Not if the backend changed while the copy ran.
                    if (backendRef.current === backend) revealPath(path);
                  })
                }
              />
            )}
            {showInspector && (
              <aside
                className="inspector"
                aria-label={inspectorTab === 'agent' ? 'Agent' : 'Variables'}
              >
                <header className="inspector-header">
                  <div className="inspector-tabs" role="tablist" aria-label="Inspector">
                    <button
                      type="button"
                      role="tab"
                      className="inspector-tab"
                      aria-selected={inspectorTab === 'variables'}
                      onClick={() => setInspectorTab('variables')}
                    >
                      Variables
                    </button>
                    <button
                      type="button"
                      role="tab"
                      className="inspector-tab"
                      aria-selected={inspectorTab === 'agent'}
                      onClick={() => setInspectorTab('agent')}
                    >
                      Agent
                    </button>
                  </div>
                  <button
                    type="button"
                    className="icon-button"
                    title={inspectorTab === 'agent' ? 'Close Agent' : 'Close Variables'}
                    aria-label={inspectorTab === 'agent' ? 'Close Agent' : 'Close Variables'}
                    onClick={() => setInspectorOpen(false)}
                  >
                    ×
                  </button>
                </header>
                {inspectorTab === 'variables' ? (
                  <VariablesPanel
                    embedded
                    kernel={shown?.kernel}
                    status={shown?.status}
                    onClose={() => setInspectorOpen(false)}
                    onExpandVariable={(node, caps) => openExpandedVariable(node, node.path, caps)}
                  />
                ) : !agentSettings.enabled ? (
                  <div className="inspector-body agent-disabled">
                    <p className="agent-disabled-title">Built-in Agent is off</p>
                    <p className="agent-disabled-copy">
                      Enable the optional built-in agent in Settings to read cells, propose notebook
                      edits, inspect workspace files, and run approved code or shell commands.
                    </p>
                    <button type="button" className="push-button primary" onClick={openSettings}>
                      Turn On in Settings…
                    </button>
                  </div>
                ) : (
                  <Suspense fallback={<p className="inspector-empty">Loading Agent…</p>}>
                    <LazyAgentPanel
                      snapshot={agentSnapshot}
                      cellCount={shown?.cellCount}
                      onSend={handleAgentSend}
                      onStop={handleAgentStop}
                      onApprove={handleAgentApprove}
                      onResolveEdit={handleAgentResolveEdit}
                      onSetApprovalMode={handleAgentSetApprovalMode}
                      onJumpToCell={index => {
                        if (!shown || shown.cellCount === 0) return;
                        shown.goToCell(Math.max(0, Math.min(index, shown.cellCount - 1)));
                      }}
                      onReset={handleAgentReset}
                      onOpenSettings={openSettings}
                    />
                  </Suspense>
                )}
              </aside>
            )}
            {reference && !native && (
              // The API Reference (#1178): one frame, over the notebook, which stays mounted.
              <ReferencePane
                target={reference}
                scheme={scheme}
                insertEnabled={canInsertExample}
                onInsert={insertExample}
                onClose={() => setReference(undefined)}
              />
            )}
            {
              // Where browser work is kept, before the first edit (#815): for
              // a notebook, once its pane's controller is in (a data file or
              // the console has none), and not in the Apple apps, which keep
              // notebooks on their server.
              !native &&
                backend?.config.kind === 'browser' &&
                openPath &&
                controller?.path === openPath && (
                  <StorageNotice key={openPath} onDownload={() => controller.download()} />
                )
            }
            {
              // Newer `ganymede` release reported by `GET /api/update` (#826):
              // web UI only, never in the Apple apps or connected-machine windows.
              serverUpdate && (
                <UpdateNotice
                  running={serverUpdate.running}
                  latest={serverUpdate.latest}
                  onDismiss={dismissServerUpdate}
                />
              )
            }
            {switchSaveErrors.map(({ id, message }) => (
              <div className="pane-notice" role="alert" key={id}>
                <span>{message}</span>
                <button
                  className="pane-notice-dismiss"
                  onClick={() => setSwitchSaveErrors(list => list.filter(e => e.id !== id))}
                >
                  Dismiss
                </button>
              </div>
            ))}
            {newError && (
              <div className="pane-notice" role="alert">
                <span>{newError}</span>
                <button className="pane-notice-dismiss" onClick={() => setNewError(undefined)}>
                  Dismiss
                </button>
              </div>
            )}
          </div>
        </main>
      </div>
      {sheetOpen && !probing && (
        <ConnectSheet
          initial={config}
          capabilities={
            backend?.config.kind === 'ganymede' &&
            config &&
            sameBackend(backend.config, config) &&
            !connecting &&
            !error
              ? capabilities
              : undefined
          }
          error={error}
          connecting={connecting}
          // Without a backend, Cancel goes back to the start screen. The
          // Apple apps never show it (they always have a config), so a
          // failed connection there keeps the sheet.
          canCancel={!!backend || !native}
          saving={savingForSwitch}
          unsaved={blockedSwitch?.controller.name}
          unsavedWhy={blockedSwitch?.why}
          onCancel={() => {
            switchTry.current++;
            setSavingForSwitch(false);
            setBlockedSwitch(undefined);
            setSheetOpen(false);
          }}
          onConnect={c => void connectFromSheet(c)}
          onDownloadCopy={() => blockedSwitch?.controller.download()}
          onSwitchAnyway={() => {
            if (!blockedSwitch) return;
            const { config: next, controller: c } = blockedSwitch;
            setBlockedSwitch(undefined);
            // Stops its saves, so the teardown lets the edits go. Any of
            // the pane's controllers will do: the pane rebuilds it on each
            // change of state, and they share what `discard` sets.
            c.discard();
            switchBackend(next);
          }}
        />
      )}
      {blockedClose && (
        <UnsavedSheet
          name={blockedClose.controller.name}
          why={blockedClose.why}
          onKeepEditing={() => {
            closeTry.current++;
            setBlockedClose(undefined);
          }}
          onDownloadCopy={() => blockedClose.controller.download()}
          onSwitchAnyway={() => {
            const { controller: c, proceed } = blockedClose;
            closeTry.current++;
            setBlockedClose(undefined);
            const undo = c.discard();
            void Promise.resolve(proceed()).then(ok => {
              if (ok === false) undo();
              else afterPick();
            });
          }}
        />
      )}
      {paletteOpen && (
        <CommandPalette
          entries={paletteEntries(paletteContext())}
          startWith={paletteStart}
          onRun={(entry, arg) => {
            // The command runs before the next render: the palette is no longer in its way.
            paletteOpenRef.current = false;
            setPaletteOpen(false);
            setPaletteStart(undefined);
            runEntry.current(entry, arg);
          }}
          onClose={() => {
            setPaletteOpen(false);
            setPaletteStart(undefined);
          }}
        />
      )}
      {shortcutsOpen && <ShortcutsSheet onClose={closeShortcuts} />}
      {overlayOpen && <ShortcutsOverlay onClose={closeOverlay} onCustomize={openShortcuts} />}
      {settingsOpen && <SettingsSheet onClose={closeSettings} />}
      {accessFor && backend && (
        <HostAccessSheet
          key="access"
          name={accessFor.name}
          wants={accessFor.wants}
          load={() => loadHostGrants(backend, accessFor.path)}
          save={grant => saveHostGrant(backend, accessFor.path, grant)}
          onClose={closeAccess}
        />
      )}
      {publishFor && (
        <PublishSheet
          key="publish"
          name={publishFor.name}
          publish={async opts => {
            // The notebook it was opened for, not one opened since.
            const c = controllerRef.current;
            if (c?.path !== publishFor.path) {
              throw new Error(`${publishFor.name} isn’t open any more.`);
            }
            await c.publish(opts);
          }}
          onClose={closePublish}
        />
      )}
      {runFor && backend && (
        <RunSheet
          name={runFor.name}
          initialParams={runFor.params}
          run={(params, opts) => {
            lastParams.current.set(runFor.path, JSON.stringify(params, null, 2));
            return runWithParams(
              backend.services.contents.serverSettings,
              runFor.path,
              params,
              opts,
            );
          }}
          onClose={closeRun}
        />
      )}
      {expandedVariable && (
        <VariableModal
          key={expandedVariable.seq}
          kernel={shownKernel}
          tableKernel={modalTableKernel}
          capabilities={expandedVariable.capabilities}
          variable={expandedVariable.variable}
          rootPath={expandedVariable.rootPath}
          trusted={shown?.trusted ?? false}
          onClose={closeExpandedVariable}
        />
      )}
    </>
  );
}
