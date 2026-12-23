import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { SessionContext } from '@jupyterlab/apputils';
import type * as nbformat from '@jupyterlab/nbformat';
import { type Notebook, NotebookActions, NotebookModel } from '@jupyterlab/notebook';
import type { ISharedNotebook, NotebookChange, YNotebook } from '@jupyter/ydoc';
import type { Contents, Kernel, KernelSpec } from '@jupyterlab/services';
import type { IDisposable } from '@lumino/disposable';
import type { CommandRegistry } from '@lumino/commands';
import { Widget } from '@lumino/widgets';
import type {
  AgentLanguageService,
  CellRunResult,
  EditDecision,
  PendingEdit,
  RunCellsResult,
} from '@ganymede-ui/agent/types';
import { type Backend, trustNotebook } from '../lib/backends';
import {
  type GanymedeNotebook,
  attachEditing,
  createCommands,
  createNotebook,
  createRendermime,
} from '../lib/jupyterlab';
import { attachCellControls, selectOnly } from '../lib/cell-controls';
import { attachCellGutter, type CellGutter } from '../lib/cell-gutter';
import { attachCellProposals, type CellProposals } from '../lib/cell-proposals';
import { attachCodeCollapse } from '../lib/code-collapse';
import { type ExpandOutputRequest, attachOutputLabels } from '../lib/output-labels';
import { attachSourceExpand } from '../lib/source-expand';
import { createAgentLanguageService } from '../lib/agent-language';
import { E2E_HOOKS, exposeForE2E } from '../lib/e2e-hooks';
import { LANGUAGES } from '../lib/kernel-comm';
import { attachTypeErrors, type TypeErrorsHandle } from '../lib/type-errors';
import { appFollowsKeyboard } from '../lib/on-screen-keyboard';
import { attachLanguageFeatures, type LanguageFeatures } from '../lib/language-editor';
import { installTableOutput } from '../lib/table-output';
import { CellMenu } from './CellMenu';
import {
  chartTargetFromOutput,
  type ExpandedTarget,
  tableTargetFromOutput,
} from '../lib/expanded-view';
import { ExpandedView } from './ExpandedView';
import { KeyboardBar } from './KeyboardBar';
import { JournalView } from './JournalView';
import { recentsKey } from '../lib/recents';
import {
  SLIVER_PX,
  chooseView,
  chosenView,
  displayTitle,
  firstVisibleJournalCell,
  isJournalNotebook,
  journalHeader,
  notebookLanguage,
  trustedCellIds,
} from '../lib/journal';
import type { Cell, ICellModel, ICodeCellModel } from '@jupyterlab/cells';
import { downloadFile } from '../lib/download';
import { PUBLISH_TIMEOUT_MS, type PublishOptions, fetchPublished, pageName } from '../lib/publish';
import { type ExportFormat, fetchExport } from '../lib/export';
import {
  AUTOSAVE_INTERVAL_MS,
  DISK_CHECK_INTERVAL_MS,
  NotebookSaver,
  SaveConflict,
  type Saver,
} from '../lib/saver';
import {
  createReadOnlyGuard,
  isEditKey,
  isRoomLive,
  watchRoomConnection,
} from '../lib/room-offline';
import { useServerStopped } from '../lib/room-stopped';
import {
  READONLY_BANNER,
  roomStateReadOnly,
  watchWritable,
  type WritableWatcher,
} from '../lib/room-readonly';
import {
  isRoomUnsupported,
  NotebookRoom,
  RoomSaver,
  trustFromFile,
  watchRemoteOutputs,
} from '../lib/room';
import type { ServerCapabilities } from '../lib/server-capabilities';
import {
  type Problem,
  changedOnDisk,
  connectionLost,
  failed,
  isStaleBundle,
  isUnreachable,
  kernelDead,
  kernelLost,
  messageOf,
  missingKernel,
  openFailure,
  roomClosed,
  saveFailed,
  stateReset,
  unreachable,
} from '../lib/problems';
import {
  interruptResetState,
  lostKernelState,
  unisolatedInterruptRestart,
} from '../lib/state-reset';
import { type RunStatus, attachRunStatus } from '../lib/run-status';
import { ProblemNotice } from './ProblemNotice';
import { TopBanners } from './TopBanners';
import { RecoveryBanner } from './RecoveryBanner';
import { RecoverySheet } from './RecoverySheet';
import {
  LOCAL_RECOVERY_DEBOUNCE_MS,
  LOCAL_RECOVERY_OFFLINE_DEBOUNCE_MS,
  type LocalRecoveryReason,
  type LocalRecoverySnapshot,
  describeRecoveryBanner,
  getLocalRecoveryStore,
  hasLocalRecoveryChanges,
} from '../lib/local-recovery';
import {
  type RecoveryCopyMeta,
  type RoomSaveState,
  describeSaveAttention,
  fetchRecoveryCopyOrRefresh,
  getRecoveryCopy,
  listRecoveryCopies,
  readRoomSaveState,
  watchRoomSaveState,
} from '../lib/room-recovery';
import type { KernelPlaces } from '../lib/kernel-place';
import { useSignals } from '../lib/useSignal';
import { hasUntrustedOutputs } from '../lib/trust';
import { hostWants } from '../lib/host-grants';
import { rejoinLines } from '../lib/rejoin-lines';
import { seedLanguage } from '../lib/language';
import { handOff, handedOff, notFound, renameFile, renamedPath, shownHandoff } from '../lib/rename';
import type { NotebookWidgets } from '../lib/widgets';
import { type OutlineItem, outlineOf } from '../lib/outline';
import { type NotebookFind, findInNotebook } from '../lib/notebook-find';
import {
  attachDevice,
  type DeviceDialogState,
  type DevicePromptState,
  muteAction,
  promptClick,
  promptDialog,
} from '../lib/device-remote';
import { deviceHost } from '../lib/device-mute';
import { attachSqlFiles } from '../lib/sql-files';
import { canAnswer } from '@tlockney/ganymede-device/frontend';
import { declareDevice } from '../lib/kernel-relay';
import { guardReload, reloadPage } from '../lib/reload';
import { DeviceDialog } from './DeviceDialog';
import { DevicePrompt } from './DevicePrompt';
import { kernelVersionLine } from '../lib/kernel-version';
import { type LastReading, diedOutOfMemory, useLastKernelReading } from '../lib/kernel-usage';
import { initialParams } from '../lib/run';
import { quietKernelErrors } from '../lib/session-errors';

export type CellType = nbformat.CellType;

/** `none`: no kernel yet; one starts on the first run. */
export type KernelState = Kernel.Status | 'connecting' | 'none';

/** What the toolbar needs from the open notebook. */
export type NotebookController = {
  path: string;
  name: string;
  /**
   * The notebook's display title when it has one (#867, #892): its
   * `metadata.title`, else its first `#` heading's text, the name the
   * app's tabs and windows call it where the file's name isn't the title.
   */
  title?: string;
  /**
   * The notebook's own language, from its metadata (#867): what the app's
   * Mac chip calls it where no kernelspec gives one.
   */
  language?: string;
  status: KernelState;
  /** The running kernel, or the one the first run will start. */
  kernelName?: string;
  /**
   * The kernel the file asks for when it isn't installed here (its display
   * name): running needs another one picked first.
   */
  missingKernel?: string;
  /**
   * The running kernel's implementation and version from its
   * `kernel_info_reply`, as "cdp-kernel 0.14.0 · node 24.11.0" (#693);
   * undefined with no kernel running or before it has replied.
   */
  kernelVersionLine?: string;
  dirty: boolean;
  /**
   * The file changed on disk since it was opened or last saved here, so
   * no save writes until {@link reload} or {@link unlock} (#367).
   */
  locked: boolean;
  /** Room save failed or a server recovery copy needs review (#831). */
  saveAttention?: boolean;
  /** Reason the save needs attention (`save_error` or copy reason), when known. */
  saveAttentionDetail?: string;
  /** A save write is currently in flight (#808). */
  saving?: boolean;
  /** Offline/disconnected with unsaved or local-recovery edits not yet synced (#808). */
  offlineEdits?: boolean;
  /**
   * What the open room says of its machine's server, for the native
   * sidebar's caption (#1464): `true` while the room is down and the
   * server looks stopped, as the page's banner says (#1383); `false` only
   * while a room is open and live; `undefined` otherwise (no notebook or
   * room, the room down but not yet stopped, a room closed for good), so
   * closing, reloading or switching rooms never reads as "back". The
   * journal view shares the notebook's room, so this covers it too.
   */
  serverStopped?: boolean;
  /** A save attempt timed out or dropped before confirmation, until a later save succeeds (#808). */
  saveUnconfirmed?: boolean;
  /** Open the recovery copies review sheet when server recovery copies exist (#831). */
  reviewRecovery?: () => void;
  /**
   * The notebook is read-only because another Ganymede server on this machine
   * owns it (#839): editing and running are off until the other server lets go.
   */
  readOnly: boolean;
  /**
   * Load the file again from the server, keeping the kernel. Asks first
   * when there are unsaved edits, which it drops; false when the user
   * said no.
   */
  reload(): boolean;
  /**
   * Let saves write over the version on disk that locked it. A newer
   * change locks it again.
   */
  unlock(): Promise<void>;
  /** False while code cells show outputs from a file nobody trusted. */
  trusted: boolean;
  /** Saves the notebook; false when it wasn't (the pane says why, or it is locked). */
  save(): Promise<boolean>;
  /** Download the notebook as it is now, unsaved edits included, as .ipynb. */
  download(): void;
  /**
   * Export the notebook as Markdown or a script (#582), from the server:
   * saves unsaved edits first. Failures show in the pane.
   */
  exportAs(format: ExportFormat): Promise<void>;
  /**
   * Publish the notebook as one web page (#563): saves unsaved edits
   * first, since the server makes the page from the file, then downloads
   * `<name>.html`. Rejects with what went wrong.
   */
  publish(opts: PublishOptions): Promise<void>;
  /**
   * The notebook's published page's HTML, from the server, without
   * downloading it (#1150): what `notebook_publish` writes beside the
   * notebook. Saves unsaved edits first. Rejects with what went wrong.
   */
  publishedPage(opts: PublishOptions): Promise<string>;
  /** Trust the notebook: render its outputs in full, and sign it on the server. */
  trust(): Promise<void>;
  /** The parameters the notebook last ran with, as the Run with Parameters sheet starts. */
  recordedParams(): string;
  /** What the notebook asks of the host API (`metadata.ganymede.host.wants`). */
  hostWants(): string[];
  run(): Promise<void>;
  runAll(): Promise<void>;
  /**
   * Run specific cells in order through JupyterLab's NotebookActions so their
   * outputs and execution counts update in place (#1121).
   */
  runCells?(indices: number[], signal?: AbortSignal): Promise<RunCellsResult>;
  /**
   * Restart the kernel, then run every cell in order through the notebook,
   * as Restart Kernel and Run All does (#1150). Rejects when the restart
   * fails; the cells don't run then.
   */
  restartAndRunCells?(signal?: AbortSignal): Promise<RunCellsResult>;
  /** Clear every cell's outputs and execution counts: an edit, saved as one. */
  clearOutputs(): void;
  /**
   * Insert a cell below the active one. With `source`, the new cell is a code
   * cell holding it, the notebook is in command mode on it, and it isn't run;
   * false in a journal, while away, or when the notebook can't take it (#1186).
   */
  insert(type: 'code' | 'markdown', source?: string): boolean;
  /**
   * Waits until the notebook can take an edit (#1211): true at once when its
   * room is live, else once it is (a woken page's room may still be syncing,
   * or reconnecting), false after `timeoutMs`. False at once in the journal
   * or read-only (#839), which waiting doesn't change.
   */
  untilEditable(timeoutMs?: number): Promise<boolean>;
  /** The active cell's type. */
  cellType: CellType;
  /**
   * A cell's editor has the focus in edit mode, with the page not pinch
   * zoomed, so the key row can show (`PageState.editingCell`).
   */
  editingCell?: boolean;
  /**
   * The 0-based active cell index in Notebook view, or the current reading cell
   * index in Journal view (#913); null when the notebook has no cells.
   */
  activeCell: number | null;
  /** Total cell count in the notebook (#913). */
  cellCount: number;
  /** Count of code cells with a non-null execution count (#913). */
  ranCellCount: number;
  /** Change the selected cells (or the active one) to `type`. */
  changeCellType(type: CellType): void;
  interrupt(): Promise<void>;
  restart(): Promise<void>;
  /**
   * Restart the kernel, then run every cell (#801). A restart that fails
   * is reported and the cells don't run.
   */
  restartAndRunAll(): Promise<void>;
  changeKernel(name: string): Promise<void>;
  /**
   * Runs one of the notebook's commands by its id in the shortcuts table
   * (`move-up`, `to-markdown`, …); false when there is no such command.
   */
  command(id: string): boolean;
  /**
   * Rename the file to what the user typed (`.ipynb` added), in the same
   * folder; false when it wasn't (the pane says why). With `throws`, a
   * failure also rejects with why, for a caller that shows it too (the
   * sidebar, which can cover the pane).
   */
  rename(input: string, options?: { throws?: boolean }): Promise<boolean>;
  /**
   * Stop saving: the file is being deleted from under the notebook (the
   * sidebar), and a save would write it back. The function it returns
   * undoes that, for when the delete failed.
   */
  discard(): () => void;
  /**
   * Move the file to `next` with `move` (its folder's rename in the
   * sidebar). Saves wait for it and then go to `next`, edits made since
   * are saved there, and the session moves so the kernel follows when
   * the file reopens. Rejects, with nothing moved, when `move` does.
   */
  moved(next: string, move: () => Promise<unknown>): Promise<void>;
  /** The running kernel's connection, for the Variables view (#242); none before the first run. */
  kernel?: Kernel.IKernelConnection;
  /** The open notebook's shared Yjs model, for built-in agent tools (#123). */
  sharedModel?: ISharedNotebook;
  /**
   * The kernel's language service for the built-in agent's code tools
   * (#1151): type checks and go-to-definition, or undefined when the open
   * notebook's kernel isn't one the app serves those for.
   */
  languageService?(): AgentLanguageService | undefined;
  /** The Markdown cells' headings, in order (#212). */
  outline: OutlineItem[];
  /**
   * What the Mac app's Find field found in the cells (#879), or null while
   * its field is empty: the page searches, 300 ms after a change.
   */
  notebookFind: NotebookFind | null;
  /**
   * The journal's eyebrow over the title, for a journal notebook (#852):
   * its language, and when agent cells exist, the day it was started and who
   * kept it. Undefined for a basic notebook without journal metadata or agent
   * cells, which needs none.
   */
  eyebrow?: string;
  /**
   * Whether the notebook is a journal (`metadata.ganymede.journal === true`
   * or any cell carries `metadata.ganymede.agent`): controls whether the
   * toolbar shows the `Notebook | Journal` switch in Notebook view.
   */
  isJournal: boolean;
  /**
   * Whether the journal view shows instead of the notebook (#184): on at
   * open when the notebook is a journal.
   */
  journal: boolean;
  /** Switch between the journal view and the notebook, in the same room. */
  toggleJournal(): void;
  /**
   * Selects the cell at `index` and scrolls it to the top; false when there
   * is none. JupyterLab leaves a quarter of the view above the cell; `flush`
   * leaves none, as the journal had it (#841).
   */
  goToCell(index: number, flush?: boolean): boolean;
  /**
   * Jump to the definition of the name at the active cell's cursor (#676);
   * false when the kernel has no language service or there is none to go to.
   */
  goToDefinition(): Promise<boolean>;
  /**
   * Rename the name at the active cell's cursor across the cells (#676),
   * asking for the new name unless `newName` is given; false when nothing
   * changed.
   */
  renameSymbol(newName?: string): Promise<boolean>;
};

