// Headless controller wrapping a Pi Durable session for one open notebook
// (#123, #249). Produces clean, JSON-serializable `AgentSnapshot` objects for
// both the browser AgentPanel and the native Apple inspector bridge.

import { BACKGROUND_CONTEXT, withCancel, type Context } from '@earendil-works/chord/context';
import type {
  AssistantMessage,
  CredentialStore,
  JsonRepresentation,
  Models,
  ToolCall,
  ToolResultMessage,
  UserMessage,
} from '@earendil-works/pi-ai';
import {
  AssistantEntry,
  LiveDoc,
  ResetEntry,
  ToolResultEntry,
  UserEntry,
  type Conversation,
  type ConversationView,
  type ConversationWatch,
  type EntryRecord,
  type Harness,
  type LiveState,
  type RunFailure,
  type Storage,
  type ToolSlot,
} from '@earendil-works/pi-durable';
import { IndexedDbStorage } from '@earendil-works/pi-durable/storage/indexeddb';
import { modelsFor } from './models';
import {
  credentials as defaultCredentials,
  loadAgentSettings,
  onAgentSettingsChange,
  providerInfo,
  type AgentSettings,
} from './settings';
import { openAgent } from './index';
import { ApprovalPolicy, isModeUpgrade, scopeForTool } from './policy';
import {
  formatRunCellsSummary,
  publishedPagePath,
  sharedNotebookKernelLanguage,
  type NotebookTarget,
  type ProposedEditRequest,
} from './tools';
import type {
  AgentMessage,
  AgentSnapshot,
  AgentToolCall,
  ApprovalDecision,
  ApprovalMode,
  ApprovalScope,
  EditDecision,
  PendingApproval,
  PendingEdit,
  ReferencePage,
  SafetyValveNotice,
} from './types';

export interface AgentSessionControllerOptions {
  /** Stable key for this notebook (e.g. backend scope + notebook path). */
  storageKey: string;
  target: NotebookTarget;
  credentials?: CredentialStore;
  /** Custom storage opener (tests pass MemoryStorage or a test IndexedDB database). */
  openStorage?: () => Promise<Storage>;
  /** Custom models builder (tests pass a faux provider). */
  createModels?: (settings: AgentSettings) => Models;
  /** Custom model reference resolver (tests pass the faux model ref). */
  modelRef?: (settings: AgentSettings) => { provider: string; modelId: string };
  /** Custom settings source (defaults to localStorage settings). */
  settingsSource?: {
    load(): AgentSettings;
    onChange(listener: () => void): () => void;
  };
  /** Stage `notebook_edit` calls as `PendingEdit` proposals (default: true). */
  proposeEdits?: boolean;
  /** Optional shell command timeout override (ms). */
  shellTimeoutMs?: number;
  /** The bundled API reference pages (#1158); the app passes `virtual:reference-docs`. */
  reference?: readonly ReferencePage[];
}

/** Deterministic, short IndexedDB database name for one notebook's agent session. */
export function agentStorageName(storageKey: string): string {
  // Two independent 32-bit FNV-1a passes -> 16-char hex digest.
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < storageKey.length; i++) {
    const ch = storageKey.charCodeAt(i);
    h1 = Math.imul(h1 ^ ch, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ (ch + i), 0x85ebca6b) >>> 0;
  }
  return `ganymede-agent:${h1.toString(16).padStart(8, '0')}${h2.toString(16).padStart(8, '0')}`;
}

function formatModelLabel(settings: AgentSettings): string {
  if (!settings.enabled) return '';
  const name = providerInfo(settings.provider).name;
  const model = settings.model.trim();
  return model ? `${name} · ${model}` : name;
}

function userText(msg: UserMessage): string {
  if (typeof msg.content === 'string') return msg.content;
  return msg.content
    .map(part => (part.type === 'text' ? part.text : `[${part.mimeType}]`))
    .join('\n');
}

function toolResultText(msg: ToolResultMessage): string {
  return msg.content
    .map(part => (part.type === 'text' ? part.text : `[${part.mimeType}]`))
    .join('\n');
}

