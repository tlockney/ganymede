// Tools that let a Pi Durable agent work on the notebook a person has open.
//
// They go through the same objects the app already uses: the notebook's
// shared model (so edits show in the open notebook at once and the app's
// saver stays the only writer), the notebook's kernel connection, the
// backend's contents manager for workspace files, and the server's
// `/api/terminals` REST + WebSocket endpoints when available (#123, #249).
// Nothing here knows which backend is behind them, so the tools work the same
// against Ganymede, the in-page kernels or any Jupyter server.

import {
  ServerConnection,
  type Contents,
  type Kernel,
  type KernelMessage,
} from '@jupyterlab/services';
import type { ISharedNotebook } from '@jupyter/ydoc';
import { arr, bool, int, obj, oneOf, opt, str } from '@earendil-works/pi-schema';
import {
  defineExtension,
  defineTool,
  hook,
  section,
  ToolTask,
  type Extension,
} from '@earendil-works/pi-durable';
import { ApprovalPolicy } from './policy';
import { createCodeTools } from './code-tools';
import { createDataTool } from './data-tool';
import { createReferenceTool, referencePreamble } from './reference-tool';
import { createSkillTool, skillIndex } from './skills';
import { AGENT_CELL_METADATA_KEY } from './settings';
import { clip, fail, text } from './output';
import { stripAnsi } from './ansi';
import type {
  AgentLanguageService,
  ApprovalDecision,
  ApprovalScope,
  CellEditOp,
  CellRunResult,
  DataQueryResult,
  EditDecision,
  ReferencePage,
  RunCellsResult,
  SafetyValveNotice,
} from './types';

export { stripAnsi } from './ansi';
export type { CellRunResult, RunCellsResult } from './types';

/** Proposal passed to `NotebookTarget.proposeEdit` before mutating a cell. */
export interface ProposedEditRequest {
  op: CellEditOp;
  index: number;
  cellId?: string;
  cellType: 'code' | 'markdown';
  originalSource?: string;
  proposedSource?: string;
  /** `notebook_edit`'s `collapse`: the edit folds (`true`) or unfolds (`false`) the code cell (#1150). */
  collapse?: boolean;
}

/** What the tools act on. Getters, so they follow the notebook the person has open now. */
export interface NotebookTarget {
  notebook(): ISharedNotebook | undefined;
  kernel(): Kernel.IKernelConnection | null | undefined;
  /** Workspace contents manager for `file_list`, `file_read`, and `file_write`. */
  contents?(): Contents.IManager | null | undefined;
  /**
   * HTTP/WebSocket server settings for `/api/terminals` (`shell_run`), absent on
   * browser-only backends without a server. On `kernels: 'page'` backends, pass
   * `contents.serverSettings` so requests hit the real server rather than the
   * in-page JupyterLite server.
   */
  serverSettings?(): ServerConnection.ISettings | null | undefined;
  /**
   * Confining workspace root relative to the server's contents root.
   * - `''` (or omitted): the server itself is rooted at the workspace.
   * - Non-empty path (e.g. `'Users/me/project'`): confines all file tools
   *   strictly beneath this folder (essential when the Mac embedded server
   *   serves `/`).
   * - `null`: refuses workspace file access (e.g. a `/` server with no active
   *   folder or notebook).
   */
  workspaceRoot?(): string | null | undefined;
  /** Full server-relative path of the currently open notebook (used to block `file_write` overwrites). */
  notebookPath?(): string | undefined;
  /** Relative folder of the open notebook ('' for server root), used as default shell `cwd`. */
  cwd?(): string | undefined;
  /** Whether the open notebook is read-only (#839): refuses cell edits and kernel execution. */
  readOnly?(): boolean;
  /**
   * Whether the open notebook is trusted (#1121). Defaults to `true` when omitted.
   * When `false`, safety valves disable auto-approval until the notebook is trusted.
   */
  trusted?(): boolean;
  /**
   * Optional batched cell runner (#1121). When supplied, `notebook_run_cells`
   * runs existing notebook cells through the UI's `NotebookActions.runCells` so
   * outputs and execution counts update directly on the cells. When omitted,
   * falls back to executing each code cell's source against `kernel()`.
   */
  runCells?(indices: number[], signal?: AbortSignal): Promise<RunCellsResult>;
  /**
   * Restart the kernel, then run every cell in order through the UI, stopping
   * at the first error (#1150). Rejects when the restart fails; the cells
   * don't run then. When omitted, `notebook_run_all` restarts `kernel()` and
   * runs each code cell's source against it.
   */
  restartAndRunAll?(signal?: AbortSignal): Promise<RunCellsResult>;
  /**
   * The open notebook as one self-contained web page, made by the server from
   * the saved file after saving unsaved edits (#1150), as Publish as Web Page
   * does. Absent on backends that can't publish (only a Ganymede server can).
   */
  publishPage?(options: {
    code: 'folded' | 'shown' | 'hidden';
    byline: string;
    copy: boolean;
  }): Promise<string>;
  /**
   * Optional proposal gate for `notebook_edit` (#249). When supplied, edits
   * wait for user Accept / Reject before mutating the notebook; when omitted,
   * edits apply immediately.
   */
  proposeEdit?(edit: ProposedEditRequest, signal?: AbortSignal): Promise<EditDecision>;
  /** Optional notification after a cell edit commits, so UIs can refresh attribution marks. */
  onNotebookMutated?(): void;
  /**
   * The kernel's language service for the code tools (#1151): type checks and
   * go-to-definition for a TypeScript or JavaScript cdp-kernel notebook.
   * Returns undefined when the open notebook's kernel isn't one the app
   * serves those for, so `code_check` and `code_definition` fail with what
   * the kernel needs rather than guess.
   */
  languageService?(): AgentLanguageService | undefined;
  /**
   * Runs one read-only SQL statement on a fresh in-app DuckDB session, with
   * the files it names read from the workspace relative to the open
   * notebook's folder (#1157). `'unavailable'` when DuckDB can't run here
   * (offline before its files were cached, or no workspace file access).
   * Rejects with what to tell the agent when the statement is refused, a
   * file can't be read, or DuckDB reports an error.
   */
  dataQuery?(
    sql: string,
    options: { maxRows: number; signal?: AbortSignal },
  ): Promise<DataQueryResult | 'unavailable'>;
}

/** Return value accepted from an `Approve` callback (boolean kept for compatibility). */
export type ApproveResult = boolean | ApprovalDecision;

/**
 * Asked before a tool that runs code, runs shell commands, or writes workspace
 * files. Resolves true / `'allow_once'` / `'allow_session'` to run it. Runs
 * before the call's intent is stored, so after a crash the question is asked
 * again.
 */
export type Approve = (
  call: {
    name: string;
    arguments: Record<string, unknown>;
    scope?: ApprovalScope;
    safetyValve?: SafetyValveNotice;
  },
  signal?: AbortSignal,
) => Promise<ApproveResult>;

export interface NotebookExtensionOptions {
  /** Scoped approval mode and safety-valve state (#1121). */
  approvalPolicy?: ApprovalPolicy;
  /** Optional callback whenever `approvalPolicy` state changes (e.g., auto-run count). */
  onPolicyChange?(): void;
  /** Default shell timeout in ms (override in tests). */
  shellTimeoutMs?: number;
  /** The bundled API reference pages (#1158); the app passes `virtual:reference-docs`. */
  reference?: readonly ReferencePage[];
}

/** Tools that execute code, run cells, run shell commands, or write workspace files and so need approval. */
export const RUNS_CODE: ReadonlySet<string> = new Set([
  'kernel_execute',
  'notebook_run_cells',
  'notebook_run_all',
  'notebook_publish',
  'shell_run',
  'file_write',
]);

const MAX_FILE_CHARS = 64 * 1024;
const MAX_LIST_ENTRIES = 200;
const MAX_RUN_CELLS = 200;
const DEFAULT_SHELL_TIMEOUT_MS = 30_000;
const MAX_SHELL_TIMEOUT_MS = 120_000;

/**
 * The open notebook's kernel language, for highlighting `kernel_execute`
 * code in tool cards (#1139): `metadata.language_info.name`, else
 * `metadata.kernelspec.language`, lowercased. Undefined when neither names
 * one, which leaves the card's code plain.
 */
