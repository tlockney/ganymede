import { act, render, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { HighlightRun } from '../lib/code-highlight';
import { AgentHighlightedCode } from './AgentHighlightedCode';

/**
 * A streaming fence re-renders on every chunk. These tests hold the grammar's
 * promise open to see what the block shows *while* the new highlight is
 * pending — the state that used to flash plain.
 */

type Resolve = (runs: readonly HighlightRun[] | null) => void;

const { pending } = vi.hoisted(() => ({ pending: [] as Resolve[] }));

vi.mock('../lib/code-highlight', () => ({
  resolveCodeLanguage: (info: string) => (info === 'ts' ? { name: 'TypeScript' } : null),
  highlightCodeRuns: () =>
    new Promise<readonly HighlightRun[] | null>(resolve => {
      pending.push(resolve);
    }),
}));

function keywordRun(text: string): HighlightRun {
  return { text, className: 'tok-keyword' };
}

describe('AgentHighlightedCode streaming', () => {
  it('keeps the previous runs while a longer version of the code is pending', async () => {
    const first = 'const x = 1;';
    const { container, rerender } = render(<AgentHighlightedCode code={first} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    await act(async () =>
      pending.shift()!([keywordRun('const'), { text: ' x = 1;', className: '' }]),
    );
    expect(container.querySelectorAll('code span')).toHaveLength(1);

    // The reply streams one line more; its highlight is still pending.
    const next = 'const x = 1;\nconst y = 2;';
    rerender(<AgentHighlightedCode code={next} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));

    const code = container.querySelector('code')!;
    expect(code.textContent).toBe(next);
    // The old result covers the unchanged prefix; the new tail is plain text.
    expect(code.querySelectorAll('span')).toHaveLength(1);
    expect(code.querySelector('span')?.textContent).toBe('const');
    expect(code.lastChild?.nodeType).toBe(Node.TEXT_NODE);
    expect(code.lastChild?.textContent).toBe('\nconst y = 2;');

    // When the new parse lands, the whole block is highlighted.
    await act(async () =>
      pending.shift()!([
        keywordRun('const'),
        { text: ' x = 1;\n', className: '' },
        keywordRun('const'),
        { text: ' y = 2;', className: '' },
      ]),
    );
    expect(container.querySelectorAll('code span')).toHaveLength(2);
    expect(container.querySelector('code')?.textContent).toBe(next);
  });

  it('keeps the shared runs when the code gets shorter (closing fence in pieces)', async () => {
    // Lezer briefly counts a half-arrived closing fence as code.
    const first = 'const x = 1;\n``';
    const { container, rerender } = render(<AgentHighlightedCode code={first} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    await act(async () =>
      pending.shift()!([keywordRun('const'), { text: ' x = 1;\n``', className: '' }]),
    );

    rerender(<AgentHighlightedCode code={'const x = 1;'} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    const code = container.querySelector('code')!;
    expect(code.textContent).toBe('const x = 1;');
    expect(code.querySelector('span')?.textContent).toBe('const');
    await act(async () => pending.shift()!(null));
  });

  it('shows plain text when the pending code does not extend the old result', async () => {
    const first = 'const x = 1;';
    const { container, rerender } = render(<AgentHighlightedCode code={first} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    await act(async () =>
      pending.shift()!([keywordRun('const'), { text: ' x = 1;', className: '' }]),
    );

    // An edit, not a stream: the old runs describe different text.
    rerender(<AgentHighlightedCode code={'let z = 3;'} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    expect(container.querySelectorAll('code span')).toHaveLength(0);
    expect(container.querySelector('code')?.textContent).toBe('let z = 3;');
  });

  it('ignores a result for code that is no longer displayed', async () => {
    const first = 'const x = 1;';
    const { container, rerender } = render(<AgentHighlightedCode code={first} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));
    const stale = pending.shift()!;

    // Stream on before the first parse finishes.
    const next = 'const x = 1;\nconst y = 2;';
    rerender(<AgentHighlightedCode code={next} info="ts" />);
    await waitFor(() => expect(pending).toHaveLength(1));

    // The abandoned parse must not color the new code.
    await act(async () => stale([keywordRun('const'), { text: ' x = 1;', className: '' }]));
    expect(container.querySelectorAll('code span')).toHaveLength(0);
    expect(container.querySelector('code')?.textContent).toBe(next);
  });
});
