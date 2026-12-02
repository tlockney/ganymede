import { useEffect, useRef, useState } from 'react';
import type {
  AgentMessage,
  AgentSnapshot,
  AgentToolCall,
  ApprovalDecision,
  EditDecision,
  PendingEdit,
} from '@ganymede-ui/agent/types';
import { clampJumpCellIndex } from '../lib/agent-workspace';
import { AgentMarkdown } from './AgentMarkdown';

type Props = {
  snapshot: AgentSnapshot;
  /** Number of cells in the open notebook, used to clamp append-proposal jumps. */
  cellCount?: number;
  onSend(prompt: string): void;
  onStop(): void;
  onApprove(id: string, decision: ApprovalDecision): void;
  onResolveEdit(id: string, decision: EditDecision): void;
  onJumpToCell(index: number): void;
  onReset(): void;
  onOpenSettings(): void;
};

function approvalTitle(toolName: string): string {
  switch (toolName) {
    case 'shell_run':
      return 'Run shell command?';
    case 'file_write':
      return 'Write workspace file?';
    default:
      return 'Run code in kernel?';
  }
}

function toolLabel(name: string): string {
  switch (name) {
    case 'notebook_read':
      return 'Read notebook';
    case 'notebook_edit':
      return 'Edit notebook';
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
    default:
      return name;
  }
}

function editLabel(edit: PendingEdit): string {
  const kind = edit.cellType === 'markdown' ? 'Markdown' : 'code';
  if (edit.op === 'insert') return `Insert ${kind} cell at ${edit.index}`;
  if (edit.op === 'delete') return `Delete ${kind} cell ${edit.index}`;
  return `Edit ${kind} cell ${edit.index}`;
}

function formatArgs(args: Record<string, unknown>): string {
  if (typeof args.code === 'string') return args.code;
  if (typeof args.command === 'string') return args.command;
  try {
    return JSON.stringify(args, null, 2);
  } catch {
    return '';
  }
}

function ToolCallRow({ call }: { call: AgentToolCall }) {
  const argsText = formatArgs(call.arguments);
  return (
    <details className={`agent-tool agent-tool-${call.status}`}>
      <summary className="agent-tool-summary">
        <span className="agent-tool-name">{toolLabel(call.name)}</span>
        <span className="agent-tool-status">{call.status}</span>
      </summary>
      <div className="agent-tool-body">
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

function MessageBubble({ message }: { message: AgentMessage }) {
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
            <ToolCallRow key={tc.id} call={tc} />
          ))}
        </div>
      )}
    </article>
  );
}

/**
 * Built-in Agent panel (#123, #249), loaded lazily only when enabled in
 * Settings and opened. Shows conversation transcript, collapsible tool calls,
 * inline approval cards for code/shell execution, pending cell edit controls,
 * and the prompt composer.
 */
export function AgentPanel({
  snapshot,
  cellCount,
  onSend,
  onStop,
  onApprove,
  onResolveEdit,
  onJumpToCell,
  onReset,
  onOpenSettings,
}: Props) {
  const [draft, setDraft] = useState('');
  const endRef = useRef<HTMLDivElement>(null);
  const running = snapshot.status === 'running';

  useEffect(() => {
    endRef.current?.scrollIntoView?.({ block: 'end' });
  }, [snapshot.messages.length, snapshot.pendingApproval?.id, snapshot.pendingEdits.length]);

  const submit = () => {
    const text = draft.trim();
    if (!text) return;
    setDraft('');
    onSend(text);
  };

  return (
    <div className="agent-panel">
      <div className="agent-meta-bar">
        <span className="agent-model-label" title={snapshot.modelLabel || 'Agent'}>
          {snapshot.modelLabel || 'Agent'}
        </span>
        <div className="agent-meta-actions">
          {snapshot.sessionAllowed && (
            <span
              className="agent-session-badge"
              title="Code, shell commands, and file writes run without asking for the rest of this conversation"
            >
              Auto-run
            </span>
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
          snapshot.messages.map(msg => <MessageBubble key={msg.id} message={msg} />)
        )}

        {snapshot.pendingApproval && (
          <section className="agent-card agent-approval" aria-label="Approval required">
            <h3 className="agent-card-title">{approvalTitle(snapshot.pendingApproval.toolName)}</h3>
            <pre className="agent-code-block">{snapshot.pendingApproval.summary}</pre>
            <div className="agent-card-actions">
              <button
                type="button"
                className="push-button primary"
                onClick={() => onApprove(snapshot.pendingApproval!.id, 'allow_once')}
              >
                Allow once
              </button>
              <button
                type="button"
                className="push-button"
                onClick={() => onApprove(snapshot.pendingApproval!.id, 'allow_session')}
              >
                Allow for this session
              </button>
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