export function notebookKernelLanguage(
  metadata:
    | {
        language_info?: { name?: unknown } | undefined;
        // `name` is here only so nbformat's kernelspec type is assignable;
        // kernelspecs may also carry a `language` the TS type omits.
        kernelspec?: { name?: unknown; language?: unknown } | undefined;
      }
    | undefined,
): string | undefined {
  const name = metadata?.language_info?.name;
  const fallback = metadata?.kernelspec?.language;
  const language =
    typeof name === 'string' ? name : typeof fallback === 'string' ? fallback : undefined;
  const normalized = language?.trim().toLowerCase();
  return normalized ? normalized : undefined;
}

/**
 * `notebookKernelLanguage` for a live shared notebook. Reads the two keys,
 * not `.metadata`: on a YNotebook that getter deep-copies the whole map.
 */
export function sharedNotebookKernelLanguage(
  notebook: ISharedNotebook | undefined,
): string | undefined {
  return notebook
    ? notebookKernelLanguage({
        language_info: notebook.getMetadata('language_info') as { name?: unknown } | undefined,
        kernelspec: notebook.getMetadata('kernelspec') as { language?: unknown } | undefined,
      })
    : undefined;
}

/** How long `kernel_execute` waits for a kernel_info reply before using the notebook's metadata. */
export const KERNEL_INFO_WAIT_MS = 2000;

/**
 * The running kernel's language from its kernel_info reply, normalized like
 * `notebookKernelLanguage`. Undefined when the reply names none or fails, and
 * when it hasn't come within `timeoutMs` or the call is aborted first:
 * `kernel.info` stays pending until a starting kernel answers and never
 * rejects when a kernel dies, so it must not hold up a run or Stop.
 */
export async function runningKernelLanguage(
  kernel: Kernel.IKernelConnection,
  signal?: AbortSignal,
  timeoutMs: number = KERNEL_INFO_WAIT_MS,
): Promise<string | undefined> {
  if (signal?.aborted) return undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let onAbort: (() => void) | undefined;
  const giveUp = new Promise<undefined>(resolve => {
    timer = setTimeout(() => resolve(undefined), timeoutMs);
    if (signal) {
      onAbort = () => resolve(undefined);
      signal.addEventListener('abort', onAbort, { once: true });
    }
  });
  try {
    const info = await Promise.race([kernel.info, giveUp]);
    return notebookKernelLanguage({
      language_info: info?.language_info as { name?: unknown } | undefined,
    });
  } catch {
    return undefined;
  } finally {
    clearTimeout(timer);
    if (onAbort) signal?.removeEventListener('abort', onAbort);
  }
}

/**
 * A `kernel_execute` result with the kernel language it ran in as `details`
 * (#1146). Pi Durable stores `details` with the result for UIs and doesn't
 * send it to the model.
 */
function withKernelLanguage<T extends object>(
  result: T,
  kernelLanguage: string | undefined,
): T | (T & { details: { kernelLanguage: string } }) {
  return kernelLanguage ? { ...result, details: { kernelLanguage } } : result;
}

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

function normalizeServerPath(raw: string | undefined): string {
  if (!raw) return '';
  return raw
    .trim()
    .replace(/^\/+|\/+$/g, '')
    .split('/')
    .filter(Boolean)
    .join('/');
}

function normalizeRoot(root: string): { ok: true; path: string } | { ok: false; error: string } {
  const trimmed = root.trim();
  if (!trimmed) return { ok: true, path: '' };
  if (trimmed.includes('\0') || trimmed.includes('\\')) {
    return { ok: false, error: 'Workspace root is invalid.' };
  }
  const parts: string[] = [];
  for (const segment of trimmed.split('/')) {
    if (segment === '' || segment === '.') continue;
    if (segment === '..') {
      return { ok: false, error: 'Workspace root cannot contain "..".' };
    }
    parts.push(segment);
  }
  return { ok: true, path: parts.join('/') };
}

/**
 * Validates and normalizes a workspace-relative path for Contents API calls.
 * Rejects path traversal (`..`), absolute paths (`/`, `~`, Windows drive),
 * backslashes, and null bytes. When `options.root` is non-empty, confines the
 * resulting server path strictly underneath that folder; when `options.root`
 * is `null`, refuses file access (e.g. a Mac `/` server with no active folder).
 */
export function resolveWorkspacePath(
  raw: string | undefined,
  options: { allowEmpty?: boolean; root?: string | null } = {},
): { ok: true; path: string } | { ok: false; error: string } {
  if (options.root === null) {
    return {
      ok: false,
      error: 'Workspace file access is unavailable until a folder or notebook is open.',
    };
  }
  const base = normalizeRoot(options.root ?? '');
  if (!base.ok) return base;

  const input = (raw ?? '').trim();
  if (input.includes('\0')) {
    return { ok: false, error: 'Path contains an invalid null character.' };
  }
  if (input.includes('\\')) {
    return { ok: false, error: 'Use forward slashes ("/") in workspace paths.' };
  }
  if (input.startsWith('/') || input.startsWith('~') || /^[A-Za-z]:/.test(input)) {
    return {
      ok: false,
      error: 'Absolute paths are not allowed; use a path relative to the workspace.',
    };
  }
  const parts: string[] = [];
  for (const segment of input.split('/')) {
    if (segment === '' || segment === '.') continue;
    if (segment === '..') {
      return { ok: false, error: 'Path traversal ("..") outside the workspace is not allowed.' };
    }
    parts.push(segment);
  }
  const relative = parts.join('/');
  if (!relative && !options.allowEmpty) {
    return { ok: false, error: 'Path must name a file inside the workspace.' };
  }
  if (!base.path) {
    return { ok: true, path: relative };
  }
  const combined = relative ? `${base.path}/${relative}` : base.path;
  if (combined !== base.path && !combined.startsWith(`${base.path}/`)) {
    return { ok: false, error: 'Path escapes the active workspace root.' };
  }
  return { ok: true, path: combined };
}

function displayWorkspacePath(resolvedPath: string, root: string | null | undefined): string {
  if (root === null) return '';
  const clean = normalizeServerPath(resolvedPath);
  if (!clean) return '';
  if (!root) return clean;
  const normalized = normalizeRoot(root);
  if (!normalized.ok || !normalized.path) return clean;
  if (clean === normalized.path) return '';
  if (clean.startsWith(`${normalized.path}/`)) {
    return clean.slice(normalized.path.length + 1);
  }
  return '';
}

function isOpenNotebookPath(resolvedPath: string, notebookPath: string | undefined): boolean {
  const open = normalizeServerPath(notebookPath);
  return !!open && resolvedPath === open;
}

function formatSize(bytes: number | undefined): string {
  if (typeof bytes !== 'number' || !Number.isFinite(bytes) || bytes < 0) return '';
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

/** One output, as text the model can read. Rich outputs are named, not inlined. */
export function outputText(output: Record<string, unknown>): string {
  switch (output.output_type) {
    case 'stream':
      return joinSource(output.text);
    case 'error':
      return `${String(output.ename)}: ${String(output.evalue)}`;
    case 'execute_result':
    case 'display_data': {
      const data = (output.data ?? {}) as Record<string, unknown>;
      if ('text/plain' in data) return joinSource(data['text/plain']);
      return `[${Object.keys(data).join(', ')}]`;
    }
    default:
      return '';
  }
}

function joinSource(value: unknown): string {
  return Array.isArray(value) ? value.join('') : String(value ?? '');
}

/** `notebook_read` pages stay under this many UTF-8 bytes and lines, below pi-durable's output limits. */
export const READ_PAGE_BYTES = 48 * 1024;
export const READ_PAGE_LINES = 1500;
/**
 * One cell's source is shown up to this many characters and lines, each
 * output up to these, and at most `READ_CELL_OUTPUTS` outputs a cell (the
 * first ones and the last, where an error usually is). So one cell always
 * fits in a page: 10,000 UTF-16 units are at most 30 KB of UTF-8, and four
 * outputs at most 12 KB.
 */
export const READ_SOURCE_CHARS = 10_000;
export const READ_SOURCE_LINES = 1000;
export const READ_OUTPUT_CHARS = 1000;
export const READ_OUTPUT_LINES = 20;
export const READ_CELL_OUTPUTS = 4;

const utf8 = new TextEncoder();

function lineCount(text: string): number {
  let n = 1;
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) n++;
  return n;
}