type Props = {
  backend: Backend;
  path: string;
  /** Detected server capabilities (#706). */
  capabilities?: ServerCapabilities;
  /** Where the server runs kernels, when that is a remote (#832). */
  places?: KernelPlaces;
  /**
   * The Apple apps draw the sidebar and toolbar themselves (`chrome=native`,
   * #205): the page has no header, so it shows the journal's eyebrow above
   * the first cell instead (#867).
   */
  native?: boolean;
  /** The Mac app's Find field's query (#879); empty while its field is. */
  findQuery?: string;
  /** Pending built-in agent cell edit proposals rendered inline on cells (#123, #249). */
  pendingEdits?: readonly PendingEdit[];
  /** Accept or reject a pending agent cell edit proposal. */
  onResolveEdit?(id: string, decision: EditDecision): void;
  onController(c: NotebookController | undefined): void;
  /** Whether the notebook failed to open (#891), so Find stops waiting for it. */
  onLoadError?(failed: boolean): void;
  /** The file at `from` was renamed to `to`: open it there, if it is still the one open. */
  onRenamed?(from: string, to: string): void;
};

const basename = (p: string) => p.split('/').pop() ?? p;

/** The node each notebook widget is attached to; see the attach effect. */
const holders = new WeakMap<Notebook, HTMLDivElement>();
function holderOf(notebook: Notebook): HTMLDivElement {
  let holder = holders.get(notebook);
  if (!holder) {
    holder = document.createElement('div');
    // `jp-MainAreaWidget` as in JupyterLab, where the notebook sits in one:
    // the completer sizes its popup to the main-area widget's child, and
    // without one it fits the popup inside the cell's editor.
    holder.className = 'notebook-holder jp-MainAreaWidget';
    holders.set(notebook, holder);
  }
  return holder;
}

/** A hidden place in the document for notebooks on their way out. */
function parking(): HTMLElement {
  let node = document.getElementById('notebook-parking');
  if (!node) {
    node = document.createElement('div');
    node.id = 'notebook-parking';
    node.hidden = true;
    document.body.append(node);
  }
  return node;
}

/** Everything one open notebook holds, built once per file. */
type Open = {
  notebook: GanymedeNotebook;
  model: NotebookModel;
  session: SessionContext;
  widgets: NotebookWidgets;
  saver: Saver;
  /** The notebook's document room, when it lives in one (#183). */
  room?: NotebookRoom;
  /** Opened via the contents API because the server has no document rooms (#706). */
  nonLive: boolean;
  /**
   * Before a run of the selected cells (or `all`): starts the kernel when
   * none is running and they include a code cell. False when there is none
   * to start.
   */
  ensureKernel(all?: boolean): Promise<boolean>;
  /**
   * Run the active cell, starting a kernel when there is none, and report a
   * failure with a way to try again (#852): the cell menu's Run.
   */
  runActive(retry?: () => void): Promise<void>;
  /** The notebook's commands, which its keys run. */
  commands: CommandRegistry;
  /** Go to definition and rename, through the kernel's language service (#676). */
  language: LanguageFeatures;
  /** The kernel's diagnostics comm, for type errors and the agent's check (#669, #1151). */
  typeErrors: TypeErrorsHandle;
  /** Which cells run and wait, shown on them. */
  runStatus: RunStatus;
  /** Each code cell's left-margin Run button, refreshed when read-only changes. */
  cellGutter: CellGutter;
  /** Inline Accept / Reject banners for pending built-in agent cell proposals (#123, #249). */
  cellProposals: CellProposals;
  /** Whether the notebook opened read-only (`writable: false` or room state). */
  initialReadOnly: boolean;
  /** Settles once the session has rejoined the file's kernel, if any. */
  joining: Promise<unknown>;
  /**
   * `p`, a kernel start or change on `session`, kept until it settles: the
   * session is disposed only after every such call has (#461).
   */
  track<T>(p: Promise<T>): Promise<T>;
  /** The tracked calls still under way. */
  busy: Set<Promise<unknown>>;
  /** Remote `device` comm answerer: disposed immediately on switch/unmount so open dialogs close. */
  device: IDisposable;
  disposables: IDisposable[];
};

/**
 * The cell to carry into the journal: the active one when it shows, else the
 * first whose bottom is below the top of the notebook's scroll area.
 */
function visibleNotebookCell(notebook: Notebook): number | undefined {
  const outer = notebook.node.querySelector('.jp-WindowedPanel-outer') ?? notebook.node;
  const view = outer.getBoundingClientRect();
  const shown = (i: number) => {
    const w = notebook.widgets[i];
    if (!w?.node.isConnected) return false;
    const r = w.node.getBoundingClientRect();
    return r.height > 0 && r.bottom > view.top + SLIVER_PX && r.top < view.bottom - SLIVER_PX;
  };
  const active = notebook.activeCellIndex;
  if (active >= 0 && shown(active)) return active;
  for (let i = 0; i < notebook.widgets.length; i++) if (shown(i)) return i;
  return active >= 0 ? active : undefined;
}

function activeType(notebook: Notebook): CellType | undefined {
  const cells = notebook.model?.cells;
  const i = notebook.activeCellIndex;
  return cells && i >= 0 && i < cells.length ? cells.get(i).type : undefined;
}

/** A notice: what went wrong, and what Retry runs again, if it is offered. */
type Notice = { problem: Problem; retry?: () => void };

/**
 * Whether each dead kernel ran out of memory, decided when it is first
 * seen dead: polling stops then, so a later run would find the reading
 * stale and word the notice differently (#241).
 */
const outOfMemory = new WeakMap<Kernel.IKernelConnection, boolean>();
/** Kernels whose `status: dead` carried `reason: "lost"` (#469). */
const endedLost = new WeakSet<Kernel.IKernelConnection>();

/** Why a run failed: the kernel died under it, or something else. */
function runFailed(
  session: SessionContext,
  kernelspecs: KernelSpec.IManager,
  memory: { readonly current: LastReading | undefined },
  e: unknown,
  what = 'run',
  retry = false,
): Problem {
  const kernel = session.session?.kernel;
  if (kernel?.status === 'dead') {
    const spec = kernelspecs.specs?.kernelspecs[kernel.name];
    let oom = outOfMemory.get(kernel);
    if (oom === undefined) {
      oom = diedOutOfMemory(memory.current, kernel.id);
      outOfMemory.set(kernel, oom);
    }
    return kernelDead(spec?.display_name ?? kernel.name, oom, endedLost.has(kernel));
  }
  return failed(what, e, { retry });
}

/** How long after a room's last save in a burst to read which cells the server trusts. */
const TRUST_CHECK_DELAY_MS = 2_000;
/** How long `untilEditable` waits for a room to be live (#1211). */
export const EDITABLE_WAIT_MS = 10_000;

/**
 * The kernel a first run starts for a file naming `wanted`: that one if it
 * is installed, else the default; or, for one that isn't installed, its
 * name, which is not swapped for another.
 */
function intendedKernel(
  specs: KernelSpec.ISpecModels | null | undefined,
  wanted: nbformat.IKernelspecMetadata | undefined,
): { name?: string; missing?: string } {
  const installed = !!wanted?.name && !!specs?.kernelspecs[wanted.name];
  return wanted?.name && !installed
    ? { missing: wanted.display_name || wanted.name }
    : { name: installed ? wanted.name : (specs?.default ?? undefined) };
}

/**
 * The kernel's status, or `busy` when it reports `idle` or nothing yet while
 * a run this page started hasn't finished (#655). A kernel's status is the
 * last `status` message on its iopub. The server's own probes of a kernel
 * while it starts (`kernel_info_request` on shell and control, each answered
 * with busy and idle) are among them, and one answered mid-run can leave
 * `idle` under a running cell, so Interrupt stayed disabled for a first run.
 * Any other status (`restarting`, `starting`, `dead`...) is kept. Cells that
 * other clients marked running don't count (`RunStatus.busy`).
 */
function busyWhileRunning(status: Kernel.Status, running: boolean): Kernel.Status {
  return running && (status === 'idle' || status === 'unknown') ? 'busy' : status;
}

/** The file changed on disk: saving is locked, and the pane says so. */
class FileLocked extends Error {}

/**
 * One notebook file: loads it through the contents API, joins or starts its
 * session, and shows JupyterLab's `Notebook` widget for it. The file is
 * loaded and saved here (nbformat in, nbformat out) rather than by a
 * JupyterLab document context, so the same code saves to a Ganymede server
 * or to the browser's own storage.
 */