function assistantParts(msg: AssistantMessage | JsonRepresentation<AssistantMessage>): {
  text: string;
  toolCalls: AgentToolCall[];
} {
  const texts: string[] = [];
  const toolCalls: AgentToolCall[] = [];
  const content = (msg as AssistantMessage).content ?? [];
  for (const part of content) {
    if (part.type === 'text' && part.text) {
      texts.push(part.text);
    } else if (part.type === 'toolCall') {
      const tc = part as ToolCall;
      toolCalls.push({
        id: tc.id,
        name: tc.name,
        arguments: (tc.arguments ?? {}) as Record<string, unknown>,
        status: 'pending',
      });
    }
  }
  return { text: texts.join('\n'), toolCalls };
}

function describeRunFailure(failure: RunFailure): string {
  switch (failure.reason) {
    case 'model_error':
      return failure.detail || 'The model request failed.';
    case 'no_model':
      return failure.detail
        ? `Model unavailable: ${failure.detail}`
        : 'No model is configured for this provider.';
    case 'interrupted':
      return failure.detail || 'The run was interrupted.';
    case 'turn_limit':
      return `Stopped after reaching the turn limit (${failure.detail ?? 'max turns'}).`;
    case 'faulted':
      return failure.detail || 'The agent encountered an internal error.';
    default:
      return failure.detail || `Run ended (${failure.reason}).`;
  }
}

function approvalSummary(
  name: string,
  args: Record<string, unknown>,
  target: NotebookTarget,
): string {
  if (name === 'kernel_execute' && typeof args.code === 'string') return args.code;
  if (name === 'notebook_run_cells' && Array.isArray(args.indices)) {
    const indices = args.indices.filter((n): n is number => typeof n === 'number');
    return formatRunCellsSummary(target.notebook(), indices);
  }
  if (name === 'notebook_run_all') return 'All cells, after a kernel restart';
  if (name === 'notebook_publish') {
    const code = typeof args.code === 'string' ? args.code : 'folded';
    const byline = typeof args.byline === 'string' ? args.byline.trim() : '';
    const notebookPath = target.notebookPath?.();
    const root = target.workspaceRoot?.();
    const page = notebookPath && root !== null ? publishedPagePath(notebookPath, root) : undefined;
    return [page ? `Write: ${page.shown}` : '', `Code: ${code}`, byline ? `Byline: ${byline}` : '']
      .filter(Boolean)
      .join('\n');
  }
  if (name === 'shell_run' && typeof args.command === 'string') return args.command;
  if (name === 'file_write' && typeof args.path === 'string') {
    const content = typeof args.content === 'string' ? args.content : '';
    return content ? `${args.path} (${content.length} chars)` : args.path;
  }
  try {
    return JSON.stringify(args, null, 2);
  } catch {
    return String(args);
  }
}

/**
 * The kernel language a `kernel_execute` call recorded in its details when it
 * ran (#1146), or undefined for calls that recorded none (results written
 * before #1146, blocked calls, other tools).
 */
function recordedLanguage(details: unknown): string | undefined {
  if (!details || typeof details !== 'object') return undefined;
  const language = (details as { kernelLanguage?: unknown }).kernelLanguage;
  return typeof language === 'string' && language ? language : undefined;
}

/**
 * Normalizes a Pi Durable `ToolSlot` status (including `'waiting'` and
 * `'sleeping'`) to the UI's `AgentToolCall['status']`.
 */
export function normalizeToolSlotStatus(status: ToolSlot['status']): AgentToolCall['status'] {
  if (status === 'done') return 'done';
  if (status === 'pending') return 'pending';
  return 'running';
}