/** `text` cut to `chars` characters and `lines` lines, with a note on what was left out. */
function clipText(text: string, chars: number, lines: number, what: string): string {
  let cut = text.length > chars ? chars : text.length;
  let seen = 1;
  for (let i = 0; i < cut; i++) {
    if (text.charCodeAt(i) === 10 && ++seen > lines) {
      cut = i;
      break;
    }
  }
  if (cut >= text.length) return text;
  // Don't split a surrogate pair.
  const code = text.charCodeAt(cut - 1);
  if (cut > 0 && code >= 0xd800 && code <= 0xdbff) cut--;
  return `${text.slice(0, cut)}\n[... ${text.length - cut} more characters of ${what}]`;
}

function describeCell(cell: ISharedNotebook['cells'][number], index: number): string {
  const json = cell.toJSON();
  const execMeta =
    cell.cell_type === 'code'
      ? typeof json.execution_count === 'number'
        ? `, [${json.execution_count}]`
        : ', unrun'
      : '';
  // A helper cell's source is folded behind its outputs in the apps (#1150),
  // so say so rather than leave the agent guessing why it looks empty.
  const collapsed = cell.cell_type === 'code' && isCellCollapsed(cell) ? ', collapsed' : '';
  const head = `--- cell ${index} (${cell.cell_type}${execMeta}${collapsed}) ---`;
  const shown = clipText(cell.getSource(), READ_SOURCE_CHARS, READ_SOURCE_LINES, 'source');
  const all =
    cell.cell_type === 'code'
      ? ((json.outputs as Record<string, unknown>[] | undefined) ?? [])
          .map(o => outputText(o).replace(/\n$/, ''))
          // Filter after the trim, so an output that is only a newline isn't a blank line.
          .filter(Boolean)
          .map(o => clipText(o, READ_OUTPUT_CHARS, READ_OUTPUT_LINES, 'output'))
      : [];
  const kept =
    all.length > READ_CELL_OUTPUTS
      ? [
          ...all.slice(0, READ_CELL_OUTPUTS - 1),
          `[... ${all.length - READ_CELL_OUTPUTS} more outputs]`,
          all[all.length - 1]!,
        ]
      : all;
  return [head, shown, kept.length ? `[output]\n${kept.join('\n')}` : '']
    .filter(Boolean)
    .join('\n');
}

/**
 * The notebook from cell `start`, as many whole cells as fit in one page
 * (at least one), with a first line that says which cells it shows and a
 * last line that says how to read the rest (#1133).
 */
export function describeNotebook(notebook: ISharedNotebook, start = 0): string {
  const total = notebook.cells.length;
  if (total === 0) return 'The notebook has no cells.';
  const has = `The notebook has ${total} cell${total === 1 ? '' : 's'}`;
  const span = (a: number, b: number) => (a === b ? `cell ${a}` : `cells ${a} to ${b}`);
  if (start >= total) return `${has} (${span(0, total - 1)}); there is no cell ${start}.`;
  // Room for the first and last lines.
  let bytes = 256;
  let lines = 2;
  const parts: string[] = [];
  let end = start;
  for (; end < total; end++) {
    const part = describeCell(notebook.cells[end]!, end);
    const partBytes = utf8.encode(part).length + 1;
    const partLines = lineCount(part);
    if (
      parts.length > 0 &&
      (bytes + partBytes > READ_PAGE_BYTES || lines + partLines > READ_PAGE_LINES)
    ) {
      break;
    }
    parts.push(part);
    bytes += partBytes;
    lines += partLines;
  }
  const first =
    start === 0 && end === total ? `${has}.` : `${has}; this shows ${span(start, end - 1)}.`;
  const last =
    end < total
      ? `[Not shown: ${span(end, total - 1)}. Call notebook_read with start: ${end} to read on.]`
      : '';
  return [first, ...parts, last].filter(Boolean).join('\n');
}

/** Validates requested cell indices for `notebook_run_cells`. */
export function validateCellIndices(
  raw: unknown,
  cellCount: number,
): { ok: true; indices: number[] } | { ok: false; error: string } {
  if (!Array.isArray(raw) || raw.length === 0) {
    return { ok: false, error: 'Specify at least one cell index to run.' };
  }
  if (raw.length > MAX_RUN_CELLS) {
    return { ok: false, error: `Cannot run more than ${MAX_RUN_CELLS} cells in a single call.` };
  }
  const indices: number[] = [];
  for (const item of raw) {
    if (typeof item !== 'number' || !Number.isInteger(item) || item < 0) {
      return { ok: false, error: `Invalid cell index: ${String(item)}.` };
    }
    if (item >= cellCount) {
      return { ok: false, error: `No cell ${item} (${cellCount} cells).` };
    }
    indices.push(item);
  }
  return { ok: true, indices };
}

/** Formats a concise preview of the cells `notebook_run_cells` will run for approval cards. */
export function formatRunCellsSummary(
  notebook: ISharedNotebook | undefined,
  indices: readonly number[],
): string {
  const header = indices.length === 1 ? `Cell ${indices[0]}` : `Cells ${indices.join(', ')}`;
  if (!notebook) return header;
  const blocks = indices.map(idx => {
    const cell = notebook.cells[idx];
    if (!cell) return `--- cell ${idx} ---`;
    return `--- cell ${idx} (${cell.cell_type}) ---\n${cell.getSource()}`;
  });
  return clip(`${header}:\n${blocks.join('\n')}`, 2000);
}

function formatRunCellsOutput(result: RunCellsResult): string {
  const sections = result.results.map(item => {
    const status = item.ok ? 'ok' : 'error';
    const body = item.output.trim() ? item.output : '(no output)';
    return `--- cell ${item.index} (${status}) ---\n${body}`;
  });
  if (result.error) sections.push(result.error);
  return clip(sections.join('\n')) || (result.ok ? '(no output)' : 'Cell execution failed.');
}

function markAgentCell(cell: unknown): void {
  const maybe = cell as { setMetadata?: (key: string, value: unknown) => void } | undefined;
  maybe?.setMetadata?.(AGENT_CELL_METADATA_KEY, true);
}

/** The value type of a shared cell's metadata, for `setMetadata`. */
type CellMetadataValue = Parameters<ISharedNotebook['cells'][number]['setMetadata']>[1];
type CellMetadataMap = { [key: string]: CellMetadataValue };

/**
 * Folds a code cell's source behind its outputs, or unfolds it (#1150), as
 * JupyterLab's own collapse does: `metadata.jupyter.source_hidden`. Other
 * keys under `jupyter` stay; unfolding that leaves the map empty removes it.
 */
function setCellCollapsed(cell: ISharedNotebook['cells'][number], collapsed: boolean): void {
  const jupyter = (cell.getMetadata('jupyter') ?? {}) as CellMetadataMap;
  if (collapsed) {
    cell.setMetadata('jupyter', { ...jupyter, source_hidden: true } as CellMetadataMap);
    return;
  }
  if (!('source_hidden' in jupyter)) return;
  const { source_hidden: _hidden, ...rest } = jupyter;
  if (Object.keys(rest).length === 0) cell.deleteMetadata('jupyter');
  else cell.setMetadata('jupyter', rest as CellMetadataMap);
}

/** Whether a code cell's source is folded (#1150). */
function isCellCollapsed(cell: ISharedNotebook['cells'][number]): boolean {
  const jupyter = cell.getMetadata('jupyter') as { source_hidden?: unknown } | undefined;
  return jupyter?.source_hidden === true;
}

/** The date as `defaultByline` in `src/lib/publish.ts` writes it: `3 December 2026`. */
export function defaultByline(date = new Date()): string {
  const month = date.toLocaleString('en', { month: 'long' });
  return `${date.getDate()} ${month} ${date.getFullYear()}`;
}

/** `dir/My notebook.ipynb` → `My notebook.html`, as `pageName` in `src/lib/publish.ts`. */
export function publishedPageName(path: string): string {
  const base = path.split('/').pop() ?? path;
  return `${base.replace(/\.ipynb$/i, '')}.html`;
}

/**
 * Where `notebook_publish` writes the page for `notebookPath`: a `published`
 * folder beside the notebook, resolved through the same workspace check
 * `file_write` uses, so it can't land outside the workspace. `path` is the
 * resolved path, `shown` the workspace-relative one the approval card and
 * result show. Undefined when it would fall outside the workspace.
 */
export function publishedPagePath(
  notebookPath: string,
  root: string | null | undefined,
): { path: string; shown: string } | undefined {
  const relative = displayWorkspacePath(notebookPath, root);
  if (!relative) return undefined;
  const folder = relative.includes('/') ? relative.slice(0, relative.lastIndexOf('/')) : '';
  const pageRelative = [folder, 'published', publishedPageName(notebookPath)]
    .filter(Boolean)
    .join('/');
  const resolved = resolveWorkspacePath(pageRelative, { root });
  const shown = resolved.ok ? displayWorkspacePath(resolved.path, root) : '';
  if (!resolved.ok || !shown) return undefined;
  return { path: resolved.path, shown };
}

