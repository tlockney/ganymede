import { useEffect, useRef, useState } from 'react';
import { APPROVAL_MODES, approvalModeInfo } from '@ganymede-ui/agent/settings';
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
} from '@ganymede-ui/agent/types';
import { clampJumpCellIndex } from '../lib/agent-workspace';
import { splitToolCode } from '../lib/tool-code';
import { AgentHighlightedCode } from './AgentHighlightedCode';
import { AgentMarkdown } from './AgentMarkdown';

type Props = {
  snapshot: AgentSnapshot;
  /** Number of cells in the open notebook, used to clamp append-proposal jumps. */
  cellCount?: number;
  onSend(prompt: string): void;
  onStop(): void;
  onApprove(id: string, decision: ApprovalDecision): void;
  onResolveEdit(id: string, decision: EditDecision): void;
  onSetApprovalMode?(mode: ApprovalMode): void;
  onJumpToCell(index: number): void;
  onReset(): void;
  onOpenSettings(): void;
};

function approvalTitle(toolName: string): string {
  switch (toolName) {
    case 'notebook_run_cells':
      return 'Run notebook cells?';
    case 'notebook_run_all':
      return 'Restart and run all cells?';
    case 'notebook_publish':
      return 'Publish notebook as a page?';
    case 'shell_run':
      return 'Run shell command?';
    case 'file_write':
      return 'Write workspace file?';
    default:
      return 'Run code in kernel?';
  }
}

function sessionButtonLabel(approval: PendingApproval): string | null {
  if (approval.safetyValve) {
    return approval.safetyValve.canContinueAuto ? 'Continue auto-run' : null;
  }
  switch (approval.scope) {
    case 'kernel':
      return 'Allow kernel runs';
    case 'file_write':
      return 'Allow file writes';
    case 'shell':
      return 'Allow shell (safe)';
    default:
      return 'Allow for this session';
  }
}

function scopeLabel(scope: ApprovalScope): string {
  switch (scope) {
    case 'kernel':
      return 'kernel';
    case 'file_write':
      return 'files';
    case 'shell':
      return 'shell';
  }
}

function toolLabel(name: string): string {
  switch (name) {
    case 'notebook_read':
      return 'Read notebook';
    case 'code_check':
      return 'Check code';
    case 'code_inspect':
      return 'Inspect name';
    case 'code_complete':
      return 'Complete code';
    case 'code_definition':
      return 'Find definition';
    case 'data_query':
      return 'Query data';
    case 'reference_read':
      return 'Read reference';
    case 'notebook_edit':
      return 'Edit notebook';
    case 'notebook_run_cells':
      return 'Run notebook cells';
    case 'notebook_run_all':
      return 'Run all cells';
    case 'notebook_publish':
      return 'Publish notebook';
    case 'kernel_execute':
      return 'Run in kernel';
    case 'shell_run':
      return 'Run shell command';
    case 'file_list':
      return 'List files';
    case 'file_read':
      return 'Read file';
    case 'file_write':
      return 'Write file';
    case 'skill_read':
      return 'Read skill';
    default:
      return name;
  }
}

function editLabel(edit: PendingEdit): string {
  const kind = edit.cellType === 'markdown' ? 'Markdown' : 'code';
  if (edit.op === 'insert') return `Insert ${kind} cell at ${edit.index}`;
  if (edit.op === 'delete') return `Delete ${kind} cell ${edit.index}`;
  if (edit.collapse !== undefined) {
    // `collapse` alone keeps the source: the edit only folds or unfolds (#1150).
    const fold = edit.collapse ? 'fold' : 'unfold';
    if (edit.proposedSource === edit.originalSource) {
      return `${edit.collapse ? 'Fold' : 'Unfold'} ${kind} cell ${edit.index}`;
    }
    return `Edit and ${fold} ${kind} cell ${edit.index}`;
  }
  return `Edit ${kind} cell ${edit.index}`;
}

function formatArgs(name: string, args: Record<string, unknown>): string {
  if (name === 'notebook_run_all') return 'All cells, after a kernel restart';
  if (name === 'notebook_publish') {
    const code = typeof args.code === 'string' ? args.code : 'folded';
    const byline = typeof args.byline === 'string' ? args.byline.trim() : '';
    return byline ? `Code: ${code}\nByline: ${byline}` : `Code: ${code}`;
  }
  if (typeof args.code === 'string') return args.code;
  if (typeof args.command === 'string') return args.command;
  if (Array.isArray(args.indices)) {
    return `Cells: ${args.indices.join(', ')}`;
  }
  try {
    return JSON.stringify(args, null, 2);
  } catch {
    return '';
  }
}