export function buildMessages(
  entries: readonly EntryRecord[],
  live: LiveState | undefined,
): AgentMessage[] {
  // Show only entries after the most recent reset marker.
  let start = 0;
  for (let i = entries.length - 1; i >= 0; i--) {
    if (ResetEntry.is(entries[i]!)) {
      start = i + 1;
      break;
    }
  }

  const messages: AgentMessage[] = [];
  const toolById = new Map<string, AgentToolCall>();

  for (let i = start; i < entries.length; i++) {
    const entry = entries[i]!;
    if (UserEntry.is(entry)) {
      const model = entry.model?.[0] as UserMessage | undefined;
      if (!model) continue;
      messages.push({
        id: String(entry.id),
        role: 'user',
        text: userText(model),
        timestamp: model.timestamp,
      });
    } else if (AssistantEntry.is(entry)) {
      const model = entry.model?.[0] as AssistantMessage | undefined;
      if (!model) continue;
      const { text, toolCalls } = assistantParts(model);
      for (const tc of toolCalls) toolById.set(tc.id, tc);
      messages.push({
        id: String(entry.id),
        role: 'assistant',
        text,
        ...(toolCalls.length > 0 ? { toolCalls } : {}),
        timestamp: model.timestamp,
      });
    } else if (ToolResultEntry.is(entry)) {
      const model = entry.model?.[0] as ToolResultMessage | undefined;
      if (!model) continue;
      const tc = toolById.get(model.toolCallId);
      if (tc) {
        tc.status = model.isError ? 'error' : 'done';
        tc.isError = model.isError;
        tc.output = toolResultText(model);
        const language = recordedLanguage(model.details);
        if (language) tc.language = language;
      }
    }
  }

  // Merge active tool round progress from `pi.live.tools`.
  if (live?.tools) {
    for (const slot of live.tools as readonly ToolSlot[]) {
      const tc = toolById.get(slot.callId);
      if (!tc) continue;
      if (tc.status !== 'done' && tc.status !== 'error') {
        tc.status = normalizeToolSlotStatus(slot.status);
        if (slot.output) tc.output = slot.output;
        const language = recordedLanguage(slot.details);
        if (language) tc.language = language;
      }
    }
  }

  // Append streaming partial assistant message while generation is in flight.
  if (live?.generation?.message) {
    const { text, toolCalls } = assistantParts(live.generation.message);
    if (text || toolCalls.length > 0) {
      messages.push({
        id: 'streaming',
        role: 'assistant',
        text,
        streaming: true,
        ...(toolCalls.length > 0 ? { toolCalls } : {}),
      });
    }
  }

  return messages;
}

interface OpenSession {
  harness: Harness;
  root: Conversation;
  context: Context;
  watch: ConversationWatch;
  cancelWatch: () => void;
}

interface QueuedApproval {
  item: PendingApproval;
  resolve(decision: ApprovalDecision): void;
  cleanup?: () => void;
}

interface QueuedEdit {
  item: PendingEdit;
  resolve(decision: EditDecision): void;
  cleanup?: () => void;
}

/**
 * Manages one durable Pi agent session tied to the currently open notebook.
 * Safe to drive from React (`AgentPanel`), native Apple bridges (`WebView`),
 * or directly in Node unit tests.
 */
export class AgentSessionController {
  private readonly options: AgentSessionControllerOptions;
  private readonly settingsSource: {
    load(): AgentSettings;
    onChange(listener: () => void): () => void;
  };
  private readonly credentials: CredentialStore;
  private settings: AgentSettings;
  private currentModels: Models | undefined;
  private session: OpenSession | undefined;
  private opening: Promise<OpenSession | undefined> | undefined;
  private tearingDown: Promise<void> | undefined;
  private settingsGeneration = 0;
  private disposed = false;
  private seq = 0;

  private readonly policy: ApprovalPolicy;
  private messages: AgentMessage[] = [];
  private lastLive: LiveState | undefined;
  private transientError: string | undefined;
  private approvalQueue: QueuedApproval[] = [];
  private editQueue: QueuedEdit[] = [];
  private listeners = new Set<(snapshot: AgentSnapshot) => void>();
  private unsubSettings: () => void;
  private currentSnapshot: AgentSnapshot;

  constructor(options: AgentSessionControllerOptions) {
    this.options = options;
    this.credentials = options.credentials ?? defaultCredentials;
    this.settingsSource = options.settingsSource ?? {
      load: () => loadAgentSettings(),
      onChange: listener => onAgentSettingsChange(listener),
    };
    this.settings = this.settingsSource.load();
    this.policy = new ApprovalPolicy({
      approvalMode: this.settings.approvalMode,
      maxAutoRuns: this.settings.maxAutoRuns,
    });
    this.currentSnapshot = this.buildSnapshot();
    this.unsubSettings = this.settingsSource.onChange(() => {
      void this.handleSettingsChange();
    });
  }

  get snapshot(): AgentSnapshot {
    return this.currentSnapshot;
  }