/**
 * Runs `indices` on `kernel` in order, stopping at the first error. The
 * fallback both `notebook_run_cells` and `notebook_run_all` use when the UI
 * supplies no batched runner.
 */
async function runCellsWithKernel(
  target: NotebookTarget,
  notebook: ISharedNotebook,
  kernel: Kernel.IKernelConnection,
  indices: readonly number[],
  signal: AbortSignal | undefined,
): Promise<RunCellsResult> {
  const results: CellRunResult[] = [];
  let allOk = true;
  let runError: string | undefined;

  for (const idx of indices) {
    if (signal?.aborted) {
      allOk = false;
      runError = 'Execution aborted.';
      break;
    }
    const currentNotebook = target.notebook();
    if (!currentNotebook || currentNotebook !== notebook) {
      allOk = false;
      runError = 'The notebook changed or was closed during execution.';
      break;
    }
    if (target.readOnly?.()) {
      allOk = false;
      runError = 'This notebook became read-only; running cells stopped.';
      break;
    }
    const cell = currentNotebook.cells[idx];
    if (!cell) {
      allOk = false;
      runError = `No cell ${idx} (${currentNotebook.cells.length} cells).`;
      break;
    }
    const cellType =
      cell.cell_type === 'markdown' || cell.cell_type === 'raw' ? cell.cell_type : 'code';
    if (cellType !== 'code') {
      results.push({ index: idx, cellType, ok: true, output: `(${cellType} cell)` });
      continue;
    }
    const exec = await execute(kernel, cell.getSource(), signal);
    const cellOk = exec.ok && !signal?.aborted;
    results.push({ index: idx, cellType: 'code', ok: cellOk, output: exec.text });
    if (!cellOk) {
      allOk = false;
      if (signal?.aborted) runError = 'Execution aborted.';
      break;
    }
  }

  return { ok: allOk, results, ...(runError ? { error: runError } : {}) };
}

/**
 * Writes `content` as a text file through the Contents API: `file_write`'s
 * text branch, shared with `notebook_publish` (#1150).
 */
async function saveTextFile(
  contents: Contents.IManager,
  path: string,
  content: string,
): Promise<void> {
  await contents.save(path, { type: 'file', format: 'text', content });
}

/**
 * Makes sure `path` exists as a folder before a file goes into it (#1150):
 * `notebook_publish` writes into `published/`, which is usually not there
 * yet. The Contents API has no mkdir, so make one with `newUntitled` and
 * rename it. Some backends make the folder on save instead; the save's own
 * error says when neither worked.
 */
async function ensureFolder(contents: Contents.IManager, path: string): Promise<void> {
  try {
    const model = await contents.get(path, { type: 'directory', content: false });
    if (model.type === 'directory') return;
  } catch {
    // Not there yet: make it below.
  }
  try {
    const parent = path.includes('/') ? path.slice(0, path.lastIndexOf('/')) : '';
    const created = await contents.newUntitled({ path: parent, type: 'directory' });
    try {
      await contents.rename(created.path, path);
    } catch (err) {
      // Don't leave an "Untitled Folder" behind.
      await contents.delete(created.path).catch(() => undefined);
      throw err;
    }
  } catch {
    // Let the save that follows report what went wrong.
  }
}

