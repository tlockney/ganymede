import '../test/notebook-env';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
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
    approvalMode: 'ask',
    sessionScopes: [],
    autoRunCount: 0,
    maxAutoRuns: 8,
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
    onSetApprovalMode: vi.fn(),
    onJumpToCell: vi.fn(),
    onReset: vi.fn(),
    onOpenSettings: vi.fn(),
  };
  const view = render(<AgentPanel snapshot={snapshot(over)} cellCount={cellCount} {...handlers} />);
  return { ...view, ...handlers };
}

describe('AgentPanel', () => {
  it('renders empty state, sends prompt on Enter, and inserts newline on Shift+Enter', async () => {
    const { onSend, onReset, onOpenSettings, onSetApprovalMode } = renderPanel();
    expect(screen.getByText('Anthropic · claude-sonnet-5-5')).toBeInTheDocument();
    expect(screen.getByText(/Ask the agent to read/)).toBeInTheDocument();

    const modeSelect = screen.getByRole('combobox', { name: 'Approval mode' });
    expect(modeSelect).toHaveValue('ask');
    await userEvent.selectOptions(modeSelect, 'notebook');
    expect(onSetApprovalMode).toHaveBeenCalledWith('notebook');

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

  it('shows transcript, collapsible tool calls, active mode, and Stop button while running', async () => {
    const { onStop, onSetApprovalMode } = renderPanel({
      status: 'running',
      sessionAllowed: true,
      approvalMode: 'ask',
      sessionScopes: ['kernel'],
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
            {
              id: 'tc-2',
              name: 'notebook_run_cells',
              arguments: { indices: [2, 6] },
              status: 'running',
            },
          ],
        },
      ],
    });

    const scopePill = screen.getByRole('button', { name: /Auto: kernel/ });
    await userEvent.click(scopePill);
    expect(onSetApprovalMode).toHaveBeenCalledWith('ask');

    expect(screen.getByText('Inspect the data')).toBeInTheDocument();
    expect(screen.getByText('Reading the notebook now.')).toBeInTheDocument();
    expect(screen.getByText('Read notebook')).toBeInTheDocument();
    expect(screen.getByText('Run notebook cells')).toBeInTheDocument();
    expect(screen.getByText('Cells: 2, 6')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Stop' }));
    expect(onStop).toHaveBeenCalledOnce();
  });

  it('names the code tools’ calls (#1151)', () => {
    renderPanel({
      messages: [
        {
          id: '1',
          role: 'assistant',
          text: '',
          toolCalls: [
            { id: 'a', name: 'code_check', arguments: { cell: 2 }, status: 'done' },
            { id: 'b', name: 'code_inspect', arguments: { code: 'total' }, status: 'done' },
            { id: 'c', name: 'code_complete', arguments: { code: 'total.' }, status: 'done' },
            {
              id: 'd',
              name: 'code_definition',
              arguments: { cell: 2, line: 1, column: 7 },
              status: 'done',
            },
            { id: 'e', name: 'data_query', arguments: { sql: 'select 1' }, status: 'done' },
            { id: 'f', name: 'reference_read', arguments: { page: 'jupyter' }, status: 'done' },
          ],
        },
      ],
    });

    for (const label of [
      'Check code',
      'Inspect name',
      'Complete code',
      'Find definition',
      'Query data',
      'Read reference',
    ]) {
      expect(screen.getByText(label)).toBeInTheDocument();
    }
  });

  it('clears extra session scopes without downgrading approvalMode (#1121)', async () => {
    const { onSetApprovalMode } = renderPanel({
      status: 'idle',
      approvalMode: 'notebook',
      sessionScopes: ['shell'],
      sessionAllowed: true,
    });

    await userEvent.click(screen.getByRole('button', { name: /Auto: shell/ }));
    expect(onSetApprovalMode).toHaveBeenCalledWith('notebook');
  });

  it('names folds and unfolds on edit proposals', () => {
    renderPanel({
      status: 'running',
      pendingEdits: [
        {
          id: 'fold',
          op: 'replace',
          index: 1,
          cellType: 'code',
          originalSource: 'x = 1',
          proposedSource: 'x = 1',
          collapse: true,
        },
        {
          id: 'unfold',
          op: 'replace',
          index: 2,
          cellType: 'code',
          originalSource: 'y = 1',
          proposedSource: 'y = 1',
          collapse: false,
        },
        {
          id: 'edit-fold',
          op: 'replace',
          index: 3,
          cellType: 'code',
          originalSource: 'z = 1',
          proposedSource: 'z = 2',
          collapse: true,
        },
      ],
    });

    expect(screen.getByText('Fold code cell 1')).toBeInTheDocument();
    expect(screen.getByText('Unfold code cell 2')).toBeInTheDocument();
    expect(screen.getByText('Edit and fold code cell 3')).toBeInTheDocument();
  });

  it('renders inline approval actions and pending edit cards', async () => {
    const { onApprove, onResolveEdit, onJumpToCell } = renderPanel({
      status: 'running',
      pendingApproval: {
        id: 'approval-1',
        toolName: 'shell_run',
        scope: 'shell',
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
    await userEvent.click(screen.getByRole('button', { name: 'Allow shell (safe)' }));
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

  it('names and describes the agent’s run-all and publish calls, and asks before each (#1150)', async () => {
    renderPanel({
      status: 'running',
      messages: [
        {
          id: '1',
          role: 'assistant',
          text: 'Checking the notebook.',
          toolCalls: [
            { id: 'tc-a', name: 'notebook_run_all', arguments: {}, status: 'done' },
            {
              id: 'tc-b',
              name: 'notebook_publish',
              arguments: { code: 'shown', byline: '3 December 2026' },
              status: 'done',
            },
          ],
        },
      ],
      pendingApproval: {
        id: 'apr-publish',
        toolName: 'notebook_publish',
        scope: 'file_write',
        summary: 'Code: folded',
        arguments: {},
      },
    });

    expect(screen.getByText('Run all cells')).toBeInTheDocument();
    expect(screen.getByText('All cells, after a kernel restart')).toBeInTheDocument();
    expect(screen.getByText('Publish notebook')).toBeInTheDocument();
    expect(screen.getByText('Code: shown Byline: 3 December 2026')).toBeInTheDocument();
    expect(screen.getByText('Publish notebook as a page?')).toBeInTheDocument();
  });

  it('renders safety-valve notices, hides session bypass on hard valves, and shows Continue auto-run on soft valves (#1121)', async () => {
    const { onApprove, rerender } = renderPanel({
      status: 'running',
      approvalMode: 'full',
      sessionAllowed: true,
      pendingApproval: {
        id: 'apr-hard',
        toolName: 'shell_run',
        scope: 'shell',
        summary: 'rm -rf build/',
        arguments: { command: 'rm -rf build/' },
        safetyValve: {
          reason: 'destructive_command',
          message: 'Safety valve: command deletes files.',
          canContinueAuto: false,
        },
      },
    });

    expect(screen.getByRole('status')).toHaveTextContent('Safety valve: command deletes files.');
    expect(screen.queryByRole('button', { name: /Allow shell|Continue/ })).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Allow once' }));
    expect(onApprove).toHaveBeenCalledWith('apr-hard', 'allow_once');

    rerender(
      <AgentPanel
        snapshot={snapshot({
          status: 'running',
          approvalMode: 'notebook',
          sessionAllowed: true,
          pendingApproval: {
            id: 'apr-soft',
            toolName: 'notebook_run_cells',
            scope: 'kernel',
            summary: 'Cells 2, 6',
            arguments: { indices: [2, 6] },
            safetyValve: {
              reason: 'budget_exceeded',
              message: 'Safety valve: reached 8 auto-runs on this request.',
              canContinueAuto: true,
            },
          },
        })}
        onSend={vi.fn()}
        onStop={vi.fn()}
        onApprove={onApprove}
        onResolveEdit={vi.fn()}
        onSetApprovalMode={vi.fn()}
        onJumpToCell={vi.fn()}
        onReset={vi.fn()}
        onOpenSettings={vi.fn()}
      />,
    );

    expect(screen.getByText('Run notebook cells?')).toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('reached 8 auto-runs');
    await userEvent.click(screen.getByRole('button', { name: 'Continue auto-run' }));
    expect(onApprove).toHaveBeenCalledWith('apr-soft', 'allow_session');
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
          scope: 'file_write',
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
    expect(screen.getByRole('button', { name: 'Allow file writes' })).toBeInTheDocument();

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

  it('renders assistant replies as Markdown, keeps user messages plain text, and omits whitespace-only text', () => {
    const { container } = renderPanel({
      status: 'running',
      messages: [
        { id: 'u1', role: 'user', text: 'Keep **literal** `syntax`\nSecond line' },
        {
          id: 'a1',
          role: 'assistant',
          text: '\n\n',
          toolCalls: [
            {
              id: 'tc-empty',
              name: 'notebook_read',
              arguments: {},
              status: 'done',
            },
          ],
        },
        {
          id: 'a2',
          role: 'assistant',
          text: 'Summary for **TypeScript** on `cdp-kernel`.\n\n| Cell | Type |\n|---|---|\n| 0 | code |',
        },
        {
          id: 'a3',
          role: 'assistant',
          text: '   \n\n',
          streaming: true,
        },
      ],
    });

    const articles = container.querySelectorAll('article.agent-msg');
    expect(articles).toHaveLength(4);

    // User bubble keeps raw Markdown syntax and newlines untouched.
    expect(articles[0]?.querySelector('strong')).toBeNull();
    expect(articles[0]?.querySelector('code')).toBeNull();
    expect(articles[0]?.querySelector('.agent-msg-text')?.textContent).toBe(
      'Keep **literal** `syntax`\nSecond line',
    );

    // Whitespace-only finished assistant turn omits empty text wrapper above tool calls.
    expect(articles[1]?.querySelector('.agent-md')).toBeNull();
    expect(articles[1]?.querySelector('.agent-msg-text')).toBeNull();
    expect(articles[1]).toHaveTextContent('Read notebook');

    // Assistant reply renders rich Markdown elements.
    expect(articles[2]?.querySelector('strong')?.textContent).toBe('TypeScript');
    expect(articles[2]?.querySelector('code')?.textContent).toBe('cdp-kernel');
    expect(articles[2]?.querySelector('table')).toBeInTheDocument();

    // Streaming whitespace-only turn still shows Thinking… rather than an empty bubble.
    expect(articles[3]?.querySelector('.agent-md')).toBeNull();
    expect(articles[3]?.querySelector('.agent-thinking')?.textContent).toBe('Thinking…');
  });

  it('highlights kernel_execute code in the notebook language, outside the JSON (#1139)', async () => {
    const code = 'const answer = 42;';
    const { container } = renderPanel({
      kernelLanguage: 'typescript',
      messages: [
        {
          id: 'a1',
          role: 'assistant',
          text: '',
          toolCalls: [
            {
              id: 'tc-exec',
              name: 'kernel_execute',
              arguments: { code, timeout: 30 },
              status: 'done',
            },
          ],
        },
      ],
    });

    // The first highlight in this file loads the grammar cold.
    await waitFor(
      () => {
        expect(container.querySelectorAll('.agent-tool-body code span').length).toBeGreaterThan(0);
      },
      { timeout: 5000 },
    );
    const blocks = container.querySelectorAll('.agent-tool-body .agent-code-block');
    expect(blocks[0]?.textContent).toBe(code);
    // Other arguments stay in the JSON block, which no longer carries `code`.
    expect(blocks[1]?.textContent).toContain('"timeout": 30');
    expect(container.textContent).not.toContain('"code"');
  });

  it('highlights the kernel_execute approval card code, outside the JSON (#1139)', async () => {
    const code = 'const answer = 42;';
    const { container } = renderPanel({
      status: 'running',
      kernelLanguage: 'typescript',
      pendingApproval: {
        id: 'approval-exec',
        toolName: 'kernel_execute',
        scope: 'kernel',
        summary: code,
        arguments: { code, timeout: 30 },
      },
    });

    await waitFor(() => {
      expect(container.querySelectorAll('.agent-approval code span').length).toBeGreaterThan(0);
    });
    const blocks = container.querySelectorAll('.agent-approval .agent-code-block');
    expect(blocks).toHaveLength(2);
    expect(blocks[0]?.textContent).toBe(code);
    expect(blocks[1]?.textContent).toContain('"timeout": 30');
    expect(blocks[1]?.textContent).not.toContain('"code"');
  });

  it('mounts the notebook highlight style for the panel (#1139)', async () => {
    document.head.querySelector('style[data-reference-highlight]')?.remove();
    renderPanel();
    await waitFor(() => {
      expect(document.head.querySelector('style[data-reference-highlight]')).not.toBeNull();
    });
  });

  it('highlights shell_run commands as Bash and leaves unknown kernel languages plain', async () => {
    const bash = 'for f in *.md; do echo "$f"; done';
    const { container } = renderPanel({
      kernelLanguage: 'nonsuch',
      messages: [
        {
          id: 'a1',
          role: 'assistant',
          text: '',
          toolCalls: [
            { id: 'tc-a', name: 'shell_run', arguments: { command: bash }, status: 'done' },
            {
              id: 'tc-b',
              name: 'kernel_execute',
              arguments: { code: 'const x = 1' },
              status: 'done',
            },
          ],
        },
      ],
    });

    await waitFor(() => {
      expect(container.querySelectorAll('.agent-tool-body code span').length).toBeGreaterThan(0);
    });
    // The Bash command is colored; the unknown kernel language renders plain.
    const codes = container.querySelectorAll('.agent-tool-body code');
    expect(codes[0]?.textContent).toBe(bash);
    // A keyword, so the block would have spans if `nonsuch` resolved.
    expect(codes[1]?.textContent).toBe('const x = 1');
    expect(codes[1]?.querySelectorAll('span')).toHaveLength(0);
  });
  it('highlights a kernel_execute card in the language it ran in, else the current one (#1146)', async () => {
    const { container } = renderPanel({
      // The notebook's kernel is now one with no grammar.
      kernelLanguage: 'nonsuch',
      messages: [
        {
          id: 'a1',
          role: 'assistant',
          text: '',
          toolCalls: [
            {
              id: 'tc-then',
              name: 'kernel_execute',
              arguments: { code: 'const x = 1' },
              status: 'done',
              language: 'typescript',
            },
            {
              id: 'tc-old',
              name: 'kernel_execute',
              arguments: { code: 'const y = 2' },
              status: 'done',
            },
          ],
        },
      ],
    });

    // The grammar may load cold when this test runs alone.
    await waitFor(
      () => {
        expect(container.querySelectorAll('.agent-tool-body code span').length).toBeGreaterThan(0);
      },
      { timeout: 5000 },
    );
    const codes = container.querySelectorAll('.agent-tool-body code');
    // The call that recorded TypeScript keeps its colors.
    expect(codes[0]?.textContent).toBe('const x = 1');
    expect(codes[0]?.querySelectorAll('span').length).toBeGreaterThan(0);
    // A call from before #1146 follows the current kernel, as it did.
    expect(codes[1]?.textContent).toBe('const y = 2');
    expect(codes[1]?.querySelectorAll('span')).toHaveLength(0);
  });
});