  subscribe(listener: (snapshot: AgentSnapshot) => void): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  /** Opens storage, harness, and watch when the agent is enabled. Idempotent. */
  async ready(): Promise<void> {
    if (this.disposed || !this.settings.enabled) return;
    await this.ensureOpen();
  }

  async send(prompt: string): Promise<void> {
    const trimmed = prompt.trim();
    if (!trimmed || this.disposed) return;
    if (!this.settings.enabled) {
      this.transientError = 'Turn on the agent in Settings first.';
      this.emit();
      return;
    }
    this.policy.onNewTurn();
    this.transientError = undefined;
    this.emit();
    try {
      const session = await this.ensureOpen();
      if (!session || this.disposed) return;
      await session.root.submit(
        { type: 'input', content: trimmed, whenBusy: 'followUp' },
        session.context,
      );
    } catch (err) {
      this.transientError = err instanceof Error ? err.message : String(err);
      this.emit();
    }
  }

  /** Overrides the approval mode for this session (e.g., header switcher or clearing scopes). */
  setApprovalMode(mode: ApprovalMode): void {
    if (this.disposed) return;
    const prevMode = this.policy.effectiveMode;
    this.policy.setSessionMode(mode);
    // Only strict mode upgrades may drain queued approvals/edits; clearing extra scopes
    // or downgrading must never reset or bypass an active safety valve.
    if (isModeUpgrade(prevMode, mode)) {
      this.drainEligibleApprovals();
      this.drainEligibleEdits();
    }
    this.emit();
  }

  /** Re-emits snapshot if external notebook target state (such as trust) changed. */
  refreshTargetState(): void {
    if (this.disposed) return;
    const untrusted = !this.isTargetTrusted();
    if (Boolean(this.currentSnapshot.untrustedNotebook) !== untrusted) {
      this.emit();
    }
  }

  async stop(): Promise<void> {
    this.cancelPendingInteractions();
    const session =
      this.session ?? (this.opening ? await this.opening.catch(() => undefined) : undefined);
    this.cancelPendingInteractions();
    if (!session || this.disposed) {
      this.emit();
      return;
    }
    try {
      await session.root.abort(session.context);
    } catch (err) {
      this.transientError = err instanceof Error ? err.message : String(err);
    }
    this.emit();
  }

  resolveApproval(id: string, decision: ApprovalDecision): boolean {
    const idx = this.approvalQueue.findIndex(q => q.item.id === id);
    if (idx < 0) return false;
    const [entry] = this.approvalQueue.splice(idx, 1);
    entry!.cleanup?.();
    if (decision === 'allow_session') {
      const valve = entry!.item.safetyValve;
      if (valve) {
        if (valve.canContinueAuto) {
          this.policy.continueAutoRun();
          this.drainEligibleApprovals();
        }
        // Hard safety valves (untrusted notebook, destructive shell) never grant
        // session-wide auto-approval even if a caller sends `allow_session`.
      } else {
        const scope = entry!.item.scope ?? scopeForTool(entry!.item.toolName);
        if (scope) {
          this.policy.grantSessionScope(scope);
        }
        this.drainEligibleApprovals();
      }
      // Policy mutations and queue draining are already applied above; resolve with
      // `allow_once` so `beforeTool` does not re-run `continueAutoRun()` after drained
      // items already incremented `autoRuns`.
      entry!.resolve('allow_once');
    } else {
      entry!.resolve(decision);
    }
    this.emit();
    return true;
  }

  resolveEdit(id: string, decision: EditDecision): boolean {
    const idx = this.editQueue.findIndex(q => q.item.id === id);
    if (idx < 0) return false;
    const [entry] = this.editQueue.splice(idx, 1);
    entry!.cleanup?.();
    entry!.resolve(decision);
    this.emit();
    return true;
  }

  async reset(): Promise<void> {
    this.cancelPendingInteractions();
    this.policy.reset();
    this.transientError = undefined;
    const session =
      this.session ??
      (this.settings.enabled && !this.disposed ? await this.ensureOpen() : undefined);
    this.cancelPendingInteractions();
    if (session && !this.disposed) {
      try {
        if (this.lastLive?.run) {
          await session.root.abort(session.context);
        }
        await session.root.reset(undefined, session.context);
      } catch (err) {
        this.transientError = err instanceof Error ? err.message : String(err);
      }
    }
    if (this.disposed) return;
    this.messages = [];
    this.lastLive = undefined;
    this.emit();
  }

