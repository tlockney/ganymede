import { act, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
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
});