/** Runs `code` and collects what the kernel prints, as a person would see it. */
export async function execute(
  kernel: Kernel.IKernelConnection,
  code: string,
  signal?: AbortSignal,
): Promise<{ ok: boolean; text: string }> {
  if (signal?.aborted) {
    return { ok: false, text: 'Execution aborted.' };
  }
  const parts: string[] = [];
  const future = kernel.requestExecute({ code, store_history: false, stop_on_error: true });
  future.onIOPub = (msg: KernelMessage.IIOPubMessage) => {
    const type = msg.header.msg_type;
    if (
      type === 'stream' ||
      type === 'error' ||
      type === 'execute_result' ||
      type === 'display_data'
    ) {
      parts.push(outputText({ output_type: type, ...(msg.content as Record<string, unknown>) }));
    }
  };
  if (!signal) {
    const reply = await future.done;
    return { ok: reply.content.status === 'ok', text: parts.join('') };
  }
  let onAbort: (() => void) | undefined;
  const aborted = new Promise<never>((_resolve, reject) => {
    onAbort = () => {
      void kernel.interrupt?.().catch(() => {});
      reject(new Error('Execution aborted.'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
  });
  try {
    const reply = await Promise.race([future.done, aborted]);
    return { ok: reply.content.status === 'ok', text: parts.join('') };
  } catch (err) {
    return { ok: false, text: parts.join('') || errorMessage(err) };
  } finally {
    if (onAbort) signal.removeEventListener('abort', onAbort);
  }
}

export interface ShellRunOptions {
  cwd?: string;
  timeoutMs?: number;
  signal?: AbortSignal;
}

export interface ShellRunResult {
  ok: boolean;
  exitCode?: number;
  text: string;
}

function joinServerUrl(base: string, ...parts: string[]): string {
  const normalizedBase = base.endsWith('/') ? base : `${base}/`;
  const suffix = parts
    .map(p => p.replace(/^\/+|\/+$/g, ''))
    .filter(Boolean)
    .join('/');
  return normalizedBase + suffix;
}

const terminalsAvailableCache = new WeakMap<ServerConnection.ISettings, boolean>();
const terminalsProbeInFlight = new WeakMap<ServerConnection.ISettings, Promise<boolean>>();

/**
 * Probes `GET /api/terminals` directly via `ServerConnection.makeRequest`
 * instead of `@jupyterlab/services` `TerminalManager.isAvailable()` (which
 * reads `PageConfig.getOption('terminalsAvailable')`, always false in
 * ganymede-ui). Caches definitive `200` (array) and `404`/`405`/`501` answers
 * per `ServerConnection.ISettings` instance.
 */
export async function probeTerminalsAvailable(
  settings: ServerConnection.ISettings,
): Promise<boolean> {
  if (typeof settings.WebSocket !== 'function') return false;
  const cached = terminalsAvailableCache.get(settings);
  if (cached !== undefined) return cached;
  const existing = terminalsProbeInFlight.get(settings);
  if (existing) return existing;

  const probe = (async (): Promise<boolean> => {
    try {
      const res = await ServerConnection.makeRequest(
        joinServerUrl(settings.baseUrl, 'api/terminals'),
        { method: 'GET' },
        settings,
      );
      if (res.status === 404 || res.status === 405 || res.status === 501) {
        terminalsAvailableCache.set(settings, false);
        return false;
      }
      if (!res.ok) return false;
      const body: unknown = await res.json().catch(() => undefined);
      const ok = Array.isArray(body);
      if (ok) terminalsAvailableCache.set(settings, true);
      return ok;
    } catch {
      return false;
    } finally {
      terminalsProbeInFlight.delete(settings);
    }
  })();

  terminalsProbeInFlight.set(settings, probe);
  return probe;
}

async function deleteTerminal(settings: ServerConnection.ISettings, name: string): Promise<void> {
  try {
    await ServerConnection.makeRequest(
      joinServerUrl(settings.baseUrl, 'api/terminals', encodeURIComponent(name)),
      { method: 'DELETE' },
      settings,
    );
  } catch {
    // Terminal may have already exited or been removed.
  }
}

function isValidTerminalName(name: string): boolean {
  if (!name || name === '.' || name === '..') return false;
  for (let i = 0; i < name.length; i++) {
    const code = name.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return false;
    if (name[i] === '/' || name[i] === '\\') return false;
  }
  return true;
}

function terminalWebSocketUrl(settings: ServerConnection.ISettings, name: string): string {
  const wsBase = settings.wsUrl || settings.baseUrl.replace(/^http/, 'ws');
  let url = joinServerUrl(wsBase, 'terminals/websocket', encodeURIComponent(name));
  if (settings.appendToken && settings.token) {
    url += `?token=${encodeURIComponent(settings.token)}`;
  }
  return url;
}

/**
 * Runs one POSIX shell command in an ephemeral Jupyter terminal via
 * `POST /api/terminals` + `/terminals/websocket/<name>` + `DELETE /api/terminals/<name>`.
 * Requires a POSIX-compatible login shell (`sh`, `bash`, `zsh`) on the server
 * for the echo-proof start/exit marker wrapper.
 */
export async function runShellCommand(
  settings: ServerConnection.ISettings,
  command: string,
  options: ShellRunOptions = {},
): Promise<ShellRunResult> {
  if (!command.trim()) {
    return { ok: false, text: 'Shell command cannot be empty.' };
  }
  if (options.signal?.aborted) {
    return { ok: false, text: 'Shell command aborted.' };
  }
  if (typeof settings.WebSocket !== 'function') {
    return { ok: false, text: 'Shell execution is not available on this backend (no WebSocket).' };
  }

  const timeoutMs = Math.min(
    Math.max(10, options.timeoutMs ?? DEFAULT_SHELL_TIMEOUT_MS),
    MAX_SHELL_TIMEOUT_MS,
  );

  let createRes: Response;
  try {
    createRes = await ServerConnection.makeRequest(
      joinServerUrl(settings.baseUrl, 'api/terminals'),
      {
        method: 'POST',
        body: JSON.stringify(options.cwd ? { cwd: options.cwd } : {}),
        ...(options.signal ? { signal: options.signal } : {}),
      },
      settings,
    );
  } catch (err) {
    if (options.signal?.aborted) {
      return { ok: false, text: 'Shell command aborted.' };
    }
    return { ok: false, text: `Could not start terminal: ${errorMessage(err)}` };
  }

  if (createRes.status === 404 || createRes.status === 405 || createRes.status === 501) {
    terminalsAvailableCache.set(settings, false);
    return {
      ok: false,
      text: 'Shell execution is not available on this backend (no server terminal).',
    };
  }
  if (!createRes.ok) {
    return { ok: false, text: `Could not start terminal (HTTP ${createRes.status}).` };
  }

  let payload: unknown;
  try {
    payload = await createRes.json();
  } catch {
    return { ok: false, text: 'The server returned an invalid terminal response.' };
  }
  const name =
    payload && typeof payload === 'object' && 'name' in payload && typeof payload.name === 'string'
      ? payload.name
      : '';
  if (!name) {
    return { ok: false, text: 'The server did not name the new terminal.' };
  }
  if (!isValidTerminalName(name)) {
    return { ok: false, text: 'The server returned an invalid terminal name.' };
  }
  terminalsAvailableCache.set(settings, true);

  try {
    // Re-check abort immediately after creating the terminal so an already-aborted
    // call deletes the ephemeral terminal without opening the socket or running anything.
    if (options.signal?.aborted) {
      return { ok: false, text: 'Shell command aborted.' };
    }

    const token = `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 8)}`;
    const startMark = `__GN_S_${token}__`;
    const endRegex = new RegExp(`__GN_E_${token}:(\\d+)__`);

    // Split the marker literals inside single quotes so PTY echo of the typed
    // command line never matches `startMark` or `endRegex`.
    const script =
      `printf '__GN_S_''${token}__\\n'; ` +
      `{ ${command}\n}; ` +
      `printf '\\n__GN_E_''${token}:%d__\\n' "$?"\n`;

    let ws: WebSocket;
    try {
      ws = new settings.WebSocket(terminalWebSocketUrl(settings, name));
    } catch (err) {
      return { ok: false, text: `Could not open terminal WebSocket: ${errorMessage(err)}` };
    }

    return await new Promise<ShellRunResult>(resolve => {
      let raw = '';
      let timer: ReturnType<typeof setTimeout> | undefined;
      let settled = false;
      let sent = false;

      const extractBody = (clean: string, endIndex?: number): string => {
        const startIdx = clean.indexOf(startMark);
        if (startIdx < 0) return clean.trim();
        let bodyStart = startIdx + startMark.length;
        if (clean[bodyStart] === '\n') bodyStart += 1;
        const slice =
          endIndex === undefined ? clean.slice(bodyStart) : clean.slice(bodyStart, endIndex);
        return slice.replace(/\n$/, '');
      };

      const sendControlC = () => {
        if (ws.readyState !== 1) return;
        try {
          ws.send(JSON.stringify(['stdin', '\x03']));
        } catch {
          // Socket may already be closing.
        }
      };

      const finish = (result: ShellRunResult) => {
        if (settled) return;
        settled = true;
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        if (onAbort) options.signal?.removeEventListener('abort', onAbort);
        ws.onopen = null;
        ws.onmessage = null;
        ws.onerror = null;
        ws.onclose = null;
        try {
          ws.close();
        } catch {
          // Ignore close errors during teardown.
        }
        resolve(result);
      };

      const finishDisconnect = () => {
        const clean = stripAnsi(raw);
        const partial = extractBody(clean);
        finish({
          ok: false,
          text: partial ? `${partial}\n[Terminal disconnected]` : 'Terminal disconnected.',
        });
      };

      const sendScript = () => {
        if (settled || sent) return;
        sent = true;
        try {
          ws.send(JSON.stringify(['stdin', script]));
        } catch (err) {
          finish({ ok: false, text: `Could not send shell command: ${errorMessage(err)}` });
        }
      };

      const onAbort = options.signal
        ? () => {
            sendControlC();
            const clean = stripAnsi(raw);
            const partial = extractBody(clean);
            finish({
              ok: false,
              text: partial ? `${partial}\n[Command aborted]` : 'Shell command aborted.',
            });
          }
        : undefined;

      if (onAbort && options.signal) {
        options.signal.addEventListener('abort', onAbort, { once: true });
        if (options.signal.aborted) {
          onAbort();
          return;
        }
      }

      timer = setTimeout(() => {
        sendControlC();
        const clean = stripAnsi(raw);
        const partial = extractBody(clean);
        const seconds = Math.max(1, Math.round(timeoutMs / 1000));
        finish({
          ok: false,
          text: partial
            ? `${partial}\n[Timed out after ${seconds} s]`
            : `Shell command timed out after ${seconds} s.`,
        });
      }, timeoutMs);

      ws.onopen = () => {
        sendScript();
      };

      ws.onmessage = event => {
        if (settled || typeof event.data !== 'string') return;
        let frame: unknown;
        try {
          frame = JSON.parse(event.data);
        } catch {
          return;
        }
        if (!Array.isArray(frame) || typeof frame[0] !== 'string') return;
        const kind = frame[0];
        if (kind === 'disconnect') {
          finishDisconnect();
          return;
        }
        if (kind !== 'stdout') return;
        const chunk = frame
          .slice(1)
          .map(part => String(part ?? ''))
          .join('');
        if (!chunk) return;
        raw += chunk;
        const clean = stripAnsi(raw);
        const startIdx = clean.indexOf(startMark);
        if (startIdx < 0) return;
        const afterStart = clean.slice(startIdx + startMark.length);
        const match = endRegex.exec(afterStart);
        if (!match) return;
        const exitCode = Number(match[1]);
        const body = extractBody(clean, startIdx + startMark.length + match.index);
        finish({ ok: exitCode === 0, exitCode, text: body });
      };

      ws.onerror = () => {
        if (!settled && ws.readyState === 3) {
          finishDisconnect();
        }
      };

      ws.onclose = () => {
        if (!settled) {
          finishDisconnect();
        }
      };

      if (ws.readyState === 1) {
        sendScript();
      }
    });
  } finally {
    await deleteTerminal(settings, name);
  }
}

export function createNotebookExtension(
  target: NotebookTarget,
  approve: Approve,
  options: NotebookExtensionOptions = {},
): Extension {
  const policy = options.approvalPolicy ?? new ApprovalPolicy();
  const recordResult = (ok: boolean) => {
    policy.recordExecutionResult(ok);
  };

  const read = defineTool({
    name: 'notebook_read',
    description:
      'Read the open notebook: each cell with its index, type, execution status, and source, and its outputs as short text ' +
      '(images, SVG and HTML are named by type, not shown). A large notebook comes in pages: the result says ' +
      'which cells it shows, and `start` (a cell index) reads on from there.',
    parameters: obj({ start: opt(int({ minimum: 0 })) }),
    replay: 'safe',
    outputLimits: {
      maxBytes: READ_PAGE_BYTES + 1024,
      maxLines: READ_PAGE_LINES + 100,
      retain: 'head',
    },
    execute: async args => {
      const notebook = target.notebook();
      if (!notebook) return fail('No notebook is open.');
      return text(describeNotebook(notebook, args.start ?? 0));
    },
  });

  const edit = defineTool({
    name: 'notebook_edit',
    description:
      'Change the open notebook. "insert" adds a cell before `index` (use the cell count to append), ' +
      '"replace" sets the source of the cell at `index`, "delete" removes it. ' +
      "`collapse: true` hides a code cell's source behind its outputs (helper cells), `false` shows it again.",
    parameters: obj({
      op: oneOf(['insert', 'replace', 'delete']),
      index: int({ minimum: 0 }),
      cell_type: opt(oneOf(['code', 'markdown'])),
      source: opt(str()),
      collapse: opt(bool()),
    }),
    executionMode: 'sequential',
    execute: async (args, _api, context) => {
      const originalNotebook = target.notebook();
      if (!originalNotebook) return fail('No notebook is open.');
      if (target.readOnly?.()) {
        return fail('This notebook is read-only and cannot be edited.');
      }
      const count = originalNotebook.cells.length;
      if (args.op === 'insert') {
        if (args.index > count) {
          return fail(`index ${args.index} is past the end (${count} cells).`);
        }
      } else if (args.index >= count) {
        return fail(`No cell ${args.index} (${count} cells).`);
      }

      const existing = args.op === 'insert' ? undefined : originalNotebook.cells[args.index];
      const existingId = existing?.id;
      const cellType: 'code' | 'markdown' =
        args.op === 'insert'
          ? (args.cell_type ?? 'code')
          : existing?.cell_type === 'markdown'
            ? 'markdown'
            : 'code';
      const collapse = args.collapse;
      if (collapse !== undefined && args.op === 'delete') {
        return fail('collapse does not apply to delete.');
      }
      if (
        collapse !== undefined &&
        (cellType === 'markdown' || (existing && existing.cell_type !== 'code'))
      ) {
        return fail('collapse applies only to code cells.');
      }
      // `collapse` alone keeps a replaced cell's source: the edit folds or
      // unfolds what is there, it doesn't empty the cell.
      const keepsSource =
        args.op === 'replace' && args.source === undefined && collapse !== undefined;
      const nextSource = keepsSource ? (existing?.getSource() ?? '') : (args.source ?? '');

      let notebook = originalNotebook;
      if (target.proposeEdit) {
        const proposal: ProposedEditRequest = {
          op: args.op,
          index: args.index,
          ...(existingId ? { cellId: existingId } : {}),
          cellType,
          ...(existing ? { originalSource: existing.getSource() } : {}),
          ...(args.op !== 'delete' ? { proposedSource: nextSource } : {}),
          ...(collapse !== undefined ? { collapse } : {}),
        };
        const decision = await target.proposeEdit(proposal, context.abortSignal);
        if (decision === 'reject') {
          return fail('The person rejected this proposed notebook edit.');
        }
        const current = target.notebook();
        if (!current || current !== originalNotebook) {
          return fail('The notebook changed or was closed before the edit could be applied.');
        }
        if (target.readOnly?.()) {
          return fail('This notebook is read-only and cannot be edited.');
        }
        notebook = current;
      }

      const collapseNote = collapse === undefined ? '' : collapse ? ' (collapsed)' : ' (expanded)';

      if (args.op === 'insert') {
        const insertAt = Math.min(args.index, notebook.cells.length);
        const created = notebook.insertCell(insertAt, {
          cell_type: cellType,
          source: nextSource,
          metadata: { [AGENT_CELL_METADATA_KEY]: true },
        });
        markAgentCell(created);
        if (collapse !== undefined) setCellCollapsed(created, collapse);
        target.onNotebookMutated?.();
        return text(`Inserted a ${cellType} cell at ${insertAt}.${collapseNote}`);
      }

      // Resolve by id so shifts during review still target the right cell,
      // and never silently fall back to `args.index` if that cell was deleted.
      let targetIndex = args.index;
      if (existingId) {
        const byId = notebook.cells.findIndex(c => c.id === existingId);
        if (byId < 0) {
          return fail('The target cell no longer exists.');
        }
        targetIndex = byId;
      } else if (targetIndex >= notebook.cells.length) {
        return fail(`No cell ${args.index} (${notebook.cells.length} cells).`);
      }

      if (args.op === 'replace') {
        const cell = notebook.cells[targetIndex]!;
        // A fold alone leaves the source as it is now, with any edit the
        // person made while the proposal was up.
        if (!keepsSource) cell.setSource(nextSource);
        if (collapse !== undefined) setCellCollapsed(cell, collapse);
        markAgentCell(cell);
        target.onNotebookMutated?.();
        return text(`Replaced the source of cell ${targetIndex}.${collapseNote}`);
      }

      notebook.deleteCell(targetIndex);
      target.onNotebookMutated?.();
      return text(`Deleted cell ${targetIndex}.`);
    },
  });

  const runCells = defineTool({
    name: 'notebook_run_cells',
    description:
      'Run one or more existing cells of the open notebook in order, updating their outputs and ' +
      'execution counts in the notebook, and return their text outputs. Stops on the first error. ' +
      'Prefer this over kernel_execute whenever running cells that already exist in the notebook.',
    parameters: obj({
      indices: arr(int({ minimum: 0 })),
    }),
    executionMode: 'sequential',
    execute: async (args, _api, context) => {
      const notebook = target.notebook();
      if (!notebook) return fail('No notebook is open.');
      if (target.readOnly?.()) {
        return fail('This notebook is read-only; running cells is disabled.');
      }
      const valid = validateCellIndices(args.indices, notebook.cells.length);
      if (!valid.ok) return fail(valid.error);

      if (target.runCells) {
        try {
          const result = await target.runCells(valid.indices, context.abortSignal);
          recordResult(result.ok);
          const summary = formatRunCellsOutput(result);
          return result.ok ? text(summary) : fail(summary);
        } catch (err) {
          recordResult(false);
          return fail(`Cell execution failed: ${errorMessage(err)}`);
        }
      }

      const needsKernel = valid.indices.some(idx => notebook.cells[idx]?.cell_type === 'code');
      const kernel = target.kernel();
      if (needsKernel && !kernel) {
        recordResult(false);
        return fail('The notebook has no running kernel.');
      }

      const result = await runCellsWithKernel(
        target,
        notebook,
        kernel!,
        valid.indices,
        context.abortSignal,
      );
      recordResult(result.ok);
      const summary = formatRunCellsOutput(result);
      return result.ok ? text(summary) : fail(summary);
    },
  });

  const runAll = defineTool({
    name: 'notebook_run_all',
    description:
      "Restart the open notebook's kernel and run every cell in order, top to bottom, updating " +
      'outputs in the notebook. Stops at the first error and reports it. Restarting clears every ' +
      'variable. Use it to check that the notebook reproduces from a clean start.',
    parameters: obj({}),
    executionMode: 'sequential',
    execute: async (_args, _api, context) => {
      const notebook = target.notebook();
      if (!notebook) return fail('No notebook is open.');
      if (target.readOnly?.()) {
        recordResult(false);
        return fail('This notebook is read-only; running cells is disabled.');
      }
      if (notebook.cells.length === 0) {
        recordResult(false);
        return fail('The notebook has no cells.');
      }

      let result: RunCellsResult;
      if (target.restartAndRunAll) {
        try {
          result = await target.restartAndRunAll(context.abortSignal);
        } catch (err) {
          recordResult(false);
          return fail(`Could not restart the kernel and run all cells: ${errorMessage(err)}`);
        }
      } else {
        const kernel = target.kernel();
        if (!kernel) {
          recordResult(false);
          return fail('The notebook has no running kernel.');
        }
        try {
          // Stop ends the wait on a restart that never settles.
          await new Promise<void>((resolve, reject) => {
            const signal = context.abortSignal;
            if (signal?.aborted) {
              reject(new Error('Execution aborted.'));
              return;
            }
            const onAbort = () => reject(new Error('Execution aborted.'));
            signal?.addEventListener('abort', onAbort, { once: true });
            kernel
              .restart()
              .then(resolve, reject)
              .finally(() => {
                signal?.removeEventListener('abort', onAbort);
              });
          });
        } catch (err) {
          recordResult(false);
          return fail(`Could not restart the kernel and run all cells: ${errorMessage(err)}`);
        }
        const restarted = target.kernel() ?? kernel;
        const indices = notebook.cells.map((_cell, idx) => idx);
        result = {
          ...(await runCellsWithKernel(target, notebook, restarted, indices, context.abortSignal)),
          restarted: true,
        };
      }

      recordResult(result.ok);
      // Only when it did: the pane can refuse before restarting (Journal view, away).
      const summary = `${result.restarted ? 'Restarted the kernel. ' : ''}${formatRunCellsOutput(result)}`;
      return result.ok ? text(summary) : fail(summary);
    },
  });

  const publish = defineTool({
    name: 'notebook_publish',
    description:
      'Publish the open notebook as one self-contained web page, written beside it as ' +
      'published/<name>.html. code: folded (default), shown or hidden. Saves unsaved edits first. ' +
      'Only on a Ganymede server.',
    parameters: obj({
      code: opt(oneOf(['folded', 'shown', 'hidden'])),
      byline: opt(str()),
    }),
    executionMode: 'sequential',
    execute: async args => {
      const notebookPath = target.notebookPath?.();
      if (!target.notebook()) return fail('No notebook is open.');
      if (!target.publishPage) {
        recordResult(false);
        return fail(
          "Publishing needs a Ganymede server; this notebook's backend can't make the page.",
        );
      }
      const contents = target.contents?.();
      const root = target.workspaceRoot?.();
      if (!contents || root === null) {
        recordResult(false);
        return fail('Workspace file access is not available.');
      }
      if (!notebookPath) {
        recordResult(false);
        return fail('The notebook has no saved path to publish beside.');
      }
      // A read-only notebook can publish: it has no unsaved edits to save.
      const page = publishedPagePath(notebookPath, root);
      if (!page) {
        recordResult(false);
        return fail('The page would fall outside the workspace, so it is not written.');
      }
      const { path: pagePath, shown } = page;
      const code = args.code ?? 'folded';
      const options = {
        code,
        byline: args.byline ?? defaultByline(),
        copy: code !== 'hidden',
      };

      let html: string;
      try {
        html = await target.publishPage(options);
      } catch (err) {
        recordResult(false);
        return fail(`Could not publish: ${errorMessage(err)}`);
      }
      try {
        const pageFolder = pagePath.includes('/')
          ? pagePath.slice(0, pagePath.lastIndexOf('/'))
          : '';
        if (pageFolder) await ensureFolder(contents, pageFolder);
        await saveTextFile(contents, pagePath, html);
      } catch (err) {
        recordResult(false);
        return fail(`Could not write "${shown}": ${errorMessage(err)}`);
      }
      recordResult(true);
      return text(`Published ${shown} (code ${code}).`);
    },
  });

  const run = defineTool({
    name: 'kernel_execute',
    description:
      "Run ad-hoc code in the open notebook's kernel and return what it printed (without creating " +
      'or updating notebook cell outputs). Prefer notebook_run_cells when running existing cells. ' +
      'State persists between calls, as in the notebook.',
    parameters: obj({ code: str() }),
    executionMode: 'sequential',
    execute: async (args, _api, context) => {
      if (target.readOnly?.()) {
        return withKernelLanguage(
          fail('This notebook is read-only; kernel execution is disabled.'),
          sharedNotebookKernelLanguage(target.notebook()),
        );
      }
      const kernel = target.kernel();
      if (!kernel) {
        recordResult(false);
        return withKernelLanguage(
          fail('The notebook has no running kernel.'),
          sharedNotebookKernelLanguage(target.notebook()),
        );
      }
      // The language of the kernel the code runs on, so the card keeps that
      // highlighting after the notebook's kernel changes (#1146). The
      // notebook's metadata catches up with a kernel switch only after the
      // new kernel answers, so it is the fallback. The wait for the kernel's
      // reply gives up on Stop or after KERNEL_INFO_WAIT_MS.
      const kernelLanguage =
        (await runningKernelLanguage(kernel, context.abortSignal)) ??
        sharedNotebookKernelLanguage(target.notebook());
      const result = await execute(kernel, args.code, context.abortSignal);
      recordResult(result.ok);
      return withKernelLanguage(
        result.ok ? text(clip(result.text) || '(no output)') : fail(clip(result.text)),
        kernelLanguage,
      );
    },
  });

  const fileList = defineTool({
    name: 'file_list',
    description:
      'List files and folders in the workspace. Pass a path relative to the workspace root (empty string for root).',
    parameters: obj({ path: opt(str()) }),
    replay: 'safe',
    execute: async args => {
      const contents = target.contents?.();
      if (!contents) return fail('Workspace file access is not available.');
      const root = target.workspaceRoot?.();
      const resolved = resolveWorkspacePath(args.path, { allowEmpty: true, root });
      if (!resolved.ok) return fail(resolved.error);
      const shown = displayWorkspacePath(resolved.path, root);
      try {
        const model = await contents.get(resolved.path, { type: 'directory', content: true });
        if (model.type !== 'directory' || !Array.isArray(model.content)) {
          return fail(`"${shown || '/'}" is not a directory.`);
        }
        const entries = (model.content as Contents.IModel[]).slice().sort((a, b) => {
          if (a.type === 'directory' && b.type !== 'directory') return -1;
          if (a.type !== 'directory' && b.type === 'directory') return 1;
          return a.name.localeCompare(b.name);
        });
        if (entries.length === 0) {
          return text(`Directory "${shown || '/'}" is empty.`);
        }
        const lines = entries.slice(0, MAX_LIST_ENTRIES).map(item => {
          const suffix = item.type === 'directory' ? '/' : '';
          const size = item.type === 'directory' ? '' : formatSize(item.size);
          const meta = size ? `${item.type}, ${size}` : item.type;
          return `${item.name}${suffix} (${meta})`;
        });
        const body = clip(lines.join('\n'));
        if (entries.length > MAX_LIST_ENTRIES) {
          return text(`${body}\n[... ${entries.length - MAX_LIST_ENTRIES} more entries]`);
        }
        return text(body);
      } catch (err) {
        return fail(`Could not list "${shown || '/'}": ${errorMessage(err)}`);
      }
    },
  });

  const fileRead = defineTool({
    name: 'file_read',
    description:
      'Read a text or notebook file from the workspace (clipped at 64 KB). Path is relative to the workspace root.',
    parameters: obj({ path: str() }),
    replay: 'safe',
    outputLimits: { maxBytes: MAX_FILE_CHARS + 1024, maxLines: 10_000, retain: 'head' },
    execute: async args => {
      const contents = target.contents?.();
      if (!contents) return fail('Workspace file access is not available.');
      const root = target.workspaceRoot?.();
      const resolved = resolveWorkspacePath(args.path, { root });
      if (!resolved.ok) return fail(resolved.error);
      const shown = displayWorkspacePath(resolved.path, root);
      try {
        const model = await contents.get(resolved.path, { content: true });
        if (model.type === 'directory') {
          return fail(`"${shown}" is a directory. Use file_list instead.`);
        }
        if (model.format === 'base64') {
          return fail(`"${shown}" is a binary file and cannot be read as text.`);
        }
        const raw =
          model.type === 'notebook' || model.format === 'json'
            ? JSON.stringify(model.content, null, 2)
            : typeof model.content === 'string'
              ? model.content
              : String(model.content ?? '');
        return text(clip(raw, MAX_FILE_CHARS));
      } catch (err) {
        return fail(`Could not read "${shown}": ${errorMessage(err)}`);
      }
    },
  });

  const fileWrite = defineTool({
    name: 'file_write',
    description:
      'Create or overwrite a text file in the workspace (subject to user approval). Path is relative to the workspace root. Use notebook_edit for the open notebook.',
    parameters: obj({ path: str(), content: str() }),
    executionMode: 'sequential',
    execute: async args => {
      const contents = target.contents?.();
      if (!contents) {
        recordResult(false);
        return fail('Workspace file access is not available.');
      }
      const root = target.workspaceRoot?.();
      const resolved = resolveWorkspacePath(args.path, { root });
      if (!resolved.ok) {
        recordResult(false);
        return fail(resolved.error);
      }
      if (isOpenNotebookPath(resolved.path, target.notebookPath?.())) {
        recordResult(false);
        return fail(
          'Cannot overwrite the currently open notebook with file_write. Use notebook_edit instead.',
        );
      }
      const shown = displayWorkspacePath(resolved.path, root);
      try {
        if (resolved.path.endsWith('.ipynb')) {
          let parsed: unknown;
          try {
            parsed = JSON.parse(args.content);
          } catch (err) {
            recordResult(false);
            return fail(`Invalid notebook JSON for "${shown}": ${errorMessage(err)}`);
          }
          await contents.save(resolved.path, {
            type: 'notebook',
            format: 'json',
            content: parsed,
          });
        } else {
          await saveTextFile(contents, resolved.path, args.content);
        }
        recordResult(true);
        return text(`Wrote ${args.content.length} characters to ${shown}.`);
      } catch (err) {
        recordResult(false);
        return fail(`Could not write "${shown}": ${errorMessage(err)}`);
      }
    },
  });

  const shellRun = defineTool({
    name: 'shell_run',
    description:
      'Run a POSIX shell command (sh, bash, zsh) on the Ganymede server terminal and return its output (clipped to 4000 characters). ' +
      'Unavailable on browser-only backends without a server terminal.',
    parameters: obj({
      command: str(),
      timeout_ms: opt(int({ minimum: 1000, maximum: MAX_SHELL_TIMEOUT_MS })),
    }),
    executionMode: 'sequential',
    execute: async (args, _api, context) => {
      if (!args.command.trim()) {
        recordResult(false);
        return fail('Shell command cannot be empty.');
      }
      const settings = target.serverSettings?.();
      if (!settings || !(await probeTerminalsAvailable(settings))) {
        recordResult(false);
        return fail('Shell execution is not available on this backend (no server terminal).');
      }
      try {
        const result = await runShellCommand(settings, args.command, {
          cwd: target.cwd?.(),
          timeoutMs: args.timeout_ms ?? options.shellTimeoutMs,
          signal: context.abortSignal,
        });
        recordResult(result.ok);
        const clipped = clip(result.text);
        if (result.ok) return text(clipped || '(no output)');
        const exitNote =
          result.exitCode !== undefined && result.exitCode !== 0
            ? `[exit code ${result.exitCode}]`
            : '';
        return fail([clipped, exitNote].filter(Boolean).join('\n') || 'Shell command failed.');
      } catch (err) {
        recordResult(false);
        return fail(`Shell execution failed: ${errorMessage(err)}`);
      }
    },
  });

  const skillRead = createSkillTool();
  const referenceRead = createReferenceTool(options.reference);
  const [codeCheck, codeInspect, codeComplete, codeDefinition] = createCodeTools(target);
  const dataQuery = createDataTool(target);

  return defineExtension({
    name: 'ganymede-notebook',
    tools: [
      read,
      codeCheck,
      codeInspect,
      codeComplete,
      codeDefinition,
      dataQuery,
      edit,
      runCells,
      runAll,
      publish,
      run,
      fileList,
      fileRead,
      fileWrite,
      shellRun,
      skillRead,
      referenceRead,
    ],
    sections: [
      section(
        'preamble',
        async () => {
          const root = target.workspaceRoot?.();
          const rawCwd = target.cwd?.();
          const cwd = rawCwd ? displayWorkspacePath(rawCwd, root) : '';
          const settings = target.serverSettings?.();
          const hasTerminals = settings ? await probeTerminalsAvailable(settings) : false;
          const readOnly = !!target.readOnly?.();
          const hasWorkspace = !!target.contents?.() && root !== null;
          const parts = [
            'You help with the Jupyter notebook the person has open in Ganymede.',
            'Format replies in Markdown, and label every fenced code block with its language (```ts, ```python, ```bash).',
            readOnly
              ? 'This notebook is currently read-only: you can read and discuss it, but cannot edit cells or execute code in its kernel.'
              : 'Read the notebook before changing it, keep edits small, and explain what you changed. Prefer notebook_run_cells (in a single batched call when running multiple cells) over kernel_execute whenever running existing cells so outputs update in the notebook.',
            cwd ? `The open notebook is in folder "${cwd}".` : undefined,
            hasWorkspace
              ? hasTerminals
                ? 'You can inspect workspace files, write files (subject to user approval), and run POSIX shell commands (subject to user approval).'
                : 'You can inspect workspace files and write files (subject to user approval). Server shell terminals are not available on this backend.'
              : hasTerminals
                ? 'Workspace file access is not available. You can run POSIX shell commands (subject to user approval).'
                : 'Workspace file access and server shell terminals are not available on this backend.',
            skillIndex(),
            referencePreamble(options.reference ?? []),
          ];
          return parts.filter(Boolean).join(' ');
        },
        { tag: false },
      ),
    ],
    hooks: [
      hook(ToolTask, {
        beforeTool: async (call, _api, context) => {
          if (!RUNS_CODE.has(call.name)) return undefined;
          const args = call.arguments as Record<string, unknown>;
          if (call.name === 'kernel_execute' && target.readOnly?.()) {
            return {
              block: 'This notebook is read-only; kernel execution is disabled.',
            };
          }
          if (call.name === 'notebook_run_cells' || call.name === 'notebook_run_all') {
            const notebook = target.notebook();
            if (!notebook) {
              return { block: 'No notebook is open.' };
            }
            if (target.readOnly?.()) {
              return { block: 'This notebook is read-only; running cells is disabled.' };
            }
            if (call.name === 'notebook_run_all') {
              if (notebook.cells.length === 0) {
                return { block: 'The notebook has no cells.' };
              }
              if (!target.restartAndRunAll && !target.kernel()) {
                return { block: 'The notebook has no running kernel.' };
              }
            }
            if (call.name === 'notebook_run_cells') {
              const valid = validateCellIndices(args.indices, notebook.cells.length);
              if (!valid.ok) {
                return { block: valid.error };
              }
              if (
                !target.runCells &&
                valid.indices.some(idx => notebook.cells[idx]?.cell_type === 'code') &&
                !target.kernel()
              ) {
                return { block: 'The notebook has no running kernel.' };
              }
            }
          }
          if (call.name === 'notebook_publish') {
            if (!target.notebook()) {
              return { block: 'No notebook is open.' };
            }
            if (!target.publishPage) {
              return {
                block:
                  "Publishing needs a Ganymede server; this notebook's backend can't make the page.",
              };
            }
            if (!target.contents?.() || target.workspaceRoot?.() === null) {
              return { block: 'Workspace file access is not available.' };
            }
            if (!target.notebookPath?.()) {
              return { block: 'The notebook has no saved path to publish beside.' };
            }
          }
          if (call.name === 'shell_run') {
            if (typeof args.command !== 'string' || !args.command.trim()) {
              return { block: 'Shell command cannot be empty.' };
            }
            const settings = target.serverSettings?.();
            if (!settings || !(await probeTerminalsAvailable(settings))) {
              return {
                block: 'Shell execution is not available on this backend (no server terminal).',
              };
            }
          }
          if (call.name === 'file_write') {
            if (!target.contents?.()) {
              return { block: 'Workspace file access is not available.' };
            }
            const resolved = resolveWorkspacePath(
              typeof args.path === 'string' ? args.path : undefined,
              { root: target.workspaceRoot?.() },
            );
            if (!resolved.ok) {
              return { block: resolved.error };
            }
            if (isOpenNotebookPath(resolved.path, target.notebookPath?.())) {
              return {
                block:
                  'Cannot overwrite the currently open notebook with file_write. Use notebook_edit instead.',
              };
            }
          }

          const trusted = target.trusted ? target.trusted() : true;
          const evaluation = policy.evaluateTool(call.name, args, { trusted });
          if (evaluation.autoApprove) {
            policy.recordAutoRun();
            options.onPolicyChange?.();
            return undefined;
          }

          const decision = await approve(
            {
              name: call.name,
              arguments: args,
              ...(evaluation.scope ? { scope: evaluation.scope } : {}),
              ...(evaluation.safetyValve ? { safetyValve: evaluation.safetyValve } : {}),
            },
            context.abortSignal,
          );
          if (decision === true || decision === 'allow_once') return undefined;
          if (decision === 'allow_session') {
            if (evaluation.safetyValve) {
              if (evaluation.safetyValve.canContinueAuto) {
                policy.continueAutoRun();
                options.onPolicyChange?.();
              }
            } else if (evaluation.scope) {
              policy.grantSessionScope(evaluation.scope);
              options.onPolicyChange?.();
            }
            return undefined;
          }
          return {
            block:
              call.name === 'shell_run'
                ? 'The person declined to run this shell command.'
                : call.name === 'file_write'
                  ? 'The person declined to write this file.'
                  : call.name === 'notebook_publish'
                    ? 'The person declined to publish the notebook.'
                    : call.name === 'notebook_run_cells'
                      ? 'The person declined to run these notebook cells.'
                      : call.name === 'notebook_run_all'
                        ? 'The person declined to restart the kernel and run all the cells.'
                        : 'The person declined to run this code.',
          };
        },
      }),
    ],
  });
}