  async dispose(): Promise<void> {
    if (this.disposed) return;
    this.disposed = true;
    this.unsubSettings();
    await this.teardownSession();
    this.listeners.clear();
  }

  private resolveModelRef(settings: AgentSettings): { provider: string; modelId: string } {
    if (this.options.modelRef) return this.options.modelRef(settings);
    return { provider: settings.provider, modelId: settings.model.trim() };
  }

  private buildModels(settings: AgentSettings): Models {
    if (this.options.createModels) return this.options.createModels(settings);
    return modelsFor(settings, this.credentials);
  }

  private async ensureOpen(): Promise<OpenSession | undefined> {
    if (this.tearingDown) {
      await this.tearingDown.catch(() => {});
    }
    if (this.disposed || !this.settings.enabled) return undefined;
    if (this.session) return this.session;
    if (this.opening) return this.opening;

    const promise = (async () => {
      try {
        const settings = this.settings;
        this.currentModels = this.buildModels(settings);
        const storage = this.options.openStorage
          ? await this.options.openStorage()
          : await IndexedDbStorage.open(agentStorageName(this.options.storageKey));

        if (this.disposed || !this.settings.enabled) {
          await storage.close(BACKGROUND_CONTEXT);
          return undefined;
        }

        const wrappedTarget: NotebookTarget = {
          ...this.options.target,
          ...(this.options.proposeEdits !== false && !this.options.target.proposeEdit
            ? {
                proposeEdit: (edit, signal) => this.requestEdit(edit, signal),
              }
            : {}),
        };

        const opened = await openAgent({
          storage,
          models: () => this.currentModels!,
          model: this.resolveModelRef(settings),
          target: wrappedTarget,
          approve: (call, signal) => this.requestApproval(call, signal),
          approvalPolicy: this.policy,
          onPolicyChange: () => {
            if (!this.disposed) this.emit();
          },
          shellTimeoutMs: this.options.shellTimeoutMs,
          reference: this.options.reference,
        });

        if (this.disposed || !this.settings.enabled) {
          await opened.harness.close(opened.context);
          return undefined;
        }

        // Ensure stored root conversation model matches current settings on reopen.
        let configuredGen = this.settingsGeneration;
        await opened.root.configure({ model: this.resolveModelRef(this.settings) }, opened.context);

        if (this.disposed || !this.settings.enabled) {
          await opened.harness.close(opened.context);
          return undefined;
        }

        const { context: watchCtx, cancel: cancelWatch } = withCancel(opened.context);
        const watch = await opened.root.watch(watchCtx, { min: 100, max: 200 });
        if (this.disposed || !this.settings.enabled) {
          cancelWatch();
          await watch.stop().catch(() => {});
          await opened.harness.close(opened.context).catch(() => {});
          return undefined;
        }

        // If settings changed while `root.configure` or `root.watch` was in flight,
        // re-apply the latest model before exposing the live session.
        try {
          while (configuredGen !== this.settingsGeneration) {
            if (this.disposed || !this.settings.enabled) {
              cancelWatch();
              await watch.stop().catch(() => {});
              await opened.harness.close(opened.context).catch(() => {});
              return undefined;
            }
            configuredGen = this.settingsGeneration;
            await opened.root.configure(
              { model: this.resolveModelRef(this.settings) },
              opened.context,
            );
          }
        } catch (err) {
          cancelWatch();
          await watch.stop().catch(() => {});
          await opened.harness.close(opened.context).catch(() => {});
          throw err;
        }
        if (this.disposed || !this.settings.enabled) {
          cancelWatch();
          await watch.stop().catch(() => {});
          await opened.harness.close(opened.context).catch(() => {});
          return undefined;
        }
        const openSession: OpenSession = {
          ...opened,
          watch,
          cancelWatch,
        };
        this.session = openSession;
        this.applyView(watch.value);
        watch.start(async call => {
          if (this.disposed || this.session !== openSession) return;
          if (call.kind === 'value') {
            this.applyView(call.value);
          } else {
            this.transientError =
              call.error instanceof Error ? call.error.message : String(call.error);
            this.emit();
          }
        });
        return openSession;
      } catch (err) {
        if (!this.disposed && this.settings.enabled) {
          this.transientError = err instanceof Error ? err.message : String(err);
          this.emit();
        }
        return undefined;
      } finally {
        this.opening = undefined;
      }
    })();

    this.opening = promise;
    return promise;
  }

