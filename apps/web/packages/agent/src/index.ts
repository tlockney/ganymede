// Opens a durable agent session for ganymede-ui (#123, #124).
// The storage is the caller's choice: IndexedDbStorage in the app,
// MemoryStorage in tests.

import { BACKGROUND_CONTEXT } from '@earendil-works/chord/context';
import type { Models } from '@earendil-works/pi-ai/models';
import { createRegistry, Harness, type Storage } from '@earendil-works/pi-durable';
import {
  createNotebookExtension,
  type Approve,
  type NotebookExtensionOptions,
  type NotebookTarget,
} from './tools';

export {
  createNotebookExtension,
  execute,
  formatRunCellsSummary,
  outputText,
  probeTerminalsAvailable,
  resolveWorkspacePath,
  RUNS_CODE,
  runShellCommand,
  stripAnsi,
  validateCellIndices,
} from './tools';
export type {
  Approve,
  ApproveResult,
  CellRunResult,
  NotebookExtensionOptions,
  NotebookTarget,
  ProposedEditRequest,
  RunCellsResult,
  ShellRunOptions,
  ShellRunResult,
} from './tools';
export {
  ApprovalPolicy,
  detectDestructiveShellCommand,
  isModeUpgrade,
  MAX_CONSECUTIVE_ERRORS,
  modeAllowsAutoEdit,
  modeAllowsScope,
  scopeForTool,
} from './policy';
export type { PolicyContext, PolicyDecision } from './policy';
export { AgentSessionController, agentStorageName } from './controller';
export type { AgentSessionControllerOptions } from './controller';
export type {
  AgentLanguageService,
  AgentMessage,
  AgentSnapshot,
  AgentStatus,
  AgentToolCall,
  ApprovalDecision,
  ApprovalMode,
  ApprovalScope,
  CellEditOp,
  DataQueryResult,
  DefinitionSpot,
  EditDecision,
  KernelDiagnostic,
  PendingApproval,
  PendingEdit,
  ReferencePage,
  SafetyValveNotice,
  SafetyValveReason,
} from './types';

export interface AgentOptions extends NotebookExtensionOptions {
  storage: Storage;
  models: Models | (() => Models);
  model: { provider: string; modelId: string };
  target: NotebookTarget;
  approve: Approve;
}

export async function openAgent(options: AgentOptions) {
  const context = BACKGROUND_CONTEXT;
  const registry = createRegistry();
  registry.install(
    createNotebookExtension(options.target, options.approve, {
      approvalPolicy: options.approvalPolicy,
      onPolicyChange: options.onPolicyChange,
      shellTimeoutMs: options.shellTimeoutMs,
      reference: options.reference,
    }),
  );
  const harness = await Harness.open(
    options.storage,
    {
      models: options.models,
      registry,
      identity: { attribution: { name: 'Ganymede', url: 'https://ganymede-server.com' } },
    },
    context,
  );
  const root = await harness.root(context, { agent: { model: options.model } });
  // Continue a run an earlier page left unfinished.
  harness.resume();
  return { harness, root, context };
}
