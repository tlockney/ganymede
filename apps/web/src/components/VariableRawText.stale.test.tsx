import '../test/notebook-env';
import { act, render, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { HighlightRun } from '../lib/code-highlight';
import { MAX_HIGHLIGHTED_CODE_LENGTH } from '../lib/highlight-limits';
import { VariableRawText } from './VariableRawText';

// The grammar chunk is replaced so the test decides when each highlight resolves.
const pending = new Map<string, (runs: HighlightRun[] | null) => void>();
const failing = new Map<string, (error: Error) => void>();
vi.mock('../lib/code-highlight', () => ({
  mountSyntaxHighlightStyles: () => {},
  resolveCodeLanguage: () => ({ name: 'json' }),
  highlightCodeRuns: (code: string) =>
    new Promise<HighlightRun[] | null>((resolve, reject) => {
      pending.set(code, resolve);
      failing.set(code, reject);
    }),
}));

describe('VariableRawText stale highlights (#1196)', () => {
  it('drops a highlight for earlier text that resolves after the text changed', async () => {
    const first = '{"first": 1}';
    const second = '{"second": 2}';
    const view = render(<VariableRawText text={first} kind="json" />);
    await waitFor(() => expect(pending.has(first)).toBe(true));
    view.rerender(<VariableRawText text={second} kind="json" />);
    await waitFor(() => expect(pending.has(second)).toBe(true));

    await act(async () => {
      pending.get(second)?.([{ text: second, className: 'tok-new' }]);
    });
    await waitFor(() => expect(view.container.querySelector('.tok-new')).not.toBeNull());

    // The first highlight arrives last: it must change nothing.
    await act(async () => {
      pending.get(first)?.([{ text: first, className: 'tok-old' }]);
    });
    expect(view.container.querySelector('.tok-old')).toBeNull();
    expect(view.container.querySelector('.tok-new')?.textContent).toBe(second);
    expect(view.container.textContent).toBe(second);
  });

  it('shows the new text, not the old highlighted text, while the new highlight is pending', async () => {
    const first = '{"first": 1}';
    const second = '{"second": 2}';
    const view = render(<VariableRawText text={first} kind="json" />);
    await waitFor(() => expect(pending.has(first)).toBe(true));
    await act(async () => {
      pending.get(first)?.([{ text: first, className: 'tok-old' }]);
    });
    await waitFor(() => expect(view.container.querySelector('.tok-old')).not.toBeNull());

    view.rerender(<VariableRawText text={second} kind="json" />);
    // The second highlight has not resolved: the DOM is the new text, none of the old.
    expect(view.container.textContent).toBe(second);
    expect(view.container.querySelector('.tok-old')).toBeNull();
  });

  it('shows the text as it is when the highlighter fails to load', async () => {
    const text = '{"broken": true}';
    const view = render(<VariableRawText text={text} kind="json" />);
    await waitFor(() => expect(failing.has(text)).toBe(true));
    await act(async () => {
      failing.get(text)?.(new Error('chunk failed'));
    });
    expect(view.container.textContent).toBe(text);
    expect(view.container.querySelector('span')).toBeNull();
  });

  it('shows text that has no grammar as it is', async () => {
    const text = '{"plain": true}';
    const view = render(<VariableRawText text={text} kind="json" />);
    await waitFor(() => expect(pending.has(text)).toBe(true));
    await act(async () => {
      pending.get(text)?.(null);
    });
    expect(view.container.textContent).toBe(text);
    expect(view.container.querySelector('span')).toBeNull();
  });

  it('does not load the highlighter for JSON above the limit', async () => {
    const big = `[${'1,'.repeat(MAX_HIGHLIGHTED_CODE_LENGTH)}1]`;
    const view = render(<VariableRawText text={big} kind="json" />);
    await new Promise(resolve => setTimeout(resolve, 100));
    expect(pending.has(big)).toBe(false);
    expect(view.container.textContent).toBe(big);
  });
});
