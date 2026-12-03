// Serializable types shared between the built-in agent runtime, the web UI
// and the native Apple inspector bridge (#123, #249). Type-only: erased at
// build time so importing these never pulls Pi into the main bundle.

/** User's decision on a code, shell, or file-write approval request. */
export type ApprovalDecision = 'allow_once' | 'allow_session' | 'deny';

/**
 * How the built-in agent approves notebook edits, code execution, file writes,
 * and shell commands (#1121).
 */
export type ApprovalMode = 'ask' | 'notebook' | 'full';

/**
 * Risk class for per-session approval grants so approving kernel execution
 * never silently grants workspace file writes or shell commands (#1121).
 */
export type ApprovalScope = 'kernel' | 'file_write' | 'shell';

/** Why a safety valve forced a prompt despite auto-approval (#1121). */
export type SafetyValveReason =
  'untrusted_notebook' | 'budget_exceeded' | 'consecutive_errors' | 'destructive_command';

/** Safety-valve details attached to a pending approval card (#1121). */
export interface SafetyValveNotice {
  reason: SafetyValveReason;
  message: string;
  /** False for hard valves (untrusted notebook, destructive shell) that only allow Allow once / Decline. */
  canContinueAuto: boolean;
}

/** Pending approval request for `kernel_execute`, `notebook_run_cells`, `notebook_run_all`, `notebook_publish`, `shell_run`, or `file_write`. */
export interface PendingApproval {
  id: string;
  toolName: string;
  /** Concise description of what will run or be written (code snippet, shell command, or target path). */
  summary: string;
  arguments: Record<string, unknown>;
  /** Tool risk scope for per-session approval grants. */
  scope?: ApprovalScope;
  /** Present when a safety valve forced this prompt despite auto-mode. */
  safetyValve?: SafetyValveNotice;
}

/** Cell edit operation supported by `notebook_edit`. */
export type CellEditOp = 'insert' | 'replace' | 'delete';

/** Pending proposed cell edit awaiting inline Accept / Reject (#249). */
export interface PendingEdit {
  id: string;
  op: CellEditOp;
  index: number;
  cellId?: string;
  cellType: 'code' | 'markdown';
  originalSource?: string;
  proposedSource?: string;
  /** The edit folds (`true`) or unfolds (`false`) the code cell (#1150). */
  collapse?: boolean;
}

/** User's decision on a proposed notebook cell edit. */
export type EditDecision = 'accept' | 'reject';

/** One tool invocation shown inside an assistant turn. */
export interface AgentToolCall {
  id: string;
  name: string;
  arguments: Record<string, unknown>;
  status: 'pending' | 'running' | 'done' | 'error';
  output?: string;
  isError?: boolean;
  /**
   * `kernel_execute` only: the kernel language (`python`, `typescript`, ...)
   * the call ran in, recorded when it ran (#1146). Its card highlights in this
   * language; calls without one use the snapshot's `kernelLanguage`.
   */
  language?: string;
}

/** One user or assistant message in the agent transcript. */
export interface AgentMessage {
  id: string;
  role: 'user' | 'assistant';
  text: string;
  streaming?: boolean;
  toolCalls?: AgentToolCall[];
  timestamp?: number;
}

/** High-level agent run state. */
export type AgentStatus = 'idle' | 'running' | 'error';

/** Serializable view of the built-in agent session for browser and native UIs. */
export interface AgentSnapshot {
  enabled: boolean;
  status: AgentStatus;
  messages: AgentMessage[];
  pendingApproval: PendingApproval | null;
  pendingEdits: PendingEdit[];
  /** True when the active mode is auto or any tool scope is granted for the session. */
  sessionAllowed: boolean;
  /** Effective approval mode for this session (default from settings, or per-session override). */
  approvalMode: ApprovalMode;
  /** Extra tool scopes granted via "Allow for session" in this conversation. */
  sessionScopes: ApprovalScope[];
  /** Auto-approved tool runs completed in the current user turn. */
  autoRunCount: number;
  /** Configured per-turn auto-run safety valve limit. */
  maxAutoRuns: number;
  /** True while the open notebook is untrusted, which pauses auto-approval. */
  untrustedNotebook?: boolean;
  /**
   * The open notebook's kernel language (`typescript`, `python`, ...),
   * lowercased, for highlighting code in tool cards (#1139). Absent when the
   * notebook's metadata names none.
   */
  kernelLanguage?: string;
  modelLabel: string;
  error?: string;
}

/** Per-cell execution outcome returned by `NotebookTarget.runCells` (#1121). */
export interface CellRunResult {
  index: number;
  cellType: 'code' | 'markdown' | 'raw';
  ok: boolean;
  output: string;
}

/** Batch execution outcome returned by `NotebookTarget.runCells` (#1121). */
export interface RunCellsResult {
  ok: boolean;
  results: CellRunResult[];
  error?: string;
  /** `restartAndRunAll` restarted the kernel before running (#1150). */
  restarted?: boolean;
}
