import { act, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { VariablesPanel } from './VariablesPanel';
import { pageRangeLabel } from '../lib/variables';
import { debugKernel } from '../test/debug-kernel';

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
});
