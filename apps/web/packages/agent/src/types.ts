// Serializable types shared between the built-in agent runtime, the web UI
// and the native Apple inspector bridge (#123, #249). Type-only: erased at
// build time so importing these never pulls Pi into the main bundle.

/** User's decision on a code, shell, or file-write approval request. */
export type ApprovalDecision = 'allow_once' | 'allow_session' | 'deny';

/** Pending approval request for `kernel_execute`, `shell_run`, or `file_write`. */
export interface PendingApproval {
  id: string;
  toolName: string;
  /** Concise description of what will run or be written (code snippet, shell command, or target path). */
  summary: string;
  arguments: Record<string, unknown>;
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
  sessionAllowed: boolean;
  modelLabel: string;
  error?: string;
}