function ToolCallRow({ call, kernelLanguage }: { call: AgentToolCall; kernelLanguage?: string }) {
  // A call that recorded the language it ran in keeps it after the notebook's
  // kernel changes (#1146); older calls use the current one.
  const split = splitToolCode(call.name, call.arguments, call.language ?? kernelLanguage);
  const argsText = split.code ? split.rest : formatArgs(call.name, call.arguments);
  return (
    <details className={`agent-tool agent-tool-${call.status}`}>
      <summary className="agent-tool-summary">
        <span className="agent-tool-name">{toolLabel(call.name)}</span>
        <span className="agent-tool-status">{call.status}</span>
      </summary>
      <div className="agent-tool-body">
        {split.code && (
          <pre className="agent-code-block">
            <AgentHighlightedCode code={split.code.code} info={split.code.language} />
          </pre>
        )}
        {argsText && <pre className="agent-code-block">{argsText}</pre>}
        {call.output && (
          <pre className={`agent-code-block${call.isError ? ' agent-code-error' : ''}`}>
            {call.output}
          </pre>
        )}
      </div>
    </details>
  );
}

function MessageBubble({
  message,
  kernelLanguage,
}: {
  message: AgentMessage;
  kernelLanguage?: string;
}) {
  const hasText = message.text.trim().length > 0;
  return (
    <article
      className={`agent-msg agent-msg-${message.role}${message.streaming ? ' is-streaming' : ''}`}
      aria-label={message.role === 'user' ? 'You' : 'Agent'}
    >
      {hasText &&
        (message.role === 'user' ? (
          <div className="agent-msg-text">{message.text}</div>
        ) : (
          <AgentMarkdown text={message.text} />
        ))}
      {message.streaming && !hasText && (
        <div className="agent-msg-text agent-thinking">Thinking…</div>
      )}
      {message.toolCalls && message.toolCalls.length > 0 && (
        <div className="agent-tools">
          {message.toolCalls.map(tc => (
            <ToolCallRow key={tc.id} call={tc} kernelLanguage={kernelLanguage} />
          ))}
        </div>
      )}
    </article>
  );
}

/**
 * Built-in Agent panel (#123, #249, #1121), loaded lazily only when enabled in
 * Settings and opened. Shows conversation transcript, collapsible tool calls,
 * interactive approval mode switcher, inline approval cards with safety-valve
 * notices, pending cell edit controls, and the prompt composer.
 */