export function NotebookPane({
  backend,
  path,
  capabilities,
  places,
  native,
  findQuery,
  pendingEdits,
  onResolveEdit,
  onController,
  onLoadError,
  onRenamed,
}: Props) {
  // A page for a connected machine (#701).
  const onMachine = backend.config.kind === 'ganymede' && !!backend.config.machine;
  // Refs, not effect dependencies: a parent that passes a new function
  // each render would otherwise re-trigger effects or loop.
  const onLoadErrorRef = useRef(onLoadError);
  onLoadErrorRef.current = onLoadError;
  const onRenamedRef = useRef(onRenamed);
  onRenamedRef.current = onRenamed;
  const onResolveEditRef = useRef(onResolveEdit);
  onResolveEditRef.current = onResolveEdit;
  const { services } = backend;
  /** Whether notebooks may live in the server's rooms (#183). */
  const rooms = backend.config.kind === 'ganymede';
  // In `kernels: 'page'` mode, `services.serverSettings` points to the in-page
  // JupyterLite server while `services.contents.serverSettings` points to the
  // real HTTP server (matching `trustNotebook` and `fetchExport`).
  const roomServerSettings = services.contents?.serverSettings ?? services.serverSettings;
  // The problem notice's kernel list follows installs and removals (#350).
  useSignals(services.kernelspecs.specsChanged);
  const host = useRef<HTMLDivElement>(null);
  const [open, setOpen] = useState<Open>();
  const openRef = useRef<Open>(undefined);
  openRef.current = open;
  /** Why the file couldn't be opened. */
  const [error, setError] = useState<unknown>();
  useEffect(() => {
    onLoadErrorRef.current?.(!!error);
  }, [error]);
  /** Bumped by Retry after the file couldn't be opened, to load it again. */
  const [attempt, setAttempt] = useState(0);
  const [status, setStatus] = useState<KernelState>('connecting');
  const [kernelName, setKernelName] = useState<string>();
  const [kernelId, setKernelId] = useState<string>();
  /** The running kernel's implementation and version (#693), once it has replied. */
  const [kernelVersion, setKernelVersion] = useState<string>();
  // The kernel's memory while the notebook is shown, so a death can say
  // it ran out (#241): not from a backend whose kernels run in the page, or
  // a server confirmed to lack jupyter-resource-usage (#706).
  const memory = useLastKernelReading(
    backend.config.kind === 'ganymede' &&
      backend.config.kernels !== 'page' &&
      capabilities?.resourceUsage !== false
      ? services.serverSettings
      : undefined,
    kernelId,
    status !== 'dead',
  );
  /** The kernel the first run starts, or the uninstalled one the file names. */
  const [intended, setIntendedState] = useState<{ name?: string; missing?: string }>({});
  const intendedRef = useRef(intended);
  const setIntended = useCallback((next: { name?: string; missing?: string }) => {
    intendedRef.current = next;
    setIntendedState(next);
  }, []);
  const [dirty, setDirty] = useState(false);
  const [trusted, setTrusted] = useState(true);
  const [cellType, setCellType] = useState<CellType>('code');
  const [activeCell, setActiveCell] = useState<number | null>(null);
  const [journalCell, setJournalCell] = useState<number | null>(null);
  const [cellCount, setCellCount] = useState(0);
  const [ranCellCount, setRanCellCount] = useState(0);
  const [outline, setOutline] = useState<OutlineItem[]>([]);
  /** What the Mac app's Find field found in the cells (#879), or null. */
  const [notebookFind, setNotebookFind] = useState<NotebookFind | null>(null);
  /**
   * The journal's eyebrow above the title (#852), for a notebook an agent
   * keeps: its language and the day it was started. Empty otherwise.
   */
  const [eyebrow, setEyebrow] = useState('');
  /**
   * The notebook's `metadata.title` (#867), so a live room's change to it
   * reaches the app's window title; undefined for a notebook without one.
   */
  const [title, setTitle] = useState<string>();
  /**
   * The notebook's own language, from its metadata (#867): what the app's
   * Mac chip calls it while no running kernel's kernelspec names one.
   */
  const [language, setLanguage] = useState<string>();
  /** Whether a cell's editor has the focus in edit mode, as the key row sees it. */
  const [editingCell, setEditingCell] = useState(false);
  /** Whether the notebook is a journal (`metadata.ganymede.journal` or agent cells). */
  const [isJournal, setIsJournal] = useState(false);
  /** Whether the journal view is showing (#184); decided when the file opens. */
  const [journal, setJournal] = useState(false);
  const journalRef = useRef(false);
  journalRef.current = journal;
  /** The notebook's cell the journal opens at, when the person switched from the notebook. */
  const startAtRef = useRef<number>(undefined);
  /** The journal's cell the notebook scrolls to when the person switched back. */
  const returnToRef = useRef<number>(undefined);
  // Leaving the notebook for the journal: no focus stays in the hidden
  // cells, where a command-mode key (a, b, dd) would edit them.
  useEffect(() => {
    const active = document.activeElement;
    if (journal && active instanceof HTMLElement && host.current?.contains(active)) active.blur();
  }, [journal]);
  /** Why the last notebook action failed, and what to do next, until dismissed. */
  const [notice, setNoticeState] = useState<Notice>();
  /** A server kernel's `device` call waiting on a click, in a browser. */
  const [devicePrompt, setDevicePrompt] = useState<DevicePromptState>();
  /** A server kernel's `device.ui.*` modal dialog, in a browser (#568). */
  const [deviceDialog, setDeviceDialog] = useState<DeviceDialogState>();
  const setNotice = (problem: Problem | undefined, retry?: () => void) =>
    setNoticeState(problem && { problem, retry });
  /**
   * Set, to its notice, once the file changed on disk: no save writes
   * until a reload or Unlock clears it (#367).
   */
  const locked = useRef<Problem>(undefined);
  const [isLocked, setLocked] = useState(false);
  /** The file's time on disk when it locked, if known: what Unlock accepts. */
  const lockedAt = useRef<string>(undefined);
  /** Set by Reload: the teardown drops the edits instead of saving them. */
  const reloading = useRef(false);
  /**
   * Clear the notice if it is of one of these kinds. The lock outlasts
   * the notices shown over it, so its notice comes back when they clear.
   */
  const clearNotice = (...kinds: Problem['kind'][]) =>
    setNoticeState(n =>
      n && kinds.includes(n.problem.kind)
        ? locked.current && n.problem.kind !== 'save-conflict'
          ? { problem: locked.current }
          : undefined
        : n,
    );
  /**
   * Lock saving: the file changed on disk (#367). The notice offers Reload
   * and Unlock.
   */
  const lock = useCallback((o: Open, at?: string) => {
    if (locked.current) return;
    lockedAt.current = at;
    const problem = changedOnDisk(basename(o.saver.path), o.model.dirty);
    locked.current = problem;
    setLocked(true);
    setNoticeState({ problem });
  }, []);
  /** The latest controller, for the notice's buttons. */
  const controllerRef = useRef<NotebookController>(undefined);
  /** Restart the kernel, then run every cell: the state-reset notice's button (#796). */
  const restartRunAll = useRef<() => Promise<void>>(undefined);
  /** Whether the session has rejoined the file's running kernel, if any. */
  const [joined, setJoined] = useState(false);
  /** Set once the file is deleted from under the notebook: no save may put it back. */
  const gone = useRef(false);
  const [roomClosedState, setRoomClosedState] = useState(false);
  const [saveState, setSaveState] = useState<RoomSaveState>({});
  const [recoveryCopies, setRecoveryCopies] = useState<RecoveryCopyMeta[]>();
  const [recoverySupported, setRecoverySupported] = useState(true);
  const recoverySupportedRef = useRef(true);
  const [recoveryOpen, setRecoveryOpen] = useState(false);
  const [recoverySaving, setRecoverySaving] = useState(false);
  const [goneRecoveryIds, setGoneRecoveryIds] = useState<string[]>([]);
  const verifiedStaleIds = useRef(new Set<string>());
  const lastRecoverySyncRef = useRef<{ open: Open; summaryId?: string }>(undefined);
  /** Backend/machine scope used to key IndexedDB local recovery snapshots (#808). */
  const recoveryScope = recentsKey(backend.config);
  const [localCopy, setLocalCopy] = useState<LocalRecoverySnapshot>();
  const localCopyRef = useRef<LocalRecoverySnapshot>(undefined);
  localCopyRef.current = localCopy;
  const [serverRecoveryChecked, setServerRecoveryChecked] = useState(false);
  const [localDedupCheckedKey, setLocalDedupCheckedKey] = useState<string>();
  const [localDiscarding, setLocalDiscarding] = useState(false);
  const localSnapshotApiRef = useRef<{
    captureNow(reason: LocalRecoveryReason, detail?: string): void;
    clearNow(): void;
  }>(undefined);
  /** A rename in progress: the pane's teardown waits for it to move the session. */
  const renaming = useRef<{ done: Promise<void>; to: string }>(undefined);
  /** Why the edits typed during a rename weren't saved: shown when the file reopens. */
  const unsaved = useRef<string>(undefined);
  /** The cell menu (#200), open under a cell's "…" button. */
  const [menu, setMenu] = useState<{ cell: Cell; anchor: HTMLElement }>();
  /** Read-only because another Ganymede server owns the notebook (#839). */
  const [readOnly, setReadOnly] = useState(false);
  const readOnlyRef = useRef(false);
  /** A connected machine stopped answering (#701). */
  const [roomOffline, setRoomOffline] = useState(false);
  const roomOfflineRef = useRef(false);
  /** Browser network offline state for non-room server backends (#808). */
  const [browserOffline, setBrowserOffline] = useState(
    () => typeof navigator !== 'undefined' && navigator.onLine === false,
  );
  useEffect(() => {
    const onOffline = () => setBrowserOffline(true);
    const onOnline = () => setBrowserOffline(false);
    setBrowserOffline(typeof navigator !== 'undefined' && navigator.onLine === false);
    window.addEventListener('offline', onOffline);
    window.addEventListener('online', onOnline);
    return () => {
      window.removeEventListener('offline', onOffline);
      window.removeEventListener('online', onOnline);
    };
  }, []);
  /** A save write is currently in flight (#808). */
  const [saving, setSaving] = useState(false);
  /** A save timed out or dropped before confirmation, until a later save succeeds (#808). */
  const [saveUnconfirmed, setSaveUnconfirmed] = useState(false);
  const watcherRef = useRef<WritableWatcher>(undefined);
  type ExpandedEntry =
    | { cell: Cell; opener?: HTMLElement; target: ExpandedTarget & { kind: 'source' } }
    | {
        cell: Cell;
        outputIndex: number;
        opener?: HTMLElement;
        target: ExpandedTarget & { kind: 'table' | 'chart' };
      };
  /** Full-window view of a long code cell or table output (#822). */
  const [expanded, setExpanded] = useState<ExpandedEntry>();
  const openExpandedSourceRef = useRef<(cell: Cell, opener?: HTMLElement) => void>(() => {});
  const openExpandedOutputRef = useRef<(target: ExpandOutputRequest) => void>(() => {});

  /** Dismissed the quiet non-live editing note for this open notebook (#706). */
  const [nonLiveDismissed, setNonLiveDismissed] = useState(false);
  useEffect(() => {
    setNonLiveDismissed(false);
  }, [services, path]);

  // Load the file, build the notebook, and join its session.
  useEffect(() => {
    let cancelled = false;
    let current: Open | undefined;
    /** The room joined for this open, until `current` holds it. */
    let joinedRoom: NotebookRoom | undefined;
    let roomUnsupported = false;
    setJoined(false);
    setError(undefined);
    // A fresh copy of the file: nothing to lock against yet.
    locked.current = undefined;
    lockedAt.current = undefined;
    reloading.current = false;
    setLocked(false);
    setSaving(false);
    setSaveUnconfirmed(false);
    readOnlyRef.current = false;
    setReadOnly(false);
    setNoticeState(n => (n?.problem.kind === 'save-conflict' ? undefined : n));
    (async () => {
      // The last pane here (before a rename, say) may still be saving to
      // the file: load what it saved, and say if it couldn't.
      const handed = handedOff(recoveryScope, path);
      const lastSave = handed && (await handed);
      if (cancelled) return;
      if (lastSave) {
        setNotice({ kind: 'save-failed', message: lastSave, actions: [] });
        shownHandoff(handed);
      }
      // On a Ganymede server, the notebook lives in its document room
      // (#183): edits from a Claude session or another window show up live,
      // and the server saves the file. Elsewhere, or if the server has no
      // rooms, it loads and saves through the contents API.
      const roomSettings = rooms
        ? (services.contents?.serverSettings ?? services.serverSettings)
        : undefined;
      const [room, widgets] = await Promise.all([
        roomSettings
          ? NotebookRoom.join({
              settings: roomSettings,
              path,
              onClosed: why => {
                if (cancelled) return;
                if (why.kind === 'restarted') {
                  // The server's new room comes from the file: open it
                  // again, as Reload does, rejoining the kernel if it ran
                  // on. Snapshot unsaved edits locally first so the reopened
                  // notebook offers to recover them (#808).
                  if (joinedRoom?.notebook.getState('dirty') === true) {
                    void getLocalRecoveryStore().save({
                      scope: recoveryScope,
                      path: current?.saver.path ?? path,
                      content: joinedRoom.notebook.toJSON() as nbformat.INotebookContent,
                      reason: 'unsaved_edits',
                    });
                    setNotice(roomClosed(basename(path), why));
                  }
                  reloading.current = true;
                  setOpen(undefined);
                  setAttempt(a => a + 1);
                  return;
                }
                // Deleted or refused: nothing saves it any more.
                gone.current = true;
                setRoomClosedState(true);
                setNotice(roomClosed(basename(path), why));
              },
            }).catch((e: unknown) => {
              if (isRoomUnsupported(e)) {
                roomUnsupported = true;
                return undefined;
              }
              console.warn(`Couldn’t join the room for ${path}; using the contents API:`, e);
              return undefined;
            })
          : undefined,
        // ipywidgets live in their own chunk; load them alongside the file so
        // the comm target is there before the kernel can open a widget.
        import('../lib/widgets'),
        services.kernelspecs.ready,
      ]);
      joinedRoom = room;
      if (cancelled) {
        room?.dispose();
        return;
      }
      const file = room
        ? undefined
        : await services.contents.get(path, { type: 'notebook', content: true });
      if (cancelled) return;
      const content = room
        ? (room.notebook.toJSON() as nbformat.INotebookContent)
        : (file!.content as nbformat.INotebookContent);
      // In the Apple apps, ask now for the device permissions the notebook
      // says it uses, not mid-run (#383).
      declareDevice(path, content.metadata);

      const rendermime = createRendermime(path, services.contents);
      // As JupyterLab's model factory does by default: undo per cell.
      const model = room
        ? new NotebookModel({
            sharedModel: room.notebook,
            collaborationEnabled: true,
            disableDocumentWideUndoRedo: true,
          })
        : new NotebookModel({ disableDocumentWideUndoRedo: true });
      let initialReadOnly: boolean;
      if (!room) {
        initialReadOnly = file!.writable === false;
        // The browser's storage keeps a file's lines split (#414).
        model.fromJSON(rejoinLines(content));
        model.dirty = false;
      } else {
        // The room doesn't carry trust; the file, as the server marks it, does.
        // Its `writable` also says whether another Ganymede server owns it (#839).
        let fileWritable: boolean | undefined;
        await trustFromFile(services.contents, path, model, undefined, w => {
          fileWritable = w;
        }).catch((e: unknown) =>
          console.warn(`Couldn’t read which cells of ${path} are trusted:`, e),
        );
        if (cancelled) {
          model.dispose();
          room.dispose();
          return;
        }
        initialReadOnly = fileWritable === false || roomStateReadOnly(room.notebook) === true;
        // As `fromJSON` does for a file: a notebook has at least one cell (only when writable).
        if (model.cells.length === 0 && !initialReadOnly) {
          model.sharedModel.insertCell(0, { cell_type: 'code', source: '' });
        }
      }
      readOnlyRef.current = initialReadOnly;
      setReadOnly(initialReadOnly);
      const notebook = createNotebook(rendermime);

      // One session per notebook, found by path. `initialize` rejoins the
      // session already running for this file (on the server or in this
      // page), but starts none: opening a notebook to read it shouldn't
      // start a kernel. The first run starts the one the file names, or the
      // default when it names none. A kernel it names that isn't installed
      // here (a Python notebook with no Python) is not swapped for another.
      const specs = services.kernelspecs.specs;
      const wanted = content.metadata?.kernelspec;
      setIntended(intendedKernel(specs, wanted));
      const session = new SessionContext({
        sessionManager: services.sessions,
        specsManager: services.kernelspecs,
        path,
        name: basename(path),
        type: 'notebook',
        kernelPreference: { shouldStart: false, autoStartDefault: false },
      });
      // The pane's notice reports a kernel that fails to start or dies; no
      // second report from JupyterLab's own dialog (#869).
      quietKernelErrors(session);
      // The cells' language until the kernel starts and reports its own, so
      // they highlight while editing before the first run (#352).
      const intendedName = intendedRef.current.name;
      const fileLanguage = typeof wanted?.language === 'string' ? wanted.language : undefined;
      seedLanguage(
        model,
        fileLanguage ?? (intendedName ? specs?.kernelspecs[intendedName]?.language : undefined),
      );
      // Before the notebook gets its model, so saved widget outputs render
      // from the file's widget state.
      const notebookWidgets = widgets.attachWidgets(session, rendermime, model);
      // Tables the kernel kept page and sort through it (ganymede#747).
      installTableOutput(rendermime, () => session.session?.kernel);
      notebook.model = model;

      // Without JupyterLab's NotebookPanel, keep its habit of copying the
      // kernel's language_info into the notebook: the editors take their
      // language (and highlighting) from it.
      const syncLanguage = async () => {
        const kernel = session.session?.kernel;
        const info = kernel && (await kernel.info);
        if (!info || model.isDisposed) return;
        const before = model.getMetadata('language_info');
        if (JSON.stringify(before) === JSON.stringify(info.language_info)) return;
        const wasDirty = model.dirty;
        model.setMetadata('language_info', info.language_info);
        // Not an edit of the user's: don't mark the file "Edited" for it.
        model.dirty = wasDirty;
      };
      session.kernelChanged.connect(() => void syncLanguage());

      // Kernel starts and changes under way. Disposing the session while
      // one is pending makes JupyterLab's SessionContext throw "Disposed"
      // from a promise nothing awaits (#461), so teardown waits for them.
      const busy = new Set<Promise<unknown>>();
      const track = <T,>(p: Promise<T>): Promise<T> => {
        busy.add(p);
        const settled = () => void busy.delete(p);
        p.then(settled, settled);
        return p;
      };

      const fileName = basename(path);
      // Rejoin before anything decides there is no kernel: a run before
      // that would replace the kernel already running for this file.
      const joining = track(session.initialize());
      const startKernel = async () => {
        const { name, missing } = intendedRef.current;
        if (!name) {
          setNotice(missingKernel(fileName, missing));
          return false;
        }
        await track(session.changeKernel({ name }));
        return true;
      };
      // Markdown and raw cells render without a kernel.
      const needsKernel = (all: boolean) =>
        notebook.widgets.some(
          cell => cell.model.type === 'code' && (all || notebook.isSelectedOrActive(cell)),
        );
      // Runs that come in while the kernel starts share that start.
      let starting: Promise<boolean> | undefined;
      const ensureKernel = async (all = false) => {
        await joining;
        // The pane went while the session joined: start nothing for it.
        if (cancelled) return false;
        if (session.session?.kernel || !needsKernel(all)) return true;
        starting ??= startKernel().finally(() => (starting = undefined));
        return starting;
      };
      // A room that is reconnecting (#701, #702), or another Ganymede server
      // on this machine owns the notebook (#839): nothing edits or runs.
      const cantEditNow = () => (!!room && !isRoomLive(room)) || readOnlyRef.current;
      const commands = createCommands(
        notebook,
        session,
        ensureKernel,
        e => {
          watcherRef.current?.check();
          setNotice(runFailed(session, services.kernelspecs, memory, e));
        },
        () => !cantEditNow(),
      );
      const editing = attachEditing(notebook, session, rendermime, commands, {
        // The toolbar's ⋯ opens the same cell menu the touch controls do (#852).
        onCellMenu: (cell, anchor) => setMenu({ cell, anchor }),
        canEdit: () => !cantEditNow(),
      });
      const cellControls = attachCellControls(
        notebook,
        (cell, anchor) => setMenu({ cell, anchor }),
        cantEditNow,
      );
      // A run button and the execution count in each code cell's left margin
      // (#852); the journal hides the notebook, and a read-only or offline
      // notebook runs nothing.
      /**
       * Run the active cell, starting a kernel first when there is none: the
       * margin's Run button, the cell menu's Run and the menu's retry after a
       * failure all come here (#852). `retry` runs the same again.
       */
      const runActive = async (retry: () => void = () => void runActive()): Promise<void> => {
        if (journalRef.current || cantEditNow()) return;
        try {
          if (await ensureKernel()) await NotebookActions.run(notebook, session);
        } catch (e) {
          watcherRef.current?.check();
          setNotice(
            runFailed(session, services.kernelspecs, memory, e, 'run the cell', true),
            retry,
          );
        }
      };
      const runCell = async (cell: Cell) => {
        if (!selectOnly(notebook, cell)) return;
        await runActive(() => void runCell(cell));
      };
      const runStatus = attachRunStatus(notebook, {
        interrupt: () =>
          void session.session?.kernel
            ?.interrupt()
            .catch(e => setNotice(failed('interrupt the kernel', e))),
      });
      const cellGutter = attachCellGutter(notebook, {
        run: cell => void runCell(cell),
        runs: runStatus,
        away: cantEditNow,
      });
      const cellProposals = attachCellProposals(notebook, {
        onResolve: (id, decision) => onResolveEditRef.current?.(id, decision),
      });
      const codeCollapse = attachCodeCollapse(notebook, cantEditNow);
      const sourceExpand = attachSourceExpand(notebook, (cell, opener) =>
        openExpandedSourceRef.current(cell, opener),
      );
      const typeErrors = attachTypeErrors(notebook, session);
      const language = attachLanguageFeatures(notebook, session, message =>
        setNotice({ kind: 'failed', message, actions: [] }),
      );
      const outputLabels = attachOutputLabels(notebook, {
        runs: runStatus,
        onExpandOutput: request => openExpandedOutputRef.current(request),
      });
      // A kernel coming or going changes what the outputs are: live, or what
      // the file held.
      session.kernelChanged.connect(outputLabels.refresh);
      const beforeSave = () => notebookWidgets.saveState(model);
      const onSaving = (next: boolean) => {
        if (!cancelled) setSaving(next);
      };
      const onUnconfirmed = (next: boolean) => {
        if (cancelled) return;
        setSaveUnconfirmed(next);
        if (!next) clearNotice('save-failed');
      };
      const saver: Saver = room
        ? new RoomSaver({ room, path, model, beforeSave, onSaving, onUnconfirmed })
        : new NotebookSaver({
            contents: services.contents,
            path,
            model,
            lastModified: file!.last_modified,
            beforeSave,
            onSaving,
            onUnconfirmed,
          });
      const onKey = (e: KeyboardEvent) => {
        if ((e.target as Element | null)?.closest('.expanded-view')) return;
        // This listener runs before the notebook's own, so an offline or
        // read-only notebook is stopped here: keys edit nothing (#701, #839).
        // The commands refuse too, whatever keys they are bound to.
        if (cantEditNow() && isEditKey(e) && notebook.node.contains(e.target as Node | null)) {
          e.preventDefault();
          e.stopPropagation();
          return;
        }
        commands.processKeydownEvent(e);
      };
      // Capture phase, as a Lumino application does, so a notebook shortcut
      // (Shift+Enter) wins over the editor's own binding for the key.
      document.addEventListener('keydown', onKey, true);

      const deviceAsker = () => {
        const kernel = session.kernelDisplayName;
        const file = basename(saver.path);
        return kernel ? `${file} (${kernel})` : file;
      };
      // `device` for cells on server kernels (#568): the app's bridge,
      // or in a browser web APIs behind a click and modal `ui.*` dialogs.
      // The server the kernels run on, which a prompt or dialog can mute
      // for the session (#1222): every notebook of it at once.
      // (A test's stand-in services may have no settings: no mute then.)
      const baseUrl = (services.serverSettings as typeof services.serverSettings | undefined)
        ?.baseUrl;
      const host = baseUrl === undefined ? undefined : deviceHost(baseUrl);
      const mute = host && muteAction(host);
      const device = attachDevice(session, {
        // A machine's kernels get no `device` of this device's (#701),
        // unless the machine's setting lets them and this window
        // registered the remote handler (#877).
        disabled: onMachine && !canAnswer(),
        host,
        click: promptClick(setDevicePrompt, deviceAsker, mute),
        dialog: promptDialog(setDeviceDialog, deviceAsker, mute),
      });

      current = {
        notebook,
        model,
        session,
        widgets: notebookWidgets,
        saver,
        room,
        nonLive: roomUnsupported,
        ensureKernel,
        runActive,
        commands,
        language,
        typeErrors,
        runStatus,
        cellGutter,
        cellProposals,
        initialReadOnly,
        joining,
        track,
        busy,
        device,
        disposables: [
          editing,
          cellControls,
          cellGutter,
          cellProposals,
          codeCollapse,
          sourceExpand,
          typeErrors,
          language,
          runStatus,
          outputLabels,
          {
            dispose: () => session.kernelChanged.disconnect(outputLabels.refresh),
            isDisposed: false,
          },
          notebookWidgets,
          device,
          // Register local data files with DuckDB wasm for browser / in-app kernels (#678).
          attachSqlFiles(
            session,
            { config: backend.config, label: '', detail: '', services },
            () => saver.path,
          ),
          { dispose: () => saver.dispose(), isDisposed: false },
          {
            dispose: () => document.removeEventListener('keydown', onKey, true),
            isDisposed: false,
          },
        ],
      };
      // A file deleted under an earlier open of this pane is back (Reload).
      gone.current = false;
      setRoomClosedState(false);
      // A journal (marked with metadata.ganymede.journal or cells an agent
      // wrote) opens in journal view; a basic notebook opens as a notebook.
      // The person's choice for this file holds across reopens (a Reload, a
      // restarted server); the default is only for the first open.
      const detectedJournal = isJournalNotebook(
        model.metadata,
        (model.sharedModel as YNotebook).cells.map(c => c.toJSON()),
      );
      setIsJournal(detectedJournal);
      const opensAsJournal = chosenView(recentsKey(backend.config), path) ?? detectedJournal;
      journalRef.current = opensAsJournal;
      startAtRef.current = undefined;
      returnToRef.current = undefined;
      setJournal(opensAsJournal);
      setOpen(current);
      await joining;
      if (cancelled) return;
      setJoined(true);
      await syncLanguage();
    })().catch(e => {
      // Failed between the join and the open: the room has no pane to
      // dispose it, and would go on reconnecting.
      if (!current) joinedRoom?.dispose();
      if (!cancelled) setError(e ?? new Error('Unknown error'));
    });
    return () => {
      cancelled = true;
      if (openRef.current === current) openRef.current = undefined;
      const done = current;
      if (!done) {
        joinedRoom?.dispose();
        return;
      }
      // Cancel any open browser device dialog or click prompt right away,
      // even when an async save defers full teardown (#568).
      done.device.dispose();
      const teardown = () => {
        done.disposables.forEach(d => d.dispose());
        // After React's commit: JupyterLab's React-based widgets unmount
        // their own roots on dispose, which React refuses mid-render.
        setTimeout(() => {
          done.notebook.dispose();
          holderOf(done.notebook).remove();
          done.model.dispose();
          // After the model: the room's notebook is its shared model.
          done.room?.dispose();
          // Leave the kernel running; the sidebar lists it under Running.
          // A start still under way finishes first, so its kernel takes the
          // file's path and the session doesn't throw "Disposed" (#461).
          // Until none is left: a run waiting on `initialize` starts its
          // kernel only once that settles.
          const drain = (): void => {
            if (done.busy.size === 0) done.session.dispose();
            else void Promise.allSettled([...done.busy]).then(drain);
          };
          drain();
        });
      };
      // Opening another file keeps this one's edits: save them first, as
      // autosave would, then let it go. A rename in progress finishes
      // first: it needs the session, and the save goes to the new path.
      // The pane that opens the file next waits for the save, and shows
      // why it failed (#224).
      const save = () => {
        if (
          (!done.model.dirty && !done.saver.unconfirmed) ||
          locked.current ||
          readOnlyRef.current ||
          reloading.current ||
          gone.current
        ) {
          return undefined;
        }
        const to = done.saver.path;
        return done.saver.save(done.saver.unconfirmed ? {} : { ifDirty: true }).then(
          () => {
            if (!done.model.dirty) {
              void getLocalRecoveryStore().remove(recoveryScope, to);
            }
            return undefined;
          },
          (e: unknown) => {
            console.error(`Couldn’t save ${to}:`, e);
            if (!done.model.isDisposed && !gone.current && !readOnlyRef.current) {
              void getLocalRecoveryStore().save({
                scope: recoveryScope,
                path: to,
                content: done.model.toJSON() as nbformat.INotebookContent,
                reason: 'save_failed',
                detail: messageOf(e),
              });
            }
            return `Couldn’t save the latest edits to ${basename(to)}: ${messageOf(e)}`;
          },
        );
      };
      const pending = renaming.current;
      const work = pending ? pending.done.then(() => save() ?? unsaved.current) : save();
      const next = pending?.to ?? done.saver.path;
      // If the pending rename fails, the save goes to the old path instead.
      const now = done.saver.path;
      if (work) {
        handOff(recoveryScope, next, work);
        if (now !== next) handOff(recoveryScope, now, work);
        void work.finally(teardown);
      } else {
        if (unsaved.current) handOff(recoveryScope, next, Promise.resolve(unsaved.current));
        teardown();
      }
    };
  }, [
    services,
    rooms,
    path,
    attempt,
    memory,
    setIntended,
    backend.config,
    onMachine,
    recoveryScope,
  ]);

  // Put the Lumino widget in the page. The widget lives in a holder node
  // that moves in and out of the pane: when the pane goes, the holder is
  // parked off-screen (still in the document) instead of detaching there and
  // then, because detaching unmounts JupyterLab's React-based parts (the
  // collapsers), which React refuses in the middle of its own commit, and
  // Lumino refuses to detach a widget whose node has left the document.
  // Disposing the notebook later detaches it.
  useLayoutEffect(() => {
    const node = host.current;
    if (!open || !node) return;
    const holder = holderOf(open.notebook);
    node.append(holder);
    if (!open.notebook.isAttached) {
      Widget.attach(open.notebook, holder);
      // Start with the first cell active, ready for the keyboard.
      open.notebook.activeCellIndex = 0;
      // Nothing has focus (the start screen's Try a Notebook button went
      // when the notebook came, #815): take it in command mode, so
      // Shift-Enter runs the first cell. A notebook opened from a control
      // that keeps focus leaves it there, and so do the Apple apps
      // (`chrome-native`), whose own sidebar keeps the keyboard.
      const active = document.activeElement;
      const native = document.documentElement.classList.contains('chrome-native');
      if (!native && !journalRef.current && (!active || active === document.body)) {
        open.notebook.activate();
      }
    }
    const observer = new ResizeObserver(() => open.notebook.update());
    observer.observe(node);
    return () => {
      observer.disconnect();
      parking().append(holder);
    };
  }, [open]);

  // Kernel status and dirty state for the toolbar.
  useEffect(() => {
    if (!open) return;
    const { session, model, runStatus } = open;
    /** The kernel last seen dead or cut off, so each says so once. */
    let dead: unknown;
    let lost: unknown;
    /** The kernel whose kernel_info_reply `kernelVersion` shows. */
    let versionOf: Kernel.IKernelConnection | null = null;
    /** Stops listening to that kernel's messages. */
    let unwatch = () => {};
    /** A reply came in for it, so `kernel.info`'s first one is no longer news. */
    let replied = false;
    /**
     * A restart began and the connection hasn't gone down and come back:
     * until then a reply is from the old kernel (the old socket stays
     * open until the restart request returns).
     */
    let waiting = false;
    let sawDown = false;
    let restartNoticeKind: 'kernel-lost' | 'state-reset' | undefined;
    const watchVersion = (kernel: Kernel.IKernelConnection) => {
      const onMessage = (_: unknown, { msg, direction }: Kernel.IAnyMessageArgs) => {
        if (direction !== 'recv' || kernel.isDisposed) return;
        const lostState = lostKernelState(msg);
        if (lostState === 'restarting') {
          if (!waiting && kernel.status !== 'restarting' && kernel.status !== 'autorestarting') {
            restartNoticeKind = 'kernel-lost';
          }
          setNotice(kernelLost(), () => void restartRunAll.current?.());
          return;
        }
        if (lostState === 'dead') {
          endedLost.add(kernel);
          return;
        }
        if (unisolatedInterruptRestart(msg)) {
          if (!waiting && kernel.status !== 'restarting' && kernel.status !== 'autorestarting') {
            restartNoticeKind = 'state-reset';
          }
          runStatus.clear();
          setNotice(stateReset(false, 'unisolated'), () => void restartRunAll.current?.());
          return;
        }
        if (waiting) return;
        // An interrupt ended the runtime, and its variables with it (#796).
        if (interruptResetState(msg)) {
          setNotice(stateReset(), () => void restartRunAll.current?.());
          return;
        }
        if (msg.header.msg_type !== 'kernel_info_reply') return;
        replied = true;
        setKernelVersion(kernelVersionLine(msg.content));
      };
      kernel.anyMessage.connect(onMessage);
      unwatch = () => kernel.anyMessage.disconnect(onMessage);
    };
    const update = () => {
      const kernel = session.session?.kernel;
      const initialState = (
        session.session?.model?.kernel as { execution_state?: string } | undefined
      )?.execution_state;
      const kernelStatus: Kernel.Status =
        kernel?.status === 'unknown' && initialState === 'starting'
          ? 'starting'
          : (kernel?.status ?? 'unknown');
      const next: KernelState = !joined
        ? 'connecting'
        : !session.session
          ? session.kernelDisplayStatus === 'starting' ||
            session.kernelDisplayStatus === 'initializing'
            ? 'starting'
            : 'none'
          : // A dead kernel disposes itself, which also closes its connection.
            kernel?.status === 'dead'
            ? 'dead'
            : kernel?.connectionStatus === 'connected'
              ? busyWhileRunning(kernelStatus, runStatus.busy)
              : 'connecting';
      setStatus(next);
      if (kernel && next === 'dead') {
        if (dead !== kernel) {
          dead = kernel;
          runStatus.clear();
          setNotice(runFailed(session, services.kernelspecs, memory, undefined));
        }
      } else if (dead) {
        dead = undefined;
        clearNotice('kernel-dead');
      }
      // The websocket gave up reconnecting (a live kernel's, not one that
      // died or was shut down or replaced).
      const cut =
        joined && !!kernel && !kernel.isDisposed && kernel.connectionStatus === 'disconnected';
      if (kernel && cut) {
        if (lost !== kernel) {
          lost = kernel;
          setNotice(connectionLost(), () => void kernel.reconnect().catch(() => {}));
        }
      } else if (lost) {
        lost = undefined;
        clearNotice('connection-lost');
      }
      setKernelName(kernel?.name);
      setKernelId(kernel?.id);
      // The kernel's kernel_info_reply, which the connection requests each
      // time it connects: so a start, a switch and a restart each give one.
      const restartingNow = kernel?.status === 'restarting' || kernel?.status === 'autorestarting';
      if (!kernel || kernel.isDisposed || kernel.status === 'dead') {
        unwatch();
        // Shut down or gone: there is no reset state to restore.
        restartNoticeKind = undefined;
        clearNotice('state-reset', 'kernel-lost');
        versionOf = null;
        setKernelVersion(undefined);
      } else if (versionOf !== kernel) {
        unwatch();
        // Another kernel: an earlier one's reset isn't this one's.
        restartNoticeKind = undefined;
        clearNotice('state-reset', 'kernel-lost');
        versionOf = kernel;
        replied = false;
        waiting = restartingNow;
        sawDown = false;
        setKernelVersion(undefined);
        watchVersion(kernel);
        // A reply that came before this listened: `info` holds the first.
        kernel.info.then(
          info => {
            if (versionOf === kernel && !replied && !waiting)
              setKernelVersion(kernelVersionLine(info));
          },
          () => {},
        );
      } else if (restartingNow && !waiting) {
        // A restart clears the state anyway, unless it just happened because
        // the system ended the kernel (`lost`) or an unisolated interrupt
        // fell back to restarting it (#469, #295).
        if (restartNoticeKind === 'kernel-lost') {
          clearNotice('state-reset');
        } else if (restartNoticeKind === 'state-reset') {
          clearNotice('kernel-lost');
        } else {
          clearNotice('state-reset', 'kernel-lost');
        }
        restartNoticeKind = undefined;
        waiting = true;
        sawDown = false;
        setKernelVersion(undefined);
      }
      if (waiting) {
        if (kernel?.connectionStatus !== 'connected') sawDown = true;
        else if (sawDown) waiting = false;
      }
      setDirty(model.dirty);
      setTrusted(!hasUntrustedOutputs(model));
    };
    update();
    session.statusChanged.connect(update);
    session.connectionStatusChanged.connect(update);
    session.kernelChanged.connect(update);
    runStatus.busyChanged.connect(update);
    model.stateChanged.connect(update);
    model.contentChanged.connect(update);
    return () => {
      unwatch();
      runStatus.busyChanged.disconnect(update);
      session.statusChanged.disconnect(update);
      session.connectionStatusChanged.disconnect(update);
      session.kernelChanged.disconnect(update);
      model.stateChanged.disconnect(update);
      model.contentChanged.disconnect(update);
    };
  }, [open, joined, services, memory]);

  // The active cell's type and index for the toolbar and native bridge (#913).
  // Changing a cell's type replaces its widget, which makes the new one active.
  useEffect(() => {
    if (!open) return;
    const { notebook, model } = open;
    const update = () => {
      setCellType(activeType(notebook) ?? 'code');
      const i = notebook.activeCellIndex;
      setActiveCell(i >= 0 && i < model.cells.length ? i : null);
    };
    update();
    notebook.activeCellChanged.connect(update);
    model.cells.changed.connect(update);
    return () => {
      notebook.activeCellChanged.disconnect(update);
      model.cells.changed.disconnect(update);
    };
  }, [open]);

  // The outline (#212), cell count, and ran code-cell count (#913), 300 ms
  // after cell text stops changing: typing in a cell changes the model on
  // every key. Cells added, removed, moved, or executed update at once, so
  // headings and run progress never lag behind.
  useEffect(() => {
    if (!open) return;
    const { model } = open;
    let last = '';
    let timer: ReturnType<typeof setTimeout> | undefined;
    const watched = new Set<ICellModel>();
    const update = () => {
      timer = undefined;
      const cells = Array.from({ length: model.cells.length }, (_, i) => {
        const cell = model.cells.get(i);
        // Only Markdown cells have headings: outputs streaming into a
        // code cell don't re-read every source.
        const executionCount =
          cell.type === 'code' ? ((cell as ICodeCellModel).executionCount ?? null) : undefined;
        return {
          type: cell.type,
          source: cell.type === 'markdown' ? cell.sharedModel.getSource() : '',
          executionCount,
        };
      });
      setCellCount(cells.length);
      setRanCellCount(cells.filter(c => c.type === 'code' && c.executionCount != null).length);
      const next = outlineOf(cells);
      const key = JSON.stringify(next);
      // The notebook's title (#867): its metadata's, else its first `#`
      // heading's (#892), as a live room changes either without
      // reopening the file. `next` is that heading's outline, already read
      // for the outline tab.
      setTitle(displayTitle(model.metadata, next));
      // Its language, as the file names it; the running kernel's own
      // kernelspec is asked first (#867).
      setLanguage(notebookLanguage(model.metadata));
      // Whether the notebook is a journal (metadata.ganymede.journal or any
      // cell with agent provenance) and its eyebrow above the title (#852).
      // Only the notebook and cells' metadata are read, not their code.
      const meta = Array.from({ length: model.cells.length }, (_, i) => {
        const cell = model.cells.get(i);
        return { metadata: (cell?.metadata ?? {}) as Record<string, unknown> };
      });
      const detectedJournal = isJournalNotebook(model.metadata, meta);
      setIsJournal(detectedJournal);
      setEyebrow(
        detectedJournal ? journalHeader(model.metadata, meta, basename(path)).eyebrow : '',
      );
      if (key === last) return;
      last = key;
      setOutline(next);
    };
    const later = () => {
      if (timer !== undefined) clearTimeout(timer);
      timer = setTimeout(update, 300);
    };
    const now = () => {
      if (timer !== undefined) clearTimeout(timer);
      update();
    };
    const onCellState = (_cell: ICellModel, change: { name: string }) => {
      if (change.name === 'executionCount') now();
    };
    const syncWatchers = () => {
      const current = new Set<ICellModel>();
      for (let i = 0; i < model.cells.length; i++) {
        const cell = model.cells.get(i);
        current.add(cell);
        if (!watched.has(cell)) {
          cell.stateChanged.connect(onCellState);
          cell.metadataChanged.connect(later);
          watched.add(cell);
        }
      }
      for (const cell of watched) {
        if (!current.has(cell)) {
          cell.stateChanged.disconnect(onCellState);
          cell.metadataChanged.disconnect(later);
          watched.delete(cell);
        }
      }
    };
    const onCellsChanged = () => {
      syncWatchers();
      now();
    };
    syncWatchers();
    update();
    model.contentChanged.connect(later);
    model.cells.changed.connect(onCellsChanged);
    model.sharedModel.metadataChanged.connect(now);
    return () => {
      if (timer !== undefined) clearTimeout(timer);
      for (const cell of watched) {
        cell.stateChanged.disconnect(onCellState);
        cell.metadataChanged.disconnect(later);
      }
      watched.clear();
      model.contentChanged.disconnect(later);
      model.cells.changed.disconnect(onCellsChanged);
      model.sharedModel.metadataChanged.disconnect(now);
    };
  }, [open, path]);

  // The Mac and iPad apps' Find results (#879): at once for a new query, and 300 ms
  // after the cells' text changes, as the outline is. Every cell's source is
  // searched, not only the Markdown ones. An empty query has nothing to find.
  useEffect(() => {
    if (!open) return;
    const { model } = open;
    let last = '';
    let timer: ReturnType<typeof setTimeout> | undefined;
    const update = () => {
      timer = undefined;
      const query = findQuery?.trim() ?? '';
      const next = query
        ? findInNotebook(
            Array.from({ length: model.cells.length }, (_, i) => {
              const cell = model.cells.get(i);
              return { type: cell.type, source: cell.sharedModel.getSource() };
            }),
            query,
          )
        : null;
      const key = JSON.stringify(next);
      if (key === last) return;
      last = key;
      setNotebookFind(next);
    };
    // Cells added, removed or moved update it at once, so a row never
    // points at the wrong cell.
    const later = () => {
      if (timer !== undefined) clearTimeout(timer);
      timer = setTimeout(update, 300);
    };
    const now = () => {
      if (timer !== undefined) clearTimeout(timer);
      update();
    };
    // A new query, or a notebook just opened, is searched at once: the
    // app's field has already waited for typing to stop (#881).
    update();
    model.contentChanged.connect(later);
    model.cells.changed.connect(now);
    return () => {
      if (timer !== undefined) clearTimeout(timer);
      model.contentChanged.disconnect(later);
      model.cells.changed.disconnect(now);
    };
  }, [open, findQuery]);

  // Don't lose unsaved edits: save every few minutes and when the page is
  // hidden (an installed web app can be killed after that), and ask before
  // the page closes with edits that are not saved yet.
  useEffect(() => {
    if (!open) return;
    const { model, saver } = open;
    let active = true;
    const stale = () => !active || openRef.current !== open || model.isDisposed;
    const autosave = () => {
      if (stale() || !model.dirty || locked.current || readOnlyRef.current || gone.current) return;
      saver.save({ ifDirty: true }).catch(e => {
        if (stale()) return;
        localSnapshotApiRef.current?.captureNow('save_failed', messageOf(e));
        if (e instanceof SaveConflict) {
          lock(open, e.lastModified);
        } else {
          setNotice(saveFailed(basename(path), e, true), autosave);
        }
      });
    };
    const onHidden = () => document.visibilityState === 'hidden' && autosave();
    const onUnload = (e: BeforeUnloadEvent) => {
      if ((!model.dirty && !saver.unconfirmed) || readOnlyRef.current) return;
      e.preventDefault();
      // Older browsers ask only when returnValue is set.
      e.returnValue = '';
    };
    // A reload the page starts saves first: the Apple apps' web view
    // doesn't ask on beforeunload (#375).
    const unguard = guardReload(async () => {
      if (stale() || (!model.dirty && !saver.unconfirmed) || readOnlyRef.current) return true;
      if (locked.current || gone.current) return false;
      try {
        await saver.save(saver.unconfirmed ? {} : { ifDirty: true });
        return true;
      } catch (e) {
        if (stale()) return false;
        localSnapshotApiRef.current?.captureNow('save_failed', messageOf(e));
        // As autosave: lock on a change on disk, else say why, so a No
        // to the question leaves the reason on the pane.
        if (e instanceof SaveConflict) lock(open, e.lastModified);
        else setNotice(saveFailed(basename(path), e, true), autosave);
        return false;
      }
    });
    // A room saves itself a second after the last edit.
    const timer = saver.live ? undefined : setInterval(autosave, AUTOSAVE_INTERVAL_MS);
    document.addEventListener('visibilitychange', onHidden);
    window.addEventListener('beforeunload', onUnload);
    return () => {
      active = false;
      unguard();
      clearInterval(timer);
      document.removeEventListener('visibilitychange', onHidden);
      window.removeEventListener('beforeunload', onUnload);
    };
  }, [open, path, lock]);

  // In a room, outputs another client wrote (an agent running cells
  // through the server, or a write on disk the server merged) are
  // untrusted here, even in a cell this page trusted. The server trusts
  // them when they came from a run on it, and says so in the file it
  // saves: read which cells it trusts after each save while some outputs
  // aren't (#183).
  useEffect(() => {
    if (!open?.room) return;
    const { model } = open;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let reading = false;
    /** A save came in during a read: read again once it's done. */
    let pending = false;
    /** Moves on each remote output change, so a read that spans one is dropped. */
    let generation = 0;
    // Once the saves settle, not on each one: while someone types the room
    // saves about once a second, and each read is the whole notebook.
    const schedule = () => {
      clearTimeout(timer);
      timer = setTimeout(read, TRUST_CHECK_DELAY_MS);
    };
    const read = () => {
      if (!hasUntrustedOutputs(model)) return;
      reading = true;
      const at = generation;
      void trustFromFile(services.contents, open.saver.path, model, () => generation !== at)
        .then(changed => {
          if (changed) setTrusted(!hasUntrustedOutputs(model));
          // Outputs changed during the read: the file may predate them.
          if (generation !== at) pending = true;
        })
        .catch(() => {})
        .finally(() => {
          reading = false;
          if (pending) {
            pending = false;
            schedule();
          }
        });
    };
    const onChange = (_: unknown, change: NotebookChange) => {
      const saved = change.stateChange?.some(c => c.name === 'dirty' && c.newValue === false);
      if (!saved || !hasUntrustedOutputs(model)) return;
      if (reading) pending = true;
      else schedule();
    };
    model.sharedModel.changed.connect(onChange);
    const unwatch = watchRemoteOutputs(model, () => {
      generation++;
      setTrusted(!hasUntrustedOutputs(model));
      if (reading) pending = true;
      else schedule();
    });
    return () => {
      clearTimeout(timer);
      unwatch();
      model.sharedModel.changed.disconnect(onChange);
    };
  }, [open, services]);

  // Track room save failures and recovery copies (ganymede PR #960, #831).
  useEffect(() => {
    const room = open?.room;
    verifiedStaleIds.current.clear();
    lastRecoverySyncRef.current = undefined;
    recoverySupportedRef.current = true;
    setGoneRecoveryIds([]);
    setRecoveryOpen(false);
    setServerRecoveryChecked(!room);
    setLocalDedupCheckedKey(undefined);
    if (!room) {
      setSaveState({});
      setRecoveryCopies(undefined);
      setRecoverySupported(true);
      return;
    }
    const stopSaveState = watchRoomSaveState(room.notebook, setSaveState);
    // A subsequent room autosave confirming persistence clears any earlier
    // unconfirmed save (#808). Restrict `dirty -> false` to remote Yjs
    // transactions (`!tr.local`) so local metadata writes that restore
    // `wasDirty = false` (syncLanguage, trust, download) cannot clear it.
    const ystate = room.notebook.ystate;
    const onRoomSaved = (event: { keysChanged: Set<string> }, tr: { local: boolean }) => {
      if (room.notebook.isDisposed) return;
      const confirmedSave = event.keysChanged.has('save') && ystate.get('save') === 'saved';
      const becameClean =
        !tr.local &&
        event.keysChanged.has('dirty') &&
        ystate.get('dirty') === false &&
        readRoomSaveState(room.notebook).save !== 'failed';
      if (confirmedSave || becameClean) open.saver.clearUnconfirmed();
    };
    ystate?.observe(onRoomSaved);
    return () => {
      stopSaveState();
      ystate?.unobserve(onRoomSaved);
    };
  }, [open]);

  useEffect(() => {
    const room = open?.room;
    const settings = roomServerSettings;
    if (!open || !room || !settings || !recoverySupportedRef.current) {
      if (open && (!room || !settings || !recoverySupportedRef.current)) {
        setServerRecoveryChecked(true);
      }
      return;
    }
    const summaryId = saveState.recovery?.id ?? readRoomSaveState(room.notebook).recovery?.id;
    if (
      lastRecoverySyncRef.current?.open === open &&
      lastRecoverySyncRef.current.summaryId === summaryId
    ) {
      return;
    }
    lastRecoverySyncRef.current = { open, summaryId };
    let cancelled = false;
    const roomPath = open.saver.path;
    void listRecoveryCopies(settings, roomPath).then(async res => {
      if (cancelled) return;
      if (res.kind === 'unsupported') {
        recoverySupportedRef.current = false;
        setRecoverySupported(false);
        setRecoveryCopies([]);
        setServerRecoveryChecked(true);
        return;
      }
      if (res.kind !== 'copies') {
        setServerRecoveryChecked(true);
        return;
      }
      setRecoverySupported(true);
      setRecoveryCopies(res.copies);
      setServerRecoveryChecked(true);
      if (
        summaryId &&
        !res.copies.some(c => c.id === summaryId) &&
        !verifiedStaleIds.current.has(summaryId)
      ) {
        verifiedStaleIds.current.add(summaryId);
        const resolved = await fetchRecoveryCopyOrRefresh(settings, roomPath, summaryId);
        if (cancelled) return;
        if (resolved.kind === 'gone') {
          setGoneRecoveryIds(prev => (prev.includes(summaryId) ? prev : [...prev, summaryId]));
          if (resolved.list.kind === 'copies') {
            setRecoveryCopies(resolved.list.copies);
          } else if (resolved.list.kind === 'unsupported') {
            recoverySupportedRef.current = false;
            setRecoverySupported(false);
            setRecoveryCopies([]);
          }
        }
      }
    });
    return () => {
      cancelled = true;
    };
  }, [open, roomServerSettings, saveState.recovery?.id]);

  // Check IndexedDB for a local unsaved recovery snapshot on notebook open (#808).
  useEffect(() => {
    localCopyRef.current = undefined;
    setLocalCopy(undefined);
    if (!open) return;
    let cancelled = false;
    const targetPath = open.saver.path;
    void getLocalRecoveryStore()
      .get(recoveryScope, targetPath)
      .then(found => {
        if (cancelled || !found || open.model.isDisposed) return;
        const currentContent = open.model.toJSON() as nbformat.INotebookContent;
        if (!hasLocalRecoveryChanges(found.content, currentContent)) {
          void getLocalRecoveryStore().remove(recoveryScope, targetPath);
          return;
        }
        localCopyRef.current = found;
        setLocalCopy(found);
      });
    return () => {
      cancelled = true;
    };
  }, [open, recoveryScope]);

  // When both a server recovery copy and a local recovery copy exist on open,
  // drop the local copy if a server copy already holds identical content so the
  // user is not asked to review/discard the same edits twice (#808, #831).
  const serverCopyIdsKey = (recoveryCopies ?? []).map(c => c.id).join(',');
  const localDedupKey =
    open?.room &&
    roomServerSettings &&
    recoverySupported &&
    localCopy &&
    (recoveryCopies?.length ?? 0) > 0
      ? `${localCopy.key}:${localCopy.updatedAtMs}:${serverCopyIdsKey}`
      : undefined;

  useEffect(() => {
    if (!localDedupKey || !open || !roomServerSettings || !localCopy || !recoveryCopies) {
      return;
    }
    let cancelled = false;
    const settings = roomServerSettings;
    const targetPath = open.saver.path;
    const candidates = recoveryCopies.slice(0, 3);
    void (async () => {
      for (const meta of candidates) {
        const fetched = await getRecoveryCopy(settings, meta.id);
        if (cancelled) return;
        if (
          fetched.kind === 'copy' &&
          !hasLocalRecoveryChanges(localCopy.content, fetched.copy.content)
        ) {
          void getLocalRecoveryStore().remove(recoveryScope, targetPath);
          localCopyRef.current = undefined;
          setLocalCopy(undefined);
          setLocalDedupCheckedKey(localDedupKey);
          return;
        }
      }
      if (!cancelled) setLocalDedupCheckedKey(localDedupKey);
    })();
    return () => {
      cancelled = true;
    };
  }, [localDedupKey, open, roomServerSettings, localCopy, recoveryCopies, recoveryScope]);

  // Snapshot dirty edits into IndexedDB (debounced while editing, immediate on
  // failed save, offline edits, visibilitychange to hidden, and pagehide) and
  // clear automatically once saves succeed (#808).
  useEffect(() => {
    if (!open) {
      localSnapshotApiRef.current = undefined;
      return;
    }
    const { model, room } = open;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let offlineCooldown: ReturnType<typeof setTimeout> | undefined;
    let pendingOfflineEdit = false;
    let wasDirty = model.dirty;
    let isRoomOffline = room ? !room.connected : false;

    const cancelTimers = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      if (offlineCooldown !== undefined) {
        clearTimeout(offlineCooldown);
        offlineCooldown = undefined;
      }
      pendingOfflineEdit = false;
    };

    const canCapture = () =>
      !model.isDisposed &&
      !readOnlyRef.current &&
      !gone.current &&
      !reloading.current &&
      model.dirty &&
      !localCopyRef.current;

    const captureNow = (reason: LocalRecoveryReason, detail?: string) => {
      cancelTimers();
      if (!canCapture()) return;
      const content = model.toJSON() as nbformat.INotebookContent;
      void getLocalRecoveryStore().save({
        scope: recoveryScope,
        path: open.saver.path,
        content,
        reason,
        detail,
      });
    };

    const clearNow = () => {
      cancelTimers();
      localCopyRef.current = undefined;
      setLocalCopy(undefined);
      void getLocalRecoveryStore().remove(recoveryScope, open.saver.path);
    };

    const scheduleCapture = () => {
      if (!canCapture()) return;
      const offlineNow =
        (typeof navigator !== 'undefined' && navigator.onLine === false) || isRoomOffline;
      if (offlineNow) {
        if (offlineCooldown === undefined) {
          captureNow('offline');
          offlineCooldown = setTimeout(() => {
            offlineCooldown = undefined;
            if (pendingOfflineEdit) {
              pendingOfflineEdit = false;
              captureNow('offline');
            }
          }, LOCAL_RECOVERY_OFFLINE_DEBOUNCE_MS);
        } else {
          pendingOfflineEdit = true;
        }
        return;
      }
      if (timer !== undefined) clearTimeout(timer);
      timer = setTimeout(() => {
        timer = undefined;
        captureNow('unsaved_edits');
      }, LOCAL_RECOVERY_DEBOUNCE_MS);
    };

    localSnapshotApiRef.current = { captureNow, clearNow };

    const onContentChanged = () => {
      if (!model.dirty) return;
      wasDirty = true;
      scheduleCapture();
    };
    const onStateChanged = () => {
      if (model.dirty) {
        wasDirty = true;
        if (timer === undefined) scheduleCapture();
      } else if (wasDirty) {
        wasDirty = false;
        const roomFailed = room ? readRoomSaveState(room.notebook).save === 'failed' : false;
        if (!roomFailed) clearNow();
      }
    };
    const onVisibilityChange = () => {
      if (document.visibilityState === 'hidden' && model.dirty) {
        captureNow('unsaved_edits');
      }
    };
    const onPageHide = () => {
      if (model.dirty) captureNow('unsaved_edits');
    };
    const onOffline = () => {
      if (model.dirty) captureNow('offline');
    };
    const unwatchRoom = room?.onConnection(connected => {
      isRoomOffline = !connected;
      if (!connected && model.dirty) captureNow('offline');
    });

    model.contentChanged.connect(onContentChanged);
    model.stateChanged.connect(onStateChanged);
    document.addEventListener('visibilitychange', onVisibilityChange);
    window.addEventListener('pagehide', onPageHide);
    window.addEventListener('offline', onOffline);

    return () => {
      cancelTimers();
      if (localSnapshotApiRef.current?.captureNow === captureNow) {
        localSnapshotApiRef.current = undefined;
      }
      unwatchRoom?.();
      model.contentChanged.disconnect(onContentChanged);
      model.stateChanged.disconnect(onStateChanged);
      document.removeEventListener('visibilitychange', onVisibilityChange);
      window.removeEventListener('pagehide', onPageHide);
      window.removeEventListener('offline', onOffline);
    };
  }, [open, recoveryScope]);

  // Snapshot immediately when a room reports save === 'failed', and clear if a
  // previously failed room save transitions back to 'saved' (#808).
  const prevRoomSaveRef = useRef<RoomSaveState['save']>(undefined);
  useEffect(() => {
    const prev = prevRoomSaveRef.current;
    prevRoomSaveRef.current = saveState.save;
    if (!open?.room) return;
    if (saveState.save === 'failed' && open.model.dirty) {
      localSnapshotApiRef.current?.captureNow('save_failed', saveState.saveError);
    } else if (prev === 'failed' && saveState.save === 'saved' && !open.model.dirty) {
      localSnapshotApiRef.current?.clearNow();
    }
  }, [open, saveState.save, saveState.saveError]);

  const visibleSaveState: RoomSaveState =
    saveState.recovery && goneRecoveryIds.includes(saveState.recovery.id)
      ? { ...saveState, recovery: undefined }
      : saveState;
  const attentionState: RoomSaveState = recoverySupported
    ? visibleSaveState
    : {
        ...(visibleSaveState.save ? { save: visibleSaveState.save } : {}),
        ...(visibleSaveState.saveError ? { saveError: visibleSaveState.saveError } : {}),
      };
  const saveAttention = open?.room
    ? describeSaveAttention({
        saveState: attentionState,
        copies: recoverySupported ? recoveryCopies : undefined,
      })
    : undefined;
  const localDedupPending = Boolean(localDedupKey && localDedupCheckedKey !== localDedupKey);
  const visibleLocalCopy =
    localCopy && serverRecoveryChecked && !localDedupPending ? localCopy : undefined;
  const bannerAttention = describeRecoveryBanner({
    serverAttention: saveAttention,
    localCopy: visibleLocalCopy,
  });
  const localOnlyBanner = Boolean(visibleLocalCopy && !saveAttention);
  const hasSaveAttention = Boolean(saveAttention);
  const saveAttentionDetail = saveAttention?.detail;
  const isOffline = open?.room
    ? roomOffline && !roomClosedState
    : backend.config.kind === 'ganymede' && browserOffline;
  const offlineEdits = Boolean(open && isOffline && (dirty || visibleLocalCopy));
  // Declared here, before the controller effect that reports it (#1464).
  const { stopped: serverStopped, retry: retryRoom } = useServerStopped(
    open?.room,
    roomOffline && !roomClosedState,
  );
  // Tri-state for the native sidebar (#1464): see the controller's field.
  const reportedServerStopped: boolean | undefined =
    !open?.room || roomClosedState
      ? undefined
      : serverStopped
        ? true
        : roomOffline
          ? undefined
          : false;
  const hasServerRecoveryCopies = Boolean(
    open?.room &&
    roomServerSettings &&
    recoverySupported &&
    ((recoveryCopies?.length ?? 0) > 0 || Boolean(visibleSaveState.recovery)),
  );
  const canReviewRecovery = hasServerRecoveryCopies || Boolean(visibleLocalCopy);
  const openRecovery = useCallback(() => setRecoveryOpen(true), []);

  // Notice a change on disk without waiting for a save (#367): every few
  // seconds while the page shows, and when it comes back. Another writer
  // (an agent editing through the server, say) is caught before any edit
  // here could replace its work.
  //
  // With nothing here to lose (no unsaved edit, no cell running), take the
  // new version in place instead (#508): an agent journaling into the open
  // notebook would otherwise lock it every few seconds. The kernel stays;
  // the scroll position and active cell are kept.
  //
  // A notebook in a room (#183) needs none of this: the server takes in
  // changes on disk and the pane sees them live.
  useEffect(() => {
    if (!open || open.saver.live) return;
    const { saver, model, notebook } = open;
    let checking = false;
    let stopped = false;
    const idle = () =>
      !stopped &&
      !renaming.current &&
      !gone.current &&
      !locked.current &&
      !Array.from(model.cells).some(
        cell => cell.type === 'code' && (cell as ICodeCellModel).executionState === 'running',
      );
    const apply = (file: Contents.IModel) => {
      const scroller =
        (notebook as unknown as { outerNode?: HTMLElement }).outerNode ?? notebook.node;
      const top = scroller.scrollTop;
      const active = notebook.activeCellIndex;
      const content = file.content as nbformat.INotebookContent;
      model.fromJSON(rejoinLines(content));
      // As a fresh open does: the kernel the new version names, and its
      // declared device capabilities, which the app asks about if it has
      // no answer yet. Grants are the person's answers, kept per notebook;
      // the file's list only prompts, so a new version can't widen them.
      setIntended(intendedKernel(services.kernelspecs.specs, content.metadata?.kernelspec));
      declareDevice(saver.path, content.metadata);
      notebook.activeCellIndex = Math.min(active, model.cells.length - 1);
      scroller.scrollTop = top;
    };
    const check = () => {
      if (checking || locked.current || gone.current || renaming.current) return;
      if (document.visibilityState === 'hidden') return;
      checking = true;
      saver
        .changedOnDisk()
        .then(async at => {
          if (!at || stopped) return;
          if (await saver.pull(apply, idle)) return;
          if (!stopped) lock(open, at);
        })
        .catch(() => {})
        .finally(() => (checking = false));
    };
    const timer = setInterval(check, DISK_CHECK_INTERVAL_MS);
    window.addEventListener('focus', check);
    document.addEventListener('visibilitychange', check);
    return () => {
      stopped = true;
      clearInterval(timer);
      window.removeEventListener('focus', check);
      document.removeEventListener('visibilitychange', check);
    };
  }, [open, lock, services, setIntended]);

  useEffect(() => {
    if (!open) return;
    const { notebook, model, session, saver } = open;
    const fileName = basename(path);
    // The toolbar and ⌘S fire these and forget them; a failure shows in the
    // pane instead of only in the console.
    // Retry runs the action again with the same arguments.
    const report = <A extends unknown[]>(what: string, action: (...args: A) => Promise<void>) => {
      const run = async (...args: A) => {
        try {
          await action(...args);
        } catch (e) {
          setNotice(failed(what, e, { retry: true }), () => void run(...args));
        }
      };
      return run;
    };
    // The server reads the file for a page or an export: unsaved edits
    // are saved first, and a locked file (changed on disk) isn't what
    // this pane shows. Say so again, with what unlocks it. The publish
    // sheet can't be cancelled while it waits, so a save that hangs gets
    // the same time as the request.
    const saveForServer = async () => {
      const lockedError = () =>
        new FileLocked(
          `${basename(saver.path)} changed on disk. Reload it or unlock saving first.`,
        );
      if (locked.current) {
        locked.current = changedOnDisk(basename(saver.path), model.dirty);
        setNotice(locked.current);
        throw lockedError();
      }
      if (!model.dirty) return;
      let timer: ReturnType<typeof setTimeout> | undefined;
      const late = new Promise<'late'>(resolve => {
        timer = setTimeout(() => resolve('late'), PUBLISH_TIMEOUT_MS);
      });
      const saved = await Promise.race([controller.save(), late]).finally(() =>
        clearTimeout(timer),
      );
      if (saved === 'late') throw new Error('The server didn’t answer the save in time.');
      // The save found the file changed on disk: the lock notice is up.
      if (!saved && locked.current) throw lockedError();
      if (!saved) throw new Error('The notebook couldn’t be saved first.');
    };
    const publishedPage = async (opts: PublishOptions): Promise<string> => {
      await saveForServer();
      return fetchPublished(backend, saver.path, opts);
    };
    // An export's failure shows as the pane's notice, with Retry; a locked
    // file leaves the lock notice (Reload, Unlock) up instead.
    const reportExport = async (format: ExportFormat): Promise<void> => {
      try {
        await saveForServer();
        const { name, data } = await fetchExport(
          backend.services.contents.serverSettings,
          saver.path,
          format,
        );
        downloadFile(name, data);
      } catch (e) {
        if (e instanceof FileLocked) return;
        setNotice(
          failed(`export ${fileName}`, e, { retry: true }),
          () => void reportExport(format),
        );
      }
    };
    // A run's failure: when the kernel died under it, say that instead.
    // Retry runs it again, on the cells selected then.
    // A room that is reconnecting (#701, #702), or another Ganymede server
    // owns this notebook (#839): shows what it had and does nothing that edits
    // or runs until editable again.
    const away = () => (!!open.room && !isRoomLive(open.room)) || readOnlyRef.current;
    const restartKernel = async () => {
      const kernel = session.session?.kernel;
      // A dead kernel can't restart (it disposed its connection): start
      // a new one of the same kind in its place.
      if (kernel && (kernel.status === 'dead' || kernel.isDisposed)) {
        await open.track(session.changeKernel({ name: kernel.name }));
      } else {
        await kernel?.restart();
      }
      open.runStatus.clear();
    };
    const reportRun = (what: string, action: () => Promise<void>) => {
      const run = async () => {
        if (away()) return;
        try {
          await action();
        } catch (e) {
          watcherRef.current?.check();
          setNotice(
            runFailed(session, services.kernelspecs, memory, e, what, true),
            () => void run(),
          );
        }
      };
      return run;
    };
    const runAll = async () => {
      if (journal) return;
      if (await open.ensureKernel(true)) await NotebookActions.runAll(notebook, session);
    };
    const cellOutputText = (output: nbformat.IOutput): string => {
      switch (output.output_type) {
        case 'stream': {
          const t = (output as nbformat.IStream).text;
          return Array.isArray(t) ? t.join('') : String(t ?? '');
        }
        case 'error': {
          const err = output as nbformat.IError;
          return `${err.ename}: ${err.evalue}`;
        }
        case 'execute_result':
        case 'display_data': {
          const data = ((output as nbformat.IDisplayData).data ?? {}) as Record<string, unknown>;
          if ('text/plain' in data) {
            const plain = data['text/plain'];
            return Array.isArray(plain) ? plain.join('') : String(plain ?? '');
          }
          return `[${Object.keys(data).join(', ')}]`;
        }
        default:
          return '';
      }
    };
    const runCells = async (indices: number[], signal?: AbortSignal): Promise<RunCellsResult> => {
      if (signal?.aborted) {
        return { ok: false, results: [], error: 'Execution aborted.' };
      }
      if (openRef.current !== open || model.isDisposed || gone.current) {
        return { ok: false, results: [], error: 'The notebook was closed.' };
      }
      if (away()) {
        return {
          ok: false,
          results: [],
          error: 'This notebook is read-only; running cells is disabled.',
        };
      }
      for (const idx of indices) {
        if (!Number.isInteger(idx) || idx < 0 || idx >= notebook.widgets.length) {
          return {
            ok: false,
            results: [],
            error: `No cell ${idx} (${notebook.widgets.length} cells).`,
          };
        }
      }
      const hasCode = indices.some(idx => notebook.widgets[idx]?.model.type === 'code');
      if (hasCode) {
        const ready = await open.ensureKernel(true);
        if (!ready || !session.session?.kernel) {
          return { ok: false, results: [], error: 'Could not start a kernel for this notebook.' };
        }
      }

      let onAbort: (() => void) | undefined;
      if (signal) {
        onAbort = () => {
          void session.session?.kernel?.interrupt().catch(() => {});
        };
        signal.addEventListener('abort', onAbort, { once: true });
      }

      const results: CellRunResult[] = [];
      let allOk = true;
      let runError: string | undefined;

      try {
        for (const idx of indices) {
          if (signal?.aborted) {
            allOk = false;
            runError = 'Execution aborted.';
            break;
          }
          if (openRef.current !== open || model.isDisposed || gone.current) {
            allOk = false;
            runError = 'The notebook was closed during execution.';
            break;
          }
          if (away()) {
            allOk = false;
            runError = 'This notebook became read-only; running cells stopped.';
            break;
          }
          const cell = notebook.widgets[idx];
          if (!cell || cell.isDisposed) {
            allOk = false;
            runError = `No cell ${idx} (${notebook.widgets.length} cells).`;
            break;
          }
          const cellType =
            cell.model.type === 'markdown' || cell.model.type === 'raw' ? cell.model.type : 'code';
          let ok = false;
          try {
            ok = await NotebookActions.runCells(notebook, [cell], session);
          } catch (e) {
            allOk = false;
            results.push({ index: idx, cellType, ok: false, output: messageOf(e) });
            break;
          }
          if (cellType !== 'code') {
            results.push({ index: idx, cellType, ok: true, output: `(${cellType} cell)` });
            continue;
          }
          const json = cell.model.sharedModel.toJSON() as nbformat.ICodeCell;
          const outputs = Array.isArray(json.outputs) ? json.outputs : [];
          const hasErrorOutput = outputs.some(o => o.output_type === 'error');
          const output = outputs.map(cellOutputText).filter(Boolean).join('');
          const cellOk = ok && !hasErrorOutput && !signal?.aborted;
          results.push({ index: idx, cellType: 'code', ok: cellOk, output });
          if (!cellOk) {
            allOk = false;
            if (signal?.aborted) runError = 'Execution aborted.';
            break;
          }
        }
      } finally {
        if (onAbort && signal) signal.removeEventListener('abort', onAbort);
      }

      return { ok: allOk, results, ...(runError ? { error: runError } : {}) };
    };
    // Restart & Run All, from the run menu and the state-reset notice.
    // A failed restart leaves the cells alone: its notice says so and
    // Retry does both. Once the restart is done, Retry only runs the cells.
    const restartAndRunAll = () => {
      let restarted = false;
      return reportRun('restart the kernel and run all cells', async () => {
        if (journal) return;
        if (!restarted) {
          await restartKernel();
          restarted = true;
        }
        await runAll();
      })();
    };
    // The agent's `notebook_run_all` (#1150): restart, then run every cell
    // through the notebook so outputs update in place, stopping at the first
    // error. A failed restart rejects with why (the agent shows it); unlike
    // `restartAndRunAll`, nothing is turned into a pane notice.
    const restartAndRunCells = async (signal?: AbortSignal): Promise<RunCellsResult> => {
      if (signal?.aborted) return { ok: false, results: [], error: 'Execution aborted.' };
      if (journal) {
        return { ok: false, results: [], error: 'Journal view can’t run cells.' };
      }
      if (away()) {
        return {
          ok: false,
          results: [],
          error: 'This notebook is read-only; running cells is disabled.',
        };
      }
      if (!session.session?.kernel) {
        return { ok: false, results: [], error: 'The notebook has no running kernel.' };
      }
      // Stop ends the wait on a restart that never settles.
      await new Promise<void>((resolve, reject) => {
        const onAbort = () => reject(new Error('Execution aborted.'));
        signal?.addEventListener('abort', onAbort, { once: true });
        restartKernel()
          .then(resolve, reject)
          .finally(() => {
            signal?.removeEventListener('abort', onAbort);
          });
      });
      const indices = Array.from({ length: notebook.widgets.length }, (_, idx) => idx);
      return { ...(await runCells(indices, signal)), restarted: true };
    };
    // Move the file to `to` with `rename` (the file's own rename, or its
    // folder's in the sidebar), taking the saves and the kernel along.
    const moved = async (to: string, rename: () => Promise<unknown>) => {
      const moving = (async () => {
        unsaved.current = undefined;
        // Once the session has joined the file's kernel, if any.
        await open.joining;
        const fromPath = saver.path;
        // Saves (⌘S, autosave, quit) wait for the move and then go to the
        // new path, so none recreates the old file.
        await saver.move(async () => {
          const model = (await rename()) as Partial<Contents.IModel> | undefined;
          return { path: to, lastModified: model?.last_modified };
        });
        void getLocalRecoveryStore().moveUnder(recoveryScope, fromPath, to);
        // The kernel follows the file, so reopening it there rejoins it.
        // Read now, not before the move: a run during it may have started
        // one (#224).
        const sessionToMove = session.session;
        try {
          await sessionToMove?.setPath(to);
          await sessionToMove?.setName(basename(to));
        } catch (e) {
          console.warn(`Couldn’t move the session to ${to}:`, e);
        }
        // Edits typed meanwhile go to the new file before it reopens there;
        // any typed during this save, by the teardown save as this pane
        // goes, which the reopened pane waits for. If this save fails, the
        // teardown tries again, and the reopened pane says why it failed.
        await saver.save({ ifDirty: true }).catch(e => {
          console.error(`Couldn’t save the latest edits to ${to}:`, e);
          unsaved.current = `Couldn’t save the latest edits to ${basename(to)}: ${messageOf(e)}`;
          setNotice({ kind: 'save-failed', message: unsaved.current, actions: [] });
        });
      })();
      renaming.current = { done: moving.catch(() => {}), to };
      try {
        await moving;
      } finally {
        renaming.current = undefined;
      }
    };
    const reportedActiveCell =
      cellCount === 0
        ? null
        : journal
          ? journalCell !== null && journalCell >= 0 && journalCell < cellCount
            ? journalCell
            : activeCell
          : activeCell;
    const controller: NotebookController = {
      path,
      name: basename(path),
      title,
      language,
      status,
      kernelName: kernelName ?? intended.name,
      missingKernel: kernelName ? undefined : intended.missing,
      kernelVersionLine: kernelVersion,
      dirty,
      trusted,
      cellType,
      editingCell,
      activeCell: reportedActiveCell,
      cellCount,
      ranCellCount,
      changeCellType: type => {
        if (journal || away()) return;
        NotebookActions.changeCellType(notebook, type);
        setCellType(activeType(notebook) ?? type);
        // Back to the notebook, so its shortcuts work after the picker.
        notebook.activate();
      },
      locked: isLocked,
      readOnly,
      saveAttention: hasSaveAttention,
      saveAttentionDetail,
      saving,
      offlineEdits,
      serverStopped: reportedServerStopped,
      saveUnconfirmed,
      reviewRecovery: canReviewRecovery ? openRecovery : undefined,
      save: async () => {
        const stale = () => openRef.current !== open || model.isDisposed;
        // Deleted or owned by another server: nothing saves here.
        if (stale() || gone.current || readOnlyRef.current) return false;
        // Changed on disk: say so again, with what unlocks it.
        if (locked.current) {
          locked.current = changedOnDisk(basename(saver.path), model.dirty);
          setNotice(locked.current);
          return false;
        }
        try {
          await saver.save();
        } catch (e) {
          if (stale()) return false;
          localSnapshotApiRef.current?.captureNow('save_failed', messageOf(e));
          if (e instanceof SaveConflict) {
            lock(open, e.lastModified);
            return false;
          }
          setNotice(saveFailed(fileName, e), () => void controller.save());
          return false;
        }
        if (stale()) return true;
        if (!model.dirty) localSnapshotApiRef.current?.clearNow();
        clearNotice('save-conflict', 'save-failed');
        return true;
      },
      reload: () => {
        if (
          model.dirty &&
          !window.confirm(
            `Reload ${basename(saver.path)} from disk?\n\nYour unsaved edits here will be lost.`,
          )
        ) {
          return false;
        }
        if (model.dirty) localSnapshotApiRef.current?.clearNow();
        // The teardown lets the edits go; the load rejoins the kernel.
        reloading.current = true;
        openRef.current = undefined;
        setOpen(undefined);
        setAttempt(a => a + 1);
        return true;
      },
      unlock: report(`unlock ${fileName}`, async () => {
        // Saves write over the version that locked it, and the checks go
        // on: a newer change locks it again.
        await saver.accept(lockedAt.current);
        locked.current = undefined;
        lockedAt.current = undefined;
        setLocked(false);
        clearNotice('save-conflict');
      }),
      download: () => {
        // Widget state goes in, as on save; that is not an edit.
        const wasDirty = model.dirty;
        open.widgets.saveState(model);
        model.dirty = wasDirty;
        // As nbformat writes it: one-space indent, trailing newline.
        const text = JSON.stringify(model.toJSON(), null, 1) + '\n';
        downloadFile(basename(path), text, 'application/x-ipynb+json');
      },
      publish: async opts => {
        const page = await publishedPage(opts);
        downloadFile(pageName(saver.path), page, 'text/html');
      },
      publishedPage,
      exportAs: format => reportExport(format),
      trust: report(`trust ${fileName}`, async () => {
        // As NotebookActions.trust, without its dialog: trusting a cell
        // re-renders its outputs. The cells' `trusted` metadata is not an
        // edit of the user's.
        const wasDirty = model.dirty;
        for (let i = 0; i < model.cells.length; i++) model.cells.get(i).trusted = true;
        model.dirty = wasDirty;
        setTrusted(true);
        // Unsaved changes are signed on the next save: every cell is trusted.
        await trustNotebook(backend, path);
      }),
      hostWants: () => hostWants(model.getMetadata('ganymede')),
      recordedParams: () => initialParams(model.getMetadata('ganymede')),
      run: reportRun('run the cell', async () => {
        if (journal) return;
        if (await open.ensureKernel()) await NotebookActions.runAndAdvance(notebook, session);
      }),
      runAll: reportRun('run all cells', runAll),
      runCells,
      languageService: () =>
        language && LANGUAGES.test(language)
          ? createAgentLanguageService(notebook, open.typeErrors, open.language.service)
          : undefined,
      restartAndRunCells,
      clearOutputs: () => {
        if (journal || away()) return;
        // As NotebookActions.clearAllOutputs, which needs an active cell;
        // like it, not a step for undo.
        for (const cell of model.cells) {
          if (cell.type !== 'code') continue;
          const code = cell as ICodeCellModel;
          code.sharedModel.transact(() => code.clearExecution(), false);
        }
      },
      insert: (type, source) => {
        if (journal || away()) return false;
        if (source !== undefined) {
          // The source goes in with the cell, where NotebookActions.insertBelow
          // inserts an empty one: one undo step, and no step in the cell's own
          // history that would leave it empty (#1211).
          const index = notebook.activeCell ? notebook.activeCellIndex + 1 : 0;
          model.sharedModel.insertCell(index, {
            cell_type: type,
            source,
            metadata: type === 'code' ? { trusted: true } : {},
          });
          notebook.activeCellIndex = index;
          notebook.deselectAll();
          notebook.mode = 'command';
          // As insertBelow's handleState: bring the new cell into view.
          void notebook.scrollToItem(index, 'auto', 0).catch(() => {});
          return true;
        }
        NotebookActions.insertBelow(notebook);
        if (type !== 'code') NotebookActions.changeCellType(notebook, type);
        notebook.mode = 'edit';
        return true;
      },
      untilEditable: (timeoutMs = EDITABLE_WAIT_MS) => {
        if (journal || readOnlyRef.current) return Promise.resolve(false);
        const room = open.room;
        if (!room || isRoomLive(room)) return Promise.resolve(true);
        return new Promise<boolean>(resolve => {
          let settled = false;
          const watch: { stop?: () => void } = {};
          const settle = (editable: boolean) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            watch.stop?.();
            resolve(editable && !readOnlyRef.current);
          };
          const timer = setTimeout(() => settle(false), timeoutMs);
          watch.stop = watchRoomConnection(room, live => {
            if (live) settle(true);
          });
          // The watch may answer at once, before `stop` was set.
          if (settled) watch.stop();
        });
      },
      interrupt: report('interrupt the kernel', async () => {
        await session.session?.kernel?.interrupt();
      }),
      restart: report('restart the kernel', restartKernel),
      restartAndRunAll,
      command: id => {
        const { commands } = open;
        if (id === 'expand-source') {
          if (journal) return false;
          const active = notebook.activeCell ?? notebook.widgets[notebook.activeCellIndex ?? -1];
          if (!active || active.model.type !== 'code') return false;
          openExpandedSourceRef.current(active);
          return true;
        }
        // The notebook's own commands act on cells the journal hides.
        if (journal || away() || !commands.hasCommand(id) || !commands.isEnabled(id)) return false;
        void commands.execute(id).catch(e => setNotice(failed(id, e)));
        return true;
      },
      rename: async (input: string, options?: { throws?: boolean }) => {
        if (readOnlyRef.current) return false;
        let next: string | undefined;
        const clearRenameNotice = () => clearNotice('rename-failed');
        const renameFailed = (e: unknown) => {
          setNotice(failed(`rename ${fileName}`, e, { kind: 'rename-failed' }));
          if (options?.throws) throw e;
          return false;
        };
        try {
          next = renamedPath(path, input);
          if (!next) {
            clearRenameNotice();
            return true;
          }
          // The edits go with the file.
          if (model.dirty) await saver.save();
        } catch (e) {
          return renameFailed(e);
        }
        const to = next;
        try {
          await moved(to, () => renameFile(services.contents, path, to));
        } catch (e) {
          return renameFailed(e);
        }
        clearRenameNotice();
        onRenamedRef.current?.(path, to);
        return true;
      },
      discard: () => {
        const was = gone.current;
        gone.current = true;
        localSnapshotApiRef.current?.clearNow();
        return () => {
          gone.current = was;
          if (!was && model.dirty) {
            localSnapshotApiRef.current?.captureNow('unsaved_edits');
          }
        };
      },
      moved,
      kernel: session.session?.kernel ?? undefined,
      sharedModel: model.sharedModel,
      outline,
      notebookFind,
      eyebrow: eyebrow || undefined,
      goToDefinition: () =>
        journal ? Promise.resolve(false) : open.language.service.goToDefinition(),
      renameSymbol: newName =>
        journal || away() ? Promise.resolve(false) : open.language.service.rename(newName),
      isJournal,
      journal,
      toggleJournal: () => {
        const next = !journalRef.current;
        // The cell in view goes along: the journal opens at it, and the
        // notebook shows the journal's cell again.
        if (next) {
          startAtRef.current = visibleNotebookCell(notebook);
          setJournalCell(startAtRef.current ?? null);
        } else {
          startAtRef.current = undefined;
          returnToRef.current = firstVisibleJournalCell();
        }
        journalRef.current = next;
        chooseView(recentsKey(backend.config), path, next);
        setJournal(next);
      },
      goToCell: (index, flush = false) => {
        if (journalRef.current) {
          const article = document.querySelector(`.journal [data-cell-index="${index}"]`);
          if (!article) return false;
          article.scrollIntoView({ block: 'start' });
          setJournalCell(index);
          return true;
        }
        const cell = notebook.widgets[index];
        if (!cell) return false;
        if (flush) {
          // Back from the journal (#841, #897): scroll flush to the top and
          // select the cell quietly without focusing its node or editor, so it
          // keeps the 1px selection border until keyboard navigation or
          // editing occurs.
          notebook.setMode('command', { focus: false });
          notebook.deselectAll();
          notebook.activeCellIndex = index;
          void notebook
            .scrollToItem(index, 'start', 0)
            .catch(() => undefined)
            .then(() => {
              if (notebook.isDisposed || journalRef.current) return;
              // Another cell was picked while this scrolled.
              if (notebook.activeCell !== cell) return;
              notebook.deselectAll();
              notebook.select(cell);
            });
          return true;
        }
        if (appFollowsKeyboard()) {
          // In the iPhone app, `scrollToCell` ends by focusing the cell's editor, which opens
          // the on-screen keyboard (ganymede#1241). Do the rest of it, and
          // take the focus from any editor, so an open keyboard closes.
          notebook.setMode('command', { focus: false });
          notebook.deselectAll();
          notebook.activeCellIndex = index;
          const focused = document.activeElement;
          if (focused instanceof HTMLElement && notebook.node.contains(focused)) focused.blur();
          void notebook
            .scrollToItem(index, 'start')
            .catch(() => undefined)
            .then(() => {
              if (notebook.isDisposed || journalRef.current) return;
              // Another cell was picked while this scrolled.
              if (notebook.activeCell !== cell) return;
              notebook.deselectAll();
              notebook.select(cell);
            });
        } else {
          notebook.mode = 'command';
          notebook.deselectAll();
          notebook.activeCellIndex = index;
          void notebook.scrollToCell(cell, 'start');
        }
        // The cell's node takes the focus, so hardware keys work.
        notebook.activate();
        return true;
      },
      // With no kernel yet, this only picks the one the first run starts.
      changeKernel: report('change the kernel', async (name: string) => {
        if (readOnlyRef.current) return;
        if (session.session) await open.track(session.changeKernel({ name }));
        // Also with a kernel running: if it is shut down, the next run
        // starts this one, as the file's metadata now says.
        setIntended({ name });
        // Only the missing-kernel notice: an autosave warning still holds.
        clearNotice('missing-kernel');
        const spec = services.kernelspecs.specs?.kernelspecs[name];
        if (spec) {
          model.setMetadata('kernelspec', {
            name,
            display_name: spec.display_name,
            language: spec.language,
          });
          // Before the first run, the cells switch to the new kernel's
          // language; a running kernel's info reply sets it otherwise.
          if (!session.session?.kernel) seedLanguage(model, spec.language, true);
        }
      }),
    };
    controllerRef.current = controller;
    restartRunAll.current = restartAndRunAll;
    onController(controller);
  }, [
    open,
    path,
    status,
    kernelName,
    kernelVersion,
    intended,
    dirty,
    trusted,
    isLocked,
    readOnly,
    hasSaveAttention,
    saveAttentionDetail,
    saving,
    offlineEdits,
    reportedServerStopped,
    saveUnconfirmed,
    canReviewRecovery,
    openRecovery,
    lock,
    cellType,
    editingCell,
    activeCell,
    journalCell,
    cellCount,
    ranCellCount,
    outline,
    notebookFind,
    eyebrow,
    title,
    language,
    isJournal,
    journal,
    backend,
    onMachine,
    recoveryScope,
    services,
    memory,
    onController,
    setIntended,
  ]);

  useEffect(() => () => onController(undefined), [onController]);

  // The e2e build reaches the agent's language service by notebook path (#1174).
  useEffect(() => {
    if (!E2E_HOOKS || !open) return;
    return exposeForE2E(`agentLanguage:${path}`, () => controllerRef.current?.languageService?.());
  }, [open, path]);

  useEffect(() => {
    open?.cellProposals.update(pendingEdits ?? []);
  }, [open, pendingEdits]);

  // Back from the journal: the notebook shows the cell the journal was at.
  const showing = !!open;
  useEffect(() => {
    const cell = returnToRef.current;
    if (journal || !showing || cell === undefined) return;
    returnToRef.current = undefined;
    // After the notebook shows again. It stayed laid out under the journal
    // (#841), so JupyterLab's quarter-view margin applies: go flush instead.
    const frame = requestAnimationFrame(() => controllerRef.current?.goToCell(cell, true));
    return () => cancelAnimationFrame(frame);
  }, [journal, showing]);

  // A room that is reconnecting (#701, #702), or another Ganymede server on
  // this machine owning the notebook (#839): the notebook turns read-only,
  // with a banner, and is editable again without a reload when it is back or
  // the other server lets go.
  const machineName =
    backend.config.kind === 'ganymede' && backend.config.machine
      ? (backend.config.machineName ?? 'The machine')
      : undefined;
  useEffect(() => {
    const room = open?.room;
    if (!open || !room) {
      roomOfflineRef.current = false;
      setRoomOffline(false);
      return;
    }
    return watchRoomConnection(room, live => {
      const offline = !live;
      const wasOffline = roomOfflineRef.current;
      roomOfflineRef.current = offline;
      setRoomOffline(offline);
      if (wasOffline && !offline) watcherRef.current?.check();
    });
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const watcher = watchWritable({
      contents: services.contents,
      path: () => open.saver.path,
      sharedModel: open.room ? (open.model.sharedModel as YNotebook) : undefined,
      initial: open.initialReadOnly,
      paused: () => gone.current || !!renaming.current || roomOfflineRef.current,
      pollWhileWritable: !!open.room,
      onChange: next => {
        readOnlyRef.current = next;
        setReadOnly(next);
      },
    });
    watcherRef.current = watcher;
    return () => {
      watcher.dispose();
      if (watcherRef.current === watcher) watcherRef.current = undefined;
    };
  }, [open, services]);

  const cantEdit = roomOffline || readOnly;
  const guardRef = useRef<ReturnType<typeof createReadOnlyGuard>>(undefined);
  useEffect(() => {
    if (!open) return;
    const guard = createReadOnlyGuard(open.notebook, open.model);
    guardRef.current = guard;
    return () => {
      guard.dispose();
      if (guardRef.current === guard) guardRef.current = undefined;
    };
  }, [open]);
  useEffect(() => {
    if (!open) return;
    guardRef.current?.set(cantEdit);
    open.cellGutter.refresh();
  }, [open, cantEdit]);

  useEffect(() => {
    setExpanded(cur => {
      if (!cur || cur.target.kind !== 'source' || cur.target.readOnly === cantEdit) return cur;
      return { ...cur, target: { ...cur.target, readOnly: cantEdit } };
    });
  }, [cantEdit]);

  openExpandedSourceRef.current = (cell, opener) => {
    if (!open || cell.isDisposed || cell.model.type !== 'code') return;
    const count = (cell.model as ICodeCellModel).executionCount;
    const label = count == null ? 'Source' : `In [${count}]`;
    setExpanded({
      cell,
      opener,
      target: {
        kind: 'source',
        title: label,
        mimeType: cell.model.mimeType,
        readOnly: cantEdit,
        source: cell.model.sharedModel.getSource(),
        sharedModel: cell.model.sharedModel,
      },
    });
  };

  openExpandedOutputRef.current = ({ kind, cell, outputIndex, output, widget, opener }) => {
    if (!open || cell.isDisposed) return;
    const target =
      kind === 'chart'
        ? chartTargetFromOutput({
            output,
            trusted: Boolean(cell.model.trusted),
            rendermime: open.notebook.rendermime,
          })
        : tableTargetFromOutput({
            output,
            widget,
            trusted: widget?.trusted ?? Boolean(cell.model.trusted),
            rendermime: open.notebook.rendermime,
            kernel: widget?.kernel ?? (() => open.session.session?.kernel),
          });
    if (!target) return;
    setExpanded({
      cell,
      outputIndex,
      opener,
      target,
    });
  };

  const prevExpandedRef = useRef<ExpandedEntry>(undefined);
  useEffect(() => {
    if (journal || !open) setExpanded(undefined);
  }, [journal, open]);

  useEffect(() => {
    const prev = prevExpandedRef.current;
    prevExpandedRef.current = expanded;
    if (prev && !expanded) {
      const active = document.activeElement;
      if (!active || active === document.body) {
        if (!prev.cell.isDisposed) prev.cell.node?.focus?.();
        else open?.notebook.activate();
      }
    }
    if (!open || !expanded) return;
    const close = () => setExpanded(undefined);
    const onCells = () => {
      let stillThere = false;
      for (let i = 0; i < open.model.cells.length; i++) {
        if (open.model.cells.get(i) === expanded.cell.model) {
          stillThere = true;
          break;
        }
      }
      if (!stillThere) close();
    };
    open.model.cells.changed.connect(onCells);
    expanded.cell.disposed?.connect?.(close);
    const outputs =
      expanded.target.kind !== 'source'
        ? (expanded.cell.model as ICodeCellModel).outputs
        : undefined;
    outputs?.changed.connect(close);
    return () => {
      open.model.cells.changed.disconnect(onCells);
      expanded.cell.disposed?.disconnect?.(close);
      outputs?.changed.disconnect(close);
    };
  }, [expanded, open]);

  if (error) {
    const offline = isUnreachable(error);
    // A chunk of the page didn't load: Retry would fail the same way, and
    // only a reload gets the current files (#364).
    const stale = isStaleBundle(error);
    return (
      <div className="pane-message" role="alert">
        <h2>Couldn’t open {basename(path)}</h2>
        <p>
          {offline
            ? unreachable(`open ${basename(path)}`).message
            : openFailure(path, error, notFound(error))}
        </p>
        {offline && <p>Check that it is running and the network is up.</p>}
        {stale && <p>Ganymede’s files changed since this window opened. Reload to load them.</p>}
        <p>
          <button
            type="button"
            className="pane-message-action"
            onClick={() => (stale ? void reloadPage() : setAttempt(a => a + 1))}
          >
            {stale ? 'Reload' : 'Retry'}
          </button>
        </p>
      </div>
    );
  }
  if (!open) {
    return <div className="pane-message subtle">Opening {basename(path)}…</div>;
  }
  return (
    <>
      {((roomOffline && !journal) || (readOnly && !journal) || bannerAttention) && (
        <TopBanners>
          {roomOffline && !journal ? (
            <div className="machine-banner" role="status">
              {serverStopped ? (
                <>
                  {machineName
                    ? `${machineName}'s server isn't running.`
                    : "The server isn't running."}{' '}
                  The notebook is read-only until it's back.
                  <button type="button" className="banner-retry" onClick={retryRoom}>
                    Retry
                  </button>
                </>
              ) : machineName ? (
                `${machineName} went offline · Reconnecting…`
              ) : (
                'Reconnecting… The notebook is read-only until the connection returns.'
              )}
            </div>
          ) : (
            readOnly &&
            !journal && (
              <div className="readonly-banner" role="status">
                {READONLY_BANNER}
              </div>
            )
          )}
          {bannerAttention && (
            <RecoveryBanner
              attention={bannerAttention}
              saving={recoverySaving}
              discarding={localDiscarding}
              localOnly={localOnlyBanner}
              canRetrySave={
                !localOnlyBanner &&
                !readOnly &&
                !roomClosedState &&
                visibleSaveState.recovery?.reason !== 'file_gone'
              }
              canReview={canReviewRecovery}
              canDiscard={localOnlyBanner}
              onReview={openRecovery}
              onRetrySave={() => {
                const save = controllerRef.current?.save;
                if (!save) return;
                setRecoverySaving(true);
                void save().finally(() => setRecoverySaving(false));
              }}
              onDownload={() => {
                if (localOnlyBanner && visibleLocalCopy) {
                  const fileName = basename(open.saver.path);
                  const base = fileName.endsWith('.ipynb') ? fileName.slice(0, -6) : fileName;
                  const text = JSON.stringify(visibleLocalCopy.content, null, 1) + '\n';
                  downloadFile(
                    `${base || 'notebook'}-recovery.ipynb`,
                    text,
                    'application/x-ipynb+json',
                  );
                  return;
                }
                controllerRef.current?.download();
              }}
              onDiscard={() => {
                if (!visibleLocalCopy || localDiscarding) return;
                setLocalDiscarding(true);
                void getLocalRecoveryStore()
                  .remove(recoveryScope, open.saver.path)
                  .finally(() => {
                    localCopyRef.current = undefined;
                    setLocalCopy(undefined);
                    setLocalDiscarding(false);
                  });
              }}
            />
          )}
        </TopBanners>
      )}
      {/* The Apple apps draw no toolbar, so the page says what the notebook
       * is above its first cell, as the toolbar's eyebrow does (#867). */}
      {native && !journal && eyebrow && <p className="page-eyebrow">{eyebrow}</p>}
      <div
        className={`notebook-page${cantEdit ? ' is-readonly' : ''}`}
        ref={host}
        hidden={journal}
      />
      {journal && (
        <JournalView
          notebook={open.model.sharedModel as YNotebook}
          rendermime={open.notebook.rendermime}
          trustedIds={() => trustedCellIds(open.model)}
          room={open.room}
          machineName={machineName}
          readOnly={readOnly}
          name={basename(path)}
          path={path}
          roomSettings={open.room ? roomServerSettings : undefined}
          positionKey={{ server: recentsKey(backend.config), path }}
          startAt={startAtRef.current}
          onActiveCellChange={setJournalCell}
          onOpenAsNotebook={() => controllerRef.current?.toggleJournal()}
        />
      )}
      {open.nonLive && !nonLiveDismissed && !journal && (
        <div className="nonlive-notice" role="note" aria-label="Live editing unavailable">
          <span className="nonlive-notice-text">
            Live editing isn’t available on this server (<code>jupyter-collaboration</code> is not
            installed); edits save directly to the server.
          </span>
          <button
            type="button"
            className="nonlive-notice-dismiss"
            aria-label="Dismiss"
            title="Dismiss"
            onClick={() => setNonLiveDismissed(true)}
          >
            ×
          </button>
        </div>
      )}
      {!journal && !cantEdit && (
        <KeyboardBar
          notebook={open.notebook}
          commands={open.commands}
          onEditingChange={setEditingCell}
        />
      )}
      {menu && (
        <CellMenu
          notebook={open.notebook}
          cell={menu.cell}
          anchor={menu.anchor}
          away={cantEdit}
          run={() => open.runActive()}
          onExpandSource={cell => openExpandedSourceRef.current(cell)}
          onClose={() => setMenu(undefined)}
        />
      )}
      {expanded && <ExpandedView target={expanded.target} onClose={() => setExpanded(undefined)} />}
      {devicePrompt && <DevicePrompt prompt={devicePrompt} />}
      {deviceDialog && <DeviceDialog key={deviceDialog.id} dialog={deviceDialog} />}
      {notice && (
        <ProblemNotice
          problem={
            // The journal runs no cells: the notice says where Restart & Run All is.
            journal && notice.problem.kind === 'state-reset'
              ? stateReset(true, notice.problem.reason)
              : journal && notice.problem.kind === 'kernel-lost'
                ? kernelLost(true)
                : notice.problem
          }
          specs={services.kernelspecs.specs}
          places={places}
          machine={machineName}
          onDismiss={() => clearNotice(notice.problem.kind)}
          onPickKernel={name => void controllerRef.current?.changeKernel(name)}
          onAction={action => {
            const c = controllerRef.current;
            if (action === 'restart') void c?.restart();
            else if (action === 'save') void c?.save();
            else if (action === 'reload') c?.reload();
            else if (action === 'unlock') void c?.unlock();
            else if (notice.retry) {
              clearNotice(notice.problem.kind);
              notice.retry();
            }
          }}
        />
      )}
      {recoveryOpen && (hasServerRecoveryCopies || visibleLocalCopy) && (
        <RecoverySheet
          path={open.saver.path}
          name={basename(open.saver.path)}
          settings={roomServerSettings}
          hasServerRecovery={hasServerRecoveryCopies}
          contents={services.contents}
          initialSummary={visibleSaveState.recovery}
          localCopy={visibleLocalCopy}
          currentNotebook={open.model.toJSON() as nbformat.INotebookContent}
          hasUnsavedEdits={dirty}
          roomClosed={roomClosedState}
          onCopiesChanged={copies => {
            setRecoveryCopies(copies);
            if (copies.length === 0 && saveState.recovery) {
              const id = saveState.recovery.id;
              setGoneRecoveryIds(prev => (prev.includes(id) ? prev : [...prev, id]));
            }
          }}
          onRestored={async () => {
            await getLocalRecoveryStore().remove(recoveryScope, open.saver.path);
            localCopyRef.current = undefined;
            setLocalCopy(undefined);
            open.saver.clearUnconfirmed();
            clearNotice('save-conflict', 'save-failed');
            locked.current = undefined;
            lockedAt.current = undefined;
            setLocked(false);
            if (roomClosedState) {
              reloading.current = true;
              setOpen(undefined);
              setAttempt(a => a + 1);
            }
          }}
          onRestoreLocal={async copy => {
            const targetPath = open.saver.path;
            const saved = await services.contents.save(targetPath, {
              type: 'notebook',
              format: 'json',
              content: copy.content,
            });
            if (!open.room) {
              open.model.fromJSON(rejoinLines(copy.content));
              open.model.dirty = false;
              await open.saver.accept(saved?.last_modified);
            }
            await getLocalRecoveryStore().remove(recoveryScope, targetPath);
            localCopyRef.current = undefined;
            setLocalCopy(undefined);
            open.saver.clearUnconfirmed();
            clearNotice('save-conflict', 'save-failed');
            locked.current = undefined;
            lockedAt.current = undefined;
            setLocked(false);
            if (open.room && roomClosedState) {
              reloading.current = true;
              setOpen(undefined);
              setAttempt(a => a + 1);
            }
          }}
          onDiscardLocal={async () => {
            await getLocalRecoveryStore().remove(recoveryScope, open.saver.path);
            localCopyRef.current = undefined;
            setLocalCopy(undefined);
          }}
          onClose={() => setRecoveryOpen(false)}
        />
      )}
    </>
  );
}