  private async handleSettingsChange(): Promise<void> {
    if (this.disposed) return;
    const generation = ++this.settingsGeneration;
    const prev = this.settings;
    const next = this.settingsSource.load();
    this.settings = next;

    if (!next.enabled) {
      await this.teardownSession();
      if (this.disposed || generation !== this.settingsGeneration || this.settings.enabled) {
        return;
      }
      this.messages = [];
      this.lastLive = undefined;
      this.policy.reset();
      this.transientError = undefined;
      this.emit();
      return;
    }

    this.policy.syncSettings(next, prev);

    try {
      this.currentModels = this.buildModels(next);
      this.transientError = undefined;
    } catch (err) {
      if (this.disposed || generation !== this.settingsGeneration) return;
      this.transientError = err instanceof Error ? err.message : String(err);
      this.emit();
      return;
    }

    if (this.tearingDown) {
      await this.tearingDown.catch(() => {});
      if (this.disposed || generation !== this.settingsGeneration || !this.settings.enabled) {
        return;
      }
    }

    if (this.session) {
      try {
        await this.session.root.configure(
          { model: this.resolveModelRef(next) },
          this.session.context,
        );
      } catch (err) {
        if (this.disposed || generation !== this.settingsGeneration) return;
        this.transientError = err instanceof Error ? err.message : String(err);
      }
      if (this.disposed || generation !== this.settingsGeneration) return;
      this.emit();
    } else {
      this.emit();
      await this.ensureOpen();
    }
  }

  private async teardownSession(): Promise<void> {
    const existing = this.tearingDown;
    if (existing) {
      await existing.catch(() => {});
      if (!this.opening && !this.session) return;
    }
    const task = (async () => {
      this.cancelPendingInteractions();
      const pendingOpen = this.opening;
      if (pendingOpen) {
        await pendingOpen.catch(() => {});
      }
      const active = this.session;
      this.session = undefined;
      if (!active) return;
      active.cancelWatch();
      await active.watch.stop().catch(() => {});
      await active.harness.close(active.context).catch(() => {});
    })();
    this.tearingDown = task;
    try {
      await task;
    } finally {
      if (this.tearingDown === task) this.tearingDown = undefined;
    }
  }

  private isTargetTrusted(): boolean {
    return this.options.target.trusted ? this.options.target.trusted() : true;
  }

  private drainEligibleApprovals(): void {
    const trusted = this.isTargetTrusted();
    const remaining: QueuedApproval[] = [];
    for (const queued of this.approvalQueue) {
      const evaluation = this.policy.evaluateTool(queued.item.toolName, queued.item.arguments, {
        trusted,
      });
      if (evaluation.autoApprove) {
        queued.cleanup?.();
        this.policy.recordAutoRun();
        queued.resolve('allow_once');
      } else {
        remaining.push(queued);
      }
    }
    this.approvalQueue = remaining;
  }

  private drainEligibleEdits(): void {
    if (!this.policy.canAutoApproveEdit({ trusted: this.isTargetTrusted() })) return;
    while (this.editQueue.length > 0) {
      const next = this.editQueue.shift()!;
      next.cleanup?.();
      next.resolve('accept');
    }
  }

  private cancelPendingInteractions(): void {
    while (this.approvalQueue.length > 0) {
      const next = this.approvalQueue.shift()!;
      next.cleanup?.();
      next.resolve('deny');
    }
    while (this.editQueue.length > 0) {
      const next = this.editQueue.shift()!;
      next.cleanup?.();
      next.resolve('reject');
    }
  }