export function AgentPanel({
  snapshot,
  cellCount,
  onSend,
  onStop,
  onApprove,
  onResolveEdit,
  onSetApprovalMode,
  onJumpToCell,
  onReset,
  onOpenSettings,
}: Props) {
  const [draft, setDraft] = useState('');
  const endRef = useRef<HTMLDivElement>(null);
  const running = snapshot.status === 'running';
  const modeInfo = approvalModeInfo(snapshot.approvalMode);
  const autoPausedUntrusted = Boolean(snapshot.untrustedNotebook) && snapshot.sessionAllowed;
  const modeTooltip = autoPausedUntrusted
    ? `${modeInfo.name} — paused because this notebook is untrusted`
    : snapshot.approvalMode === 'ask'
      ? modeInfo.description
      : `${modeInfo.description} (${snapshot.autoRunCount}/${snapshot.maxAutoRuns} auto-runs used on this request)`;

  useEffect(() => {
    // The style outlives the panel: reference pages mount it too. Loading it
    // on demand keeps CodeMirror out of the panel's first render.
    let cancelled = false;
    import('../lib/code-highlight')
      .then(({ mountSyntaxHighlightStyles }) => {
        if (!cancelled) mountSyntaxHighlightStyles();
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    endRef.current?.scrollIntoView?.({ block: 'end' });
  }, [snapshot.messages.length, snapshot.pendingApproval?.id, snapshot.pendingEdits.length]);

  const submit = () => {
    const text = draft.trim();
    if (!text) return;
    setDraft('');
    onSend(text);
  };

  const sessionAllowLabel = snapshot.pendingApproval
    ? sessionButtonLabel(snapshot.pendingApproval)
    : null;
  // `kernel_execute` shows its code in the notebook's language; `shell_run`
  // shows its command as Bash. Other approvals keep their plain summary.
  const approvalCode = snapshot.pendingApproval
    ? splitToolCode(
        snapshot.pendingApproval.toolName,
        snapshot.pendingApproval.arguments,
        snapshot.kernelLanguage,
      )
    : null;

  return (
    <div className="agent-panel">
      <div className="agent-meta-bar">
        <span className="agent-model-label" title={snapshot.modelLabel || 'Agent'}>
          {snapshot.modelLabel || 'Agent'}
        </span>
        <div className="agent-meta-actions">
          <select
            className={`agent-mode-select${
              autoPausedUntrusted ? ' is-paused' : snapshot.approvalMode !== 'ask' ? ' is-auto' : ''
            }`}
            aria-label="Approval mode"
            title={modeTooltip}
            value={snapshot.approvalMode}
            onChange={e => onSetApprovalMode?.(e.target.value as ApprovalMode)}
          >
            {APPROVAL_MODES.map(mode => (
              <option key={mode.id} value={mode.id}>
                {mode.shortName}
              </option>
            ))}
          </select>
          {snapshot.sessionScopes.length > 0 && (
            <button
              type="button"
              className="agent-session-badge"
              title="Click to clear session auto-approvals"
              onClick={() => onSetApprovalMode?.(snapshot.approvalMode)}
            >
              Auto: {snapshot.sessionScopes.map(scopeLabel).join(', ')} ×
            </button>
          )}
          <button
            type="button"
            className="agent-meta-button"
            title="New conversation"
            onClick={onReset}
          >
            New
          </button>
          <button
            type="button"
            className="agent-meta-button"
            title="Agent Settings"
            onClick={onOpenSettings}
          >
            Settings
          </button>
        </div>
      </div>

      <div className="agent-transcript" role="log" aria-live="polite" aria-label="Agent transcript">
        {snapshot.messages.length === 0 ? (
          <p className="inspector-empty">
            Ask the agent to read, edit, or run cells in this notebook.
          </p>
        ) : (
          snapshot.messages.map(msg => (
            <MessageBubble key={msg.id} message={msg} kernelLanguage={snapshot.kernelLanguage} />
          ))
        )}

        {snapshot.pendingApproval && (
          <section className="agent-card agent-approval" aria-label="Approval required">
            <h3 className="agent-card-title">{approvalTitle(snapshot.pendingApproval.toolName)}</h3>
            {snapshot.pendingApproval.safetyValve && (
              <p className="agent-safety-notice" role="status">
                {snapshot.pendingApproval.safetyValve.message}
              </p>
            )}
            {approvalCode?.code ? (
              <>
                <pre className="agent-code-block">
                  <AgentHighlightedCode
                    code={approvalCode.code.code}
                    info={approvalCode.code.language}
                  />
                </pre>
                {approvalCode.rest && <pre className="agent-code-block">{approvalCode.rest}</pre>}
              </>
            ) : (
              <pre className="agent-code-block">{snapshot.pendingApproval.summary}</pre>
            )}
            <div className="agent-card-actions">
              <button
                type="button"
                className="push-button primary"
                onClick={() => onApprove(snapshot.pendingApproval!.id, 'allow_once')}
              >
                Allow once
              </button>
              {sessionAllowLabel && (
                <button
                  type="button"
                  className="push-button"
                  onClick={() => onApprove(snapshot.pendingApproval!.id, 'allow_session')}
                >
                  {sessionAllowLabel}
                </button>
              )}
              <button
                type="button"
                className="push-button"
                onClick={() => onApprove(snapshot.pendingApproval!.id, 'deny')}
              >
                Decline
              </button>
            </div>
          </section>
        )}

        {snapshot.pendingEdits.map(edit => (
          <section key={edit.id} className="agent-card agent-edit" aria-label="Proposed cell edit">
            <div className="agent-card-header">
              <h3 className="agent-card-title">{editLabel(edit)}</h3>
              <button
                type="button"
                className="link-button"
                disabled={cellCount === 0}
                onClick={() => onJumpToCell(clampJumpCellIndex(edit.index, cellCount))}
              >
                Jump to cell
              </button>
            </div>
            {(edit.proposedSource ?? edit.originalSource) && (
              <pre className="agent-code-block">
                {edit.op === 'delete' ? edit.originalSource : edit.proposedSource}
              </pre>
            )}
            <div className="agent-card-actions">
              <button
                type="button"
                className="push-button primary"
                onClick={() => onResolveEdit(edit.id, 'accept')}
              >
                Accept
              </button>
              <button
                type="button"
                className="push-button"
                onClick={() => onResolveEdit(edit.id, 'reject')}
              >
                Reject
              </button>
            </div>
          </section>
        ))}

        {snapshot.error && (
          <div className="agent-error" role="alert">
            {snapshot.error}
          </div>
        )}
        <div ref={endRef} />
      </div>

      <form
        className="agent-composer"
        onSubmit={e => {
          e.preventDefault();
          submit();
        }}
      >
        <textarea
          className="agent-input"
          rows={2}
          placeholder="Ask about this notebook…"
          aria-label="Message the agent"
          value={draft}
          onChange={e => setDraft(e.target.value)}
          onKeyDown={e => {
            if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) {
              e.preventDefault();
              submit();
            }
          }}
        />
        <div className="agent-composer-actions">
          {running ? (
            <button type="button" className="push-button agent-stop" onClick={onStop}>
              Stop
            </button>
          ) : (
            <button type="submit" className="push-button primary" disabled={!draft.trim()}>
              Send
            </button>
          )}
        </div>
      </form>
    </div>
  );
}
