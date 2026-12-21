import { act, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { StrictMode } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { VariablesPanel } from './VariablesPanel';
import { pageRangeLabel, resetHideFunctionsForTests } from '../lib/variables';
import { debugKernel } from '../test/debug-kernel';

afterEach(() => {
  resetHideFunctionsForTests();
});

const rowSummary = (rows: HTMLElement[]) =>
  rows.map(r => [
    r.querySelector('.variable-toggle')?.textContent ?? '',
    r.querySelector('.variable-name')?.textContent ?? '',
    r.querySelector('.variable-value')?.textContent ?? '',
    r.querySelector('.variable-badge')?.textContent ?? '',
  ]);

describe('VariablesPanel', () => {
  it('formats page ranges without backwards intervals when count is 0', () => {
    expect(pageRangeLabel({ start: 0, count: 0, total: 0 })).toBe('0 items');
    expect(pageRangeLabel({ start: 50, count: 0, total: 120 })).toBe('0 of 120');
    expect(pageRangeLabel({ start: 50, count: 0, total: 120, truncated: true })).toBe('0 of 120+');
    expect(pageRangeLabel({ start: 0, count: 50, total: 120 })).toBe('1–50 of 120');
  });

  it('lists compact single-line rows, expands an object one level, and reads again after a run', async () => {
    let x = '1';
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: [
          { name: 'x', value: x, type: 'number', variablesReference: 0 },
          { name: 'moon', value: '{name, radius}', type: 'object', variablesReference: 5 },
        ],
      }),
      variables: (args: Record<string, unknown>) =>
        args.variablesReference === 5
          ? {
              variables: [
                { name: 'name', value: '"Io"', type: 'string', variablesReference: 0 },
                { name: 'orbit', value: '{…}', type: 'object', variablesReference: 6 },
              ],
            }
          : { variables: [{ name: 'days', value: '1.77', type: 'number' }] },
    });
    const { rerender } = render(
      <VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />,
    );
    await waitFor(() =>
      expect(rowSummary(screen.getAllByRole('row'))).toEqual([
        ['▸', 'moon', '{name, radius}', '{…}'],
        ['', 'x', '1', ''],
      ]),
    );
    const fnBtn = screen.getByRole('button', { name: 'Show functions' });
    expect(fnBtn).toHaveAttribute('aria-pressed', 'false');
    expect(fnBtn).not.toHaveClass('is-active');
    expect(fnBtn).toHaveAttribute('title', 'Show functions');

    await userEvent.click(screen.getByRole('button', { name: 'Expand moon' }));
    await waitFor(() =>
      expect(rowSummary(screen.getAllByRole('row'))).toEqual([
        ['▾', 'moon', '{name, radius}', '{…}'],
        ['', 'name', '"Io"', ''],
        ['▸', 'orbit', '', '{…}'],
        ['', 'x', '1', ''],
      ]),
    );
    // One level at a time.
    expect(screen.queryByText('days')).not.toBeInTheDocument();

    // A run: busy, then idle. The list is read again, moon still open.
    x = '2';
    rerender(<VariablesPanel kernel={kernel} status="busy" onClose={() => {}} />);
    rerender(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('2')).toBeInTheDocument());
    expect(screen.getByText('"Io"')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Collapse moon' }));
    expect(screen.queryByText('"Io"')).not.toBeInTheDocument();
  });

  it('pages a large Map inline and supports Focus drill-in with breadcrumbs and page size', async () => {
    const total = 80;
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true },
      inspectVariables: {
        variables: [
          {
            name: 'flights',
            value: `Map(${total})`,
            type: 'Map',
            variablesReference: 11,
            indexedVariables: total,
            collectionKind: 'map',
          },
        ],
      },
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        const end = Math.min(total, start + count);
        return {
          variables: Array.from({ length: Math.max(0, end - start) }, (_, i) => ({
            name: `"R${start + i}"`,
            value: String(start + i),
            type: 'number',
            variablesReference: 0,
            entryKind: 'map-entry',
          })),
          total,
        };
      },
    });

    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('Map(80)')).toBeInTheDocument());

    // Inline expand + inline pager navigation.
    await userEvent.click(screen.getByRole('button', { name: 'Expand flights' }));
    await waitFor(() => expect(screen.getByText('1–50 of 80')).toBeInTheDocument());
    expect(screen.getByText('"R0"')).toBeInTheDocument();
    expect(screen.getAllByText('→')).toHaveLength(50);

    await userEvent.click(screen.getByRole('button', { name: 'Next page of flights' }));
    await waitFor(() => expect(screen.getByText('51–80 of 80')).toBeInTheDocument());
    expect(screen.getByText('"R50"')).toBeInTheDocument();

    // Focus drill-in shows breadcrumb bar and pinned footer pager with page-size picker.
    await userEvent.click(screen.getByRole('button', { name: 'Focus flights' }));
    await waitFor(() =>
      expect(screen.getByRole('navigation', { name: 'Focused variable path' })).toBeInTheDocument(),
    );
    expect(screen.getByLabelText('Items per page for flights')).toHaveValue('50');

    // Selecting 100/pg on an 80-item focused collection keeps the footer pager visible.
    await userEvent.selectOptions(screen.getByLabelText('Items per page for flights'), '100');
    await waitFor(() => expect(screen.getByText('1–80 of 80')).toBeInTheDocument());
    expect(screen.getByLabelText('Items per page for flights')).toHaveValue('100');

    await userEvent.selectOptions(screen.getByLabelText('Items per page for flights'), '25');
    await waitFor(() => expect(screen.getByText('1–25 of 80')).toBeInTheDocument());
    expect(screen.getByText('1/4')).toBeInTheDocument();

    // Clicking Globals returns to the root list.
    await userEvent.click(screen.getByRole('button', { name: 'Globals' }));
    await waitFor(() =>
      expect(
        screen.queryByRole('navigation', { name: 'Focused variable path' }),
      ).not.toBeInTheDocument(),
    );
  });

  it('copies value and expression via row actions and does not flash check on clipboard failure', async () => {
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, 'clipboard', {
      value: { writeText },
      configurable: true,
    });
    const kernel = debugKernel({
      inspectVariables: {
        variables: [
          {
            name: 'greeting',
            value: '"hello"',
            type: 'string',
            variablesReference: 0,
            evaluateName: 'ctx.greeting',
          },
        ],
      },
    });
    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('"hello"')).toBeInTheDocument());

    const copyValBtn = screen.getByRole('button', { name: 'Copy value of greeting' });
    await userEvent.click(copyValBtn);
    expect(writeText).toHaveBeenCalledWith('"hello"');
    await waitFor(() => expect(copyValBtn).toHaveTextContent('✓'));

    const copyExprBtn = screen.getByRole('button', { name: 'Copy expression for greeting' });
    await userEvent.click(copyExprBtn);
    expect(writeText).toHaveBeenCalledWith('ctx.greeting');
    await waitFor(() => expect(copyExprBtn).toHaveTextContent('✓'));

    // Rejected clipboard write must not flash ✓.
    writeText.mockRejectedValueOnce(new Error('denied'));
    await userEvent.click(copyValBtn);
    await act(() => new Promise(r => setTimeout(r, 20)));
    expect(copyValBtn).toHaveTextContent('⧉');
  });

  describe('row Copy copies the whole value (#1336)', () => {
    const FULL = '[\n  1,\n  2,\n  3,\n  4\n]';
    const rows = () => ({
      variables: [
        { name: 'n', value: '7', type: 'number', variablesReference: 0, evaluateName: 'n' },
        {
          name: 'arr',
          value: 'Array(4)',
          type: 'Array',
          variablesReference: 5,
          evaluateName: 'arr',
        },
        { name: 'anon', value: 'Object', type: 'object', variablesReference: 6 },
      ],
    });
    const setup = (
      rich: (args: Record<string, unknown>) => unknown = () => ({ data: { 'text/plain': FULL } }),
    ) => {
      const writeText = vi.fn(async (_text: string) => {});
      Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
      const kernel = debugKernel({ inspectVariables: rows, richInspectVariables: rich });
      const ui = (status: string) => (
        <VariablesPanel kernel={kernel} status={status} onClose={() => {}} />
      );
      const view = render(ui('idle'));
      const richCalls = () =>
        kernel.requestDebug.mock.calls.filter(c => c[0].command === 'richInspectVariables').length;
      return { kernel, writeText, view, ui, richCalls };
    };
    const copyBtn = (name: string) => screen.getByRole('button', { name: `Copy value of ${name}` });

    it('copies an expandable row’s fetched text, not its summary', async () => {
      const { writeText, richCalls } = setup();
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(copyBtn('arr')).toHaveTextContent('✓'));
      expect(writeText).toHaveBeenCalledTimes(1);
      expect(writeText).toHaveBeenCalledWith(FULL);
      expect(richCalls()).toBe(1);
    });

    it('copies a leaf row’s value without a request', async () => {
      const { writeText, richCalls } = setup();
      await waitFor(() => expect(screen.getByText('7')).toBeInTheDocument());
      await userEvent.click(copyBtn('n'));
      expect(writeText).toHaveBeenCalledWith('7');
      expect(richCalls()).toBe(0);
    });

    it('keeps copying the summary for an expandable row with no evaluateName', async () => {
      const { writeText, richCalls } = setup();
      await waitFor(() => expect(screen.getByText('Object')).toBeInTheDocument());
      await userEvent.click(copyBtn('anon'));
      expect(writeText).toHaveBeenCalledWith('Object');
      expect(richCalls()).toBe(0);
    });

    it('makes one request for a second click in the same refresh', async () => {
      const { writeText, richCalls } = setup();
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
      expect(writeText).toHaveBeenLastCalledWith(FULL);
      expect(richCalls()).toBe(1);
    });

    it('asks again after a refresh', async () => {
      let version = 1;
      const { kernel, writeText, richCalls, view, ui } = setup(() => ({
        data: { 'text/plain': `v${version}` },
      }));
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('v1'));
      version = 2;
      const listCalls = () =>
        kernel.requestDebug.mock.calls.filter(c => c[0].command === 'inspectVariables').length;
      const before = listCalls();
      view.rerender(ui('busy'));
      view.rerender(ui('idle'));
      // The refresh asks the kernel for the rows again; its answer replaces them.
      await waitFor(() => expect(listCalls()).toBeGreaterThan(before));
      await act(async () => {});
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('v2'));
      expect(richCalls()).toBe(2);
    });

    it('shows Copied only after the write resolves', async () => {
      const { writeText } = setup();
      let finish!: () => void;
      writeText.mockImplementationOnce(
        () => new Promise<void>(resolve => (finish = () => resolve())),
      );
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenCalledWith(FULL));
      expect(copyBtn('arr')).toHaveTextContent('⧉');
      await act(async () => finish());
      await waitFor(() => expect(copyBtn('arr')).toHaveTextContent('✓'));
    });

    it('copies the summary when the fetch finds no bundle, and the next click asks again', async () => {
      let fail = true;
      const { writeText, richCalls } = setup(() =>
        fail ? undefined : { data: { 'text/plain': FULL } },
      );
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(copyBtn('arr')).toHaveTextContent('✓'));
      expect(richCalls()).toBe(1);
      expect(writeText).toHaveBeenLastCalledWith('Array(4)');
      fail = false;
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(writeText).toHaveBeenLastCalledWith(FULL));
      expect(richCalls()).toBe(2);
    });

    describe('a string the kernel cut short', () => {
      const LONG = 'x'.repeat(240);
      const cutRows = () => ({
        variables: [
          {
            name: 's',
            value: `"${'x'.repeat(199)}…"`,
            type: 'string',
            variablesReference: 0,
            evaluateName: 'ctx.s',
          },
          {
            name: 'u',
            value: `'${'y'.repeat(9)}…`,
            type: 'string',
            variablesReference: 0,
            evaluateName: 'ctx.u',
          },
        ],
      });

      it('fetches and copies the full text of a leaf whose summary ends in an ellipsis', async () => {
        const writeText = vi.fn(async (_text: string) => {});
        Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
        const kernel = debugKernel({
          inspectVariables: cutRows,
          richInspectVariables: (a: Record<string, unknown>) => ({
            data: { 'text/plain': a.variableName === 'ctx.u' ? 'yyyyyyyyyfull' : LONG },
          }),
        });
        render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
        await screen.findByRole('button', { name: 'Copy value of s' });
        await userEvent.click(copyBtn('s'));
        await waitFor(() => expect(copyBtn('s')).toHaveTextContent('✓'));
        expect(writeText).toHaveBeenLastCalledWith(LONG);
        // An unquoted summary that ends in the ellipsis is fetched as well.
        await userEvent.click(copyBtn('u'));
        await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('yyyyyyyyyfull'));
        const rich = kernel.requestDebug.mock.calls.filter(
          c => c[0].command === 'richInspectVariables',
        );
        expect(rich).toHaveLength(2);
      });
    });

    const heldFetch = () => {
      let release!: () => void;
      const held = new Promise<void>(resolve => (release = resolve));
      const writeText = vi.fn(async (_text: string) => {});
      Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
      const base = debugKernel({ inspectVariables: rows });
      const kernel = {
        ...base,
        requestDebug: vi.fn((content: { command: string }) => {
          const r = base.requestDebug(content as never) as { done: Promise<unknown> };
          return content.command === 'richInspectVariables'
            ? {
                done: held.then(() => ({
                  content: { success: true, body: { data: { 'text/plain': 'old' } } },
                })),
              }
            : r;
        }),
      } as unknown as typeof base;
      const ui = (status: string) => (
        <VariablesPanel kernel={kernel} status={status} onClose={() => {}} />
      );
      const view = render(ui('idle'));
      return { view, ui, kernel, writeText, release: () => release() };
    };

    it('writes nothing, and shows no Copied, when the rows were replaced while the fetch was out', async () => {
      const { view, ui, kernel, writeText, release } = heldFetch();
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() =>
        expect(
          kernel.requestDebug.mock.calls.some(c => c[0].command === 'richInspectVariables'),
        ).toBe(true),
      );
      const listCalls = () =>
        kernel.requestDebug.mock.calls.filter(c => c[0].command === 'inspectVariables').length;
      const before = listCalls();
      view.rerender(ui('busy'));
      view.rerender(ui('idle'));
      await waitFor(() => expect(listCalls()).toBeGreaterThan(before));
      await act(async () => new Promise(r => setTimeout(r, 400)));
      await act(async () => release());
      await act(async () => new Promise(r => setTimeout(r, 50)));
      expect(writeText).not.toHaveBeenCalled();
      expect(copyBtn('arr')).toHaveTextContent('⧉');
    });

    it('writes nothing when the panel unmounts while the fetch is out', async () => {
      const { view, kernel, writeText, release } = heldFetch();
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() =>
        expect(
          kernel.requestDebug.mock.calls.some(c => c[0].command === 'richInspectVariables'),
        ).toBe(true),
      );
      view.unmount();
      await act(async () => release());
      await act(async () => new Promise(r => setTimeout(r, 50)));
      expect(writeText).not.toHaveBeenCalled();
    });

    it('shows Copied under StrictMode, which runs the mount effect twice (src/main.tsx)', async () => {
      const writeText = vi.fn(async (_text: string) => {});
      Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
      const kernel = debugKernel({
        inspectVariables: rows,
        richInspectVariables: () => ({ data: { 'text/plain': FULL } }),
      });
      render(
        <StrictMode>
          <VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />
        </StrictMode>,
      );
      await screen.findByRole('button', { name: 'Copy value of arr' });
      await userEvent.click(copyBtn('arr'));
      await waitFor(() => expect(copyBtn('arr')).toHaveTextContent('✓'));
      expect(writeText).toHaveBeenCalledWith(FULL);
    });

    it('sets no Copied timer when the panel unmounts while the write is out', async () => {
      const { view, writeText } = setup();
      let finish!: () => void;
      writeText.mockImplementationOnce(
        () => new Promise<void>(resolve => (finish = () => resolve())),
      );
      await screen.findByRole('button', { name: 'Copy value of arr' });
      const error = vi.spyOn(console, 'error').mockImplementation(() => {});
      try {
        await userEvent.click(copyBtn('arr'));
        await waitFor(() => expect(writeText).toHaveBeenCalledWith(FULL));
        vi.useFakeTimers({ shouldAdvanceTime: true });
        view.unmount();
        await act(async () => finish());
        await act(async () => {
          vi.advanceTimersByTime(100);
        });
        expect(vi.getTimerCount()).toBe(0);
        expect(error).not.toHaveBeenCalled();
      } finally {
        error.mockRestore();
        vi.useRealTimers();
      }
    });

    it('clears the Copied timer on unmount', async () => {
      const { view } = setup();
      await waitFor(() => expect(screen.getByText('7')).toBeInTheDocument());
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(copyBtn('n'));
        await waitFor(() => expect(copyBtn('n')).toHaveTextContent('✓'));
        expect(vi.getTimerCount()).toBeGreaterThan(0);
        view.unmount();
        // Let React's own unmount work settle; the 1.4 s Copied timer is still far off.
        await act(async () => {
          vi.advanceTimersByTime(100);
        });
        expect(vi.getTimerCount()).toBe(0);
      } finally {
        vi.useRealTimers();
      }
    });
  });

  it('says when there is no kernel yet, or it can’t list variables', async () => {
    const { rerender } = render(<VariablesPanel onClose={() => {}} />);
    expect(screen.getByText('Run a cell to see its variables.')).toBeInTheDocument();
    rerender(
      <VariablesPanel
        kernel={debugKernel({}, { debugger: false })}
        status="idle"
        onClose={() => {}}
      />,
    );
    expect(await screen.findByText('This kernel can’t list variables.')).toBeInTheDocument();
  });

  it('says why the variables couldn’t be read', async () => {
    render(<VariablesPanel kernel={debugKernel({})} status="idle" onClose={() => {}} />);
    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Couldn’t read the variables: no inspectVariables',
    );
  });

  it('waits for the kernel to be idle, and closes', async () => {
    const kernel = debugKernel({ inspectVariables: { variables: [] } });
    const onClose = vi.fn();
    render(<VariablesPanel kernel={kernel} status="busy" onClose={onClose} />);
    await act(() => new Promise(r => setTimeout(r, 300)));
    expect(kernel.requestDebug).not.toHaveBeenCalled();
    await userEvent.click(screen.getByTitle('Close Variables'));
    expect(onClose).toHaveBeenCalled();
  });

  it('filters, sorts, and toggles hidden top-level functions in the toolbar', async () => {
    const kernel = debugKernel({
      inspectVariables: {
        variables: [
          {
            name: 'calc',
            value: 'ƒ calc(x)',
            type: 'function',
            variablesReference: 0,
            collectionKind: 'function',
          },
          { name: 'zeta', value: '"moon"', type: 'string', variablesReference: 0 },
          {
            name: 'alpha',
            value: 'Array(20)',
            type: 'Array',
            variablesReference: 2,
            indexedVariables: 20,
            collectionKind: 'array',
          },
        ],
      },
    });
    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('alpha')).toBeInTheDocument());

    // Function `calc` is hidden by default; ƒ toggle is off (unhighlighted) until enabled (#1102).
    expect(screen.queryByText('calc')).toBeNull();
    const fnBtn = screen.getByRole('button', { name: 'Show functions (1 hidden)' });
    expect(fnBtn).toHaveAttribute('aria-pressed', 'false');
    expect(fnBtn).not.toHaveClass('is-active');
    expect(fnBtn).toHaveAttribute('title', 'Show functions (1 hidden)');
    await userEvent.click(fnBtn);
    expect(screen.getByText('calc')).toBeInTheDocument();
    expect(fnBtn).toHaveAttribute('aria-pressed', 'true');
    expect(fnBtn).toHaveClass('is-active');
    expect(fnBtn).toHaveAttribute('aria-label', 'Show functions');
    expect(fnBtn).toHaveAttribute('title', 'Hide functions');

    // Toggling off hides `calc` and removes the highlight, then re-enabling shows it for sort checks.
    await userEvent.click(fnBtn);
    expect(screen.queryByText('calc')).toBeNull();
    expect(fnBtn).toHaveAttribute('aria-pressed', 'false');
    expect(fnBtn).not.toHaveClass('is-active');
    await userEvent.click(fnBtn);
    expect(screen.getByText('calc')).toBeInTheDocument();

    // Sort Name Z–A reorders rows.
    await userEvent.selectOptions(
      screen.getByRole('combobox', { name: 'Sort variables' }),
      'name-desc',
    );
    expect(
      screen.getAllByRole('row').map(r => r.querySelector('.variable-name')?.textContent),
    ).toEqual(['zeta', 'calc', 'alpha']);

    // Filter narrows rows and reports empty match copy.
    const filterInput = screen.getByRole('searchbox', { name: 'Filter variables' });
    await userEvent.type(filterInput, 'moon');
    expect(
      screen.getAllByRole('row').map(r => r.querySelector('.variable-name')?.textContent),
    ).toEqual(['zeta']);
    await userEvent.type(filterInput, 'zzz');
    expect(screen.getByText('No variables matching “moonzzz”.')).toBeInTheDocument();
  });

  it('shows honest client-side fallback banner when focusing a multi-page collection on a kernel without filter/sort', async () => {
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true },
      inspectVariables: {
        variables: [
          {
            name: 'items',
            value: 'list',
            type: 'list',
            variablesReference: 8,
            indexedVariables: 120,
          },
        ],
      },
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        return {
          variables: Array.from({ length: Math.min(count, 120 - start) }, (_, i) => ({
            name: String(start + i),
            value: i === 0 ? '"target"' : `"item${start + i}"`,
            type: 'str',
            variablesReference: 0,
          })),
          total: 120,
        };
      },
    });
    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('items')).toBeInTheDocument());
    await userEvent.click(screen.getByRole('button', { name: 'Focus items' }));
    await waitFor(() => expect(screen.getByText('"target"')).toBeInTheDocument());

    // Read-only expression bar shows quiet unsupported note when pureEvaluate is false.
    expect(
      screen.getByText('Read-only expression bar is unavailable for this kernel.'),
    ).toBeInTheDocument();

    await userEvent.type(screen.getByRole('searchbox', { name: 'Filter items' }), 'target');
    expect(screen.getByRole('status')).toHaveTextContent('Filtering current page only (50 of 120)');
    expect(screen.getAllByRole('row')).toHaveLength(1);
  });

  it('evaluates read-only expressions with history, V8 rewrite hints, expandable results, and watch pinning', async () => {
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true, supportsPureEvaluate: true },
      inspectVariables: {
        variables: [{ name: 'nums', value: 'Array(3)', type: 'Array', variablesReference: 5 }],
      },
      evaluate: (args: Record<string, unknown>) => {
        if (args.expression === 'nums.sort()') {
          throw new Error('EvalError: Possible side-effect in debug-evaluation');
        }
        return {
          result: 'Array(2) [2, 3]',
          type: 'Array',
          variablesReference: 66,
          indexedVariables: 2,
          collectionKind: 'array',
        };
      },
      variables: {
        variables: [
          { name: '0', value: '2', type: 'number', variablesReference: 0 },
          { name: '1', value: '3', type: 'number', variablesReference: 0 },
        ],
        total: 2,
      },
    });

    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    await waitFor(() => expect(screen.getByText('nums')).toBeInTheDocument());

    const input = screen.getByRole('textbox', { name: 'Read-only expression' });
    await userEvent.type(input, 'nums.sort(){Enter}');
    expect(await screen.findByRole('alert')).toHaveTextContent('.toSorted');

    // Run a valid expression, expand its result, pin it, and verify ↑/↓ history + Esc dismiss.
    await userEvent.clear(input);
    await userEvent.type(input, 'nums.slice(1){Enter}');
    const expandBtn = await screen.findByRole('button', { name: 'Expand nums.slice(1)' });
    await userEvent.click(expandBtn);
    expect(await screen.findByText('3')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Pin nums.slice(1)' }));
    const pinnedSection = await screen.findByRole('region', { name: 'Pinned expressions' });
    expect(pinnedSection).toHaveTextContent('nums.slice(1)');

    // ↑ recalls previous expressions and ↓ returns to draft.
    await userEvent.clear(input);
    await userEvent.type(input, 'draft');
    await userEvent.keyboard('{ArrowUp}');
    expect(input).toHaveValue('nums.slice(1)');
    await userEvent.keyboard('{ArrowUp}');
    expect(input).toHaveValue('nums.sort()');
    await userEvent.keyboard('{ArrowDown}{ArrowDown}');
    expect(input).toHaveValue('draft');

    // Esc dismisses the ephemeral result drawer.
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('button', { name: 'Dismiss result' })).toBeNull();

    // Unpin removes the Pinned section.
    await userEvent.click(screen.getByRole('button', { name: 'Unpin nums.slice(1)' }));
    expect(screen.queryByRole('region', { name: 'Pinned expressions' })).toBeNull();
  });

  it('invokes onExpandVariable from rows, focused breadcrumbs, and eval drawer (#1105)', async () => {
    const onExpand = vi.fn();
    const kernel = debugKernel({
      debugInfo: {
        supportsVariablePaging: true,
        supportsVariableFilter: true,
        supportsVariableSort: true,
        supportsPureEvaluate: true,
      },
      inspectVariables: {
        variables: [
          {
            name: 'users',
            value: 'Array(3)',
            type: 'Array',
            variablesReference: 5,
            indexedVariables: 3,
            collectionKind: 'array',
            evaluateName: 'users',
          },
        ],
      },
      variables: {
        variables: [{ name: '0', value: '"Ada"', type: 'string', variablesReference: 0 }],
        total: 1,
      },
      evaluate: {
        result: 'Array(1) ["Ada"]',
        type: 'Array',
        variablesReference: 66,
        indexedVariables: 1,
        collectionKind: 'array',
      },
    });

    render(
      <VariablesPanel
        kernel={kernel}
        status="idle"
        onClose={() => {}}
        onExpandVariable={onExpand}
      />,
    );
    await waitFor(() => expect(screen.getByText('users')).toBeInTheDocument());

    // Row expand button.
    await userEvent.click(screen.getByRole('button', { name: 'Open users in modal' }));
    expect(onExpand).toHaveBeenCalledTimes(1);
    expect(onExpand.mock.calls[0]![0]).toMatchObject({ name: 'users', path: ['users'] });
    expect(onExpand.mock.calls[0]![1]).toMatchObject({ pureEvaluate: true, paging: true });

    // Focused breadcrumbs expand button.
    await userEvent.click(screen.getByRole('button', { name: 'Focus users' }));
    await waitFor(() =>
      expect(screen.getByRole('navigation', { name: 'Focused variable path' })).toBeInTheDocument(),
    );
    const nav = screen.getByRole('navigation', { name: 'Focused variable path' });
    await userEvent.click(within(nav).getByRole('button', { name: 'Open users in modal' }));
    expect(onExpand).toHaveBeenCalledTimes(2);
    expect(onExpand.mock.calls[1]![0]).toMatchObject({ name: 'users', path: ['users'] });

    // Eval drawer header expand button.
    const input = screen.getByRole('textbox', { name: 'Read-only expression' });
    await userEvent.type(input, 'users.slice(0, 1){Enter}');
    const drawerExpand = await screen.findAllByRole('button', {
      name: 'Open users.slice(0, 1) in modal',
    });
    await userEvent.click(drawerExpand[0]!);
    expect(onExpand).toHaveBeenCalledTimes(3);
    expect(onExpand.mock.calls[2]![0]).toMatchObject({
      name: 'users.slice(0, 1)',
      path: ['\u0001eval'],
    });

    // Pinned watch row expand button.
    await userEvent.click(screen.getByRole('button', { name: 'Pin users.slice(0, 1)' }));
    const pinnedRegion = await screen.findByRole('region', { name: 'Pinned expressions' });
    await userEvent.click(
      within(pinnedRegion).getByRole('button', { name: 'Open users.slice(0, 1) in modal' }),
    );
    expect(onExpand).toHaveBeenCalledTimes(4);
    expect(onExpand.mock.calls[3]![0]).toMatchObject({
      name: 'users.slice(0, 1)',
    });
    expect(onExpand.mock.calls[3]![0].path[0].startsWith('\u0001pin:')).toBe(true);
  });
  it('has Expand all and Collapse all buttons in the controls bar, at Globals and focused (#1195)', async () => {
    const kernel = debugKernel({
      inspectVariables: {
        variables: [
          { name: 'leaf', value: '1', type: 'number', variablesReference: 0 },
          { name: 'moon', value: '{name}', type: 'object', variablesReference: 5 },
        ],
      },
      variables: (args: Record<string, unknown>) =>
        args.variablesReference === 5
          ? {
              variables: [
                { name: 'name', value: '"Io"', type: 'string', variablesReference: 0 },
                { name: 'orbit', value: '{…}', type: 'object', variablesReference: 6 },
              ],
            }
          : { variables: [{ name: 'days', value: '1.77', type: 'number', variablesReference: 0 }] },
    });
    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    const expandAll = await screen.findByRole('button', { name: 'Expand all variables' });
    const collapseAll = screen.getByRole('button', { name: 'Collapse all variables' });
    expect(expandAll).toHaveAttribute('title', expect.stringContaining('3 levels'));
    expect(expandAll).toHaveAttribute('title', expect.stringContaining('100'));
    expect(collapseAll).toHaveAttribute('title');
    // Something to expand, nothing yet to collapse.
    expect(expandAll).toBeEnabled();
    expect(collapseAll).toBeDisabled();
    // They come after the sort and ƒ controls.
    const bar = expandAll.parentElement!;
    const order = [...bar.children].map(c => c.getAttribute('aria-label'));
    expect(order.slice(-2)).toEqual(['Expand all variables', 'Collapse all variables']);

    await userEvent.click(expandAll);
    await waitFor(() =>
      expect(
        screen.getAllByRole('row').map(r => r.querySelector('.variable-name')?.textContent),
      ).toEqual(['leaf', 'moon', 'name', 'orbit', 'days']),
    );
    await waitFor(() => expect(collapseAll).toBeEnabled());

    await userEvent.click(collapseAll);
    await waitFor(() =>
      expect(
        screen.getAllByRole('row').map(r => r.querySelector('.variable-name')?.textContent),
      ).toEqual(['leaf', 'moon']),
    );
    expect(collapseAll).toBeDisabled();
    expect(expandAll).toBeEnabled();

    // Focused on moon, the same two buttons stay at the end of the bar.
    await userEvent.click(screen.getByRole('button', { name: 'Focus moon' }));
    const focusedBar = (await screen.findByRole('searchbox', { name: 'Filter moon' }))
      .parentElement!;
    expect([...focusedBar.children].map(c => c.getAttribute('aria-label')).slice(-2)).toEqual([
      'Expand all variables',
      'Collapse all variables',
    ]);
    expect(screen.getByRole('button', { name: 'Expand all variables' })).toBeEnabled();
  });

  it('disables Expand all when nothing shown can expand (#1195)', async () => {
    const kernel = debugKernel({
      inspectVariables: {
        variables: [{ name: 'leaf', value: '1', type: 'number', variablesReference: 0 }],
      },
    });
    render(<VariablesPanel kernel={kernel} status="idle" onClose={() => {}} />);
    expect(await screen.findByRole('button', { name: 'Expand all variables' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Collapse all variables' })).toBeDisabled();
  });
});
