import { fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type { AgentSnapshot } from '@ganymede-ui/agent/types';
import { clampJumpCellIndex } from '../lib/agent-workspace';
import { AgentPanel } from './AgentPanel';

function snapshot(over: Partial<AgentSnapshot> = {}): AgentSnapshot {
  return {
    enabled: true,
    status: 'idle',
    messages: [],
    pendingApproval: null,
    pendingEdits: [],
    sessionAllowed: false,
    modelLabel: 'Anthropic · claude-sonnet-5-5',
    ...over,
  };
}

function renderPanel(over: Partial<AgentSnapshot> = {}, cellCount?: number) {
  const handlers = {
    onSend: vi.fn(),
    onStop: vi.fn(),
    onApprove: vi.fn(),
    onResolveEdit: vi.fn(),
    onJumpToCell: vi.fn(),
    onReset: vi.fn(),
    onOpenSettings: vi.fn(),
  };
  const view = render(<AgentPanel snapshot={snapshot(over)} cellCount={cellCount} {...handlers} />);
  return { ...view, ...handlers };
}

describe('AgentPanel', () => {
  it('renders empty state, sends prompt on Enter, and inserts newline on Shift+Enter', async () => {
    const { onSend, onReset, onOpenSettings } = renderPanel();
    expect(screen.getByText('Anthropic · claude-sonnet-5-5')).toBeInTheDocument();
    expect(screen.getByText(/Ask the agent to read/)).toBeInTheDocument();

    const input = screen.getByRole('textbox', { name: 'Message the agent' });
    await userEvent.type(input, 'Line 1{Shift>}{Enter}{/Shift}Line 2');
    expect(onSend).not.toHaveBeenCalled();
    expect(input).toHaveValue('Line 1\nLine 2');

    await userEvent.keyboard('{Enter}');
    expect(onSend).toHaveBeenCalledWith('Line 1\nLine 2');
    expect(input).toHaveValue('');

    await userEvent.click(screen.getByRole('button', { name: 'New' }));
    expect(onReset).toHaveBeenCalledOnce();
    await userEvent.click(screen.getByRole('button', { name: 'Settings' }));
    expect(onOpenSettings).toHaveBeenCalledOnce();
  });

  it('shows transcript, collapsible tool calls, and Stop button while running', async () => {
    const { onStop } = renderPanel({
      status: 'running',
      sessionAllowed: true,
      messages: [
        { id: '1', role: 'user', text: 'Inspect the data' },
        {
          id: '2',
          role: 'assistant',
          text: 'Reading the notebook now.',
          streaming: true,
          toolCalls: [
            {
              id: 'tc-1',
              name: 'notebook_read',
              arguments: {},
              status: 'done',
              output: '--- cell 0 (code) ---\nconst x = 1;',
            },
          ],
        },
      ],
    });

    expect(screen.getByText('Auto-run')).toBeInTheDocument();
    expect(screen.getByText('Inspect the data')).toBeInTheDocument();
    expect(screen.getByText('Reading the notebook now.')).toBeInTheDocument();
    expect(screen.getByText('Read notebook')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Stop' }));
    expect(onStop).toHaveBeenCalledOnce();
  });

  it('renders inline approval actions and pending edit cards', async () => {
    const { onApprove, onResolveEdit, onJumpToCell } = renderPanel({
      status: 'running',
      pendingApproval: {
        id: 'approval-1',
        toolName: 'shell_run',
        summary: 'ls -la',
        arguments: { command: 'ls -la' },
      },
      pendingEdits: [
        {
          id: 'edit-1',
          op: 'replace',
          index: 2,
          cellType: 'code',
          originalSource: 'x = 1',
          proposedSource: 'x = 2',
        },
      ],
      error: 'Something happened',
    });

    expect(screen.getByText('Run shell command?')).toBeInTheDocument();
    expect(screen.getByText('ls -la')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Allow once' }));
    expect(onApprove).toHaveBeenCalledWith('approval-1', 'allow_once');
    await userEvent.click(screen.getByRole('button', { name: 'Allow for this session' }));
    expect(onApprove).toHaveBeenCalledWith('approval-1', 'allow_session');
    await userEvent.click(screen.getByRole('button', { name: 'Decline' }));
    expect(onApprove).toHaveBeenCalledWith('approval-1', 'deny');

    await userEvent.click(screen.getByRole('button', { name: 'Jump to cell' }));
    expect(onJumpToCell).toHaveBeenCalledWith(2);
    await userEvent.click(screen.getByRole('button', { name: 'Accept' }));
    expect(onResolveEdit).toHaveBeenCalledWith('edit-1', 'accept');
    await userEvent.click(screen.getByRole('button', { name: 'Reject' }));
    expect(onResolveEdit).toHaveBeenCalledWith('edit-1', 'reject');

    expect(screen.getByRole('alert')).toHaveTextContent('Something happened');
  });

  it('shows file_write approval title, clamps append-proposal jumps, and ignores IME Enter', async () => {
    expect(clampJumpCellIndex(3, 3)).toBe(2);
    expect(clampJumpCellIndex(0, 3)).toBe(0);
    expect(clampJumpCellIndex(2, undefined)).toBe(2);

    const { onSend, onJumpToCell } = renderPanel(
      {
        status: 'idle',
        pendingApproval: {
          id: 'apr-write',
          toolName: 'file_write',
          summary: 'notes.txt (12 chars)',
          arguments: { path: 'notes.txt', content: 'hello world!' },
        },
        pendingEdits: [
          {
            id: 'edit-append',
            op: 'insert',
            index: 3,
            cellType: 'code',
            proposedSource: 'print("tail")',
          },
        ],
      },
      3,
    );

    expect(screen.getByText('Write workspace file?')).toBeInTheDocument();
    expect(screen.getByText('notes.txt (12 chars)')).toBeInTheDocument();

    // Append proposal at index === cellCount (3) clamps to last existing cell (2).
    await userEvent.click(screen.getByRole('button', { name: 'Jump to cell' }));
    expect(onJumpToCell).toHaveBeenCalledWith(2);

    // Enter while IME composition is active must not submit a partial message.
    const input = screen.getByRole('textbox', { name: 'Message the agent' });
    await userEvent.type(input, 'nihao');
    fireEvent.keyDown(input, { key: 'Enter', isComposing: true });
    expect(onSend).not.toHaveBeenCalled();
    expect(input).toHaveValue('nihao');
  });

  it('disables Jump to cell when the notebook is empty', () => {
    renderPanel(
      {
        pendingEdits: [
          {
            id: 'edit-empty',
            op: 'insert',
            index: 0,
            cellType: 'code',
            proposedSource: 'x = 1',
          },
        ],
      },
      0,
    );
    expect(screen.getByRole('button', { name: 'Jump to cell' })).toBeDisabled();
  });
});