  private requestApproval(
    call: {
      name: string;
      arguments: Record<string, unknown>;
      scope?: ApprovalScope;
      safetyValve?: SafetyValveNotice;
    },
    signal?: AbortSignal,
  ): Promise<ApprovalDecision> {
    if (this.disposed || signal?.aborted) return Promise.resolve('deny');

    return new Promise<ApprovalDecision>(resolve => {
      const id = `approval-${++this.seq}`;
      const scope = call.scope ?? scopeForTool(call.name);
      const item: PendingApproval = {
        id,
        toolName: call.name,
        summary: approvalSummary(call.name, call.arguments, this.options.target),
        arguments: call.arguments,
        ...(scope ? { scope } : {}),
        ...(call.safetyValve ? { safetyValve: call.safetyValve } : {}),
      };
      const entry: QueuedApproval = { item, resolve };
      if (signal) {
        const onAbort = () => {
          const idx = this.approvalQueue.indexOf(entry);
          if (idx >= 0) {
            this.approvalQueue.splice(idx, 1);
            resolve('deny');
            this.emit();
          }
        };
        signal.addEventListener('abort', onAbort, { once: true });
        entry.cleanup = () => signal.removeEventListener('abort', onAbort);
      }
      this.approvalQueue.push(entry);
      this.emit();
    });
  }

  private requestEdit(edit: ProposedEditRequest, signal?: AbortSignal): Promise<EditDecision> {
    if (this.disposed || signal?.aborted) return Promise.resolve('reject');
    if (this.policy.canAutoApproveEdit({ trusted: this.isTargetTrusted() })) {
      return Promise.resolve('accept');
    }

    return new Promise<EditDecision>(resolve => {
      const id = `edit-${++this.seq}`;
      const item: PendingEdit = { id, ...edit };
      const entry: QueuedEdit = { item, resolve };
      if (signal) {
        const onAbort = () => {
          const idx = this.editQueue.indexOf(entry);
          if (idx >= 0) {
            this.editQueue.splice(idx, 1);
            resolve('reject');
            this.emit();
          }
        };
        signal.addEventListener('abort', onAbort, { once: true });
        entry.cleanup = () => signal.removeEventListener('abort', onAbort);
      }
      this.editQueue.push(entry);
      this.emit();
    });
  }

  private applyView(view: ConversationView): void {
    const live = view.docs[LiveDoc.definition.kind] as LiveState | undefined;
    this.lastLive = live;
    this.messages = buildMessages(view.entries, live);
    if (live?.run) {
      this.transientError = undefined;
    }
    this.emit();
  }

  private buildSnapshot(): AgentSnapshot {
    const live = this.lastLive;
    const failure = live?.runFailure;
    const failureIsError =
      failure !== undefined && failure.reason !== 'aborted' && failure.reason !== 'reset';

    let status: AgentSnapshot['status'] = 'idle';
    let error: string | undefined;

    if (live?.run) {
      status = 'running';
    } else if (this.transientError) {
      status = 'error';
      error = this.transientError;
    } else if (failureIsError) {
      status = 'error';
      error = describeRunFailure(failure);
    }

    const untrusted = !this.isTargetTrusted();
    // Read the two keys, not `.metadata`: on a YNotebook that getter deep-copies
    // the whole map, and this runs on every streamed update.
    const kernelLanguage = sharedNotebookKernelLanguage(this.options.target.notebook());
    const firstApproval = this.approvalQueue[0]?.item;

    return {
      enabled: this.settings.enabled,
      status,
      messages: this.messages.map(m => ({
        ...m,
        ...(m.toolCalls ? { toolCalls: m.toolCalls.map(tc => ({ ...tc })) } : {}),
      })),
      pendingApproval: firstApproval
        ? {
            ...firstApproval,
            ...(firstApproval.safetyValve ? { safetyValve: { ...firstApproval.safetyValve } } : {}),
          }
        : null,
      pendingEdits: this.editQueue.map(e => ({ ...e.item })),
      sessionAllowed: this.policy.isAnyAutoEnabled(),
      approvalMode: this.policy.effectiveMode,
      sessionScopes: this.policy.scopes(),
      autoRunCount: this.policy.autoRunCount,
      maxAutoRuns: this.policy.maxAutoRuns,
      ...(untrusted ? { untrustedNotebook: true } : {}),
      ...(kernelLanguage ? { kernelLanguage } : {}),
      modelLabel: formatModelLabel(this.settings),
      ...(error ? { error } : {}),
    };
  }

  private emit(): void {
    this.currentSnapshot = this.buildSnapshot();
    for (const listener of [...this.listeners]) {
      listener(this.currentSnapshot);
    }
  }
}
