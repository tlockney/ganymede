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
  outputText,
  probeTerminalsAvailable,
  resolveWorkspacePath,
  RUNS_CODE,
  runShellCommand,
  stripAnsi,
} from './tools';
export type {
  Approve,
  ApproveResult,
  NotebookExtensionOptions,
  NotebookTarget,
  ProposedEditRequest,
  SessionApprovalPolicy,
  ShellRunOptions,
  ShellRunResult,
} from './tools';
export { AgentSessionController, agentStorageName } from './controller';
export type { AgentSessionControllerOptions } from './controller';
export type {
  AgentMessage,
  AgentSnapshot,
  AgentStatus,
  AgentToolCall,
  ApprovalDecision,
  CellEditOp,
  EditDecision,
  PendingApproval,
  PendingEdit,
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
      sessionPolicy: options.sessionPolicy,
      shellTimeoutMs: options.shellTimeoutMs,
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
