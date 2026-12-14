import '../test/notebook-env';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { DATA_RESOURCE_MIME, type InspectorCapabilities, type Variable } from '../lib/variables';
import { debugKernel } from '../test/debug-kernel';
import { VariableModal } from './VariableModal';

afterEach(() => {
  vi.restoreAllMocks();
});

const fullCaps: InspectorCapabilities = {
  paging: true,
  filter: true,
  sort: true,
  pureEvaluate: true,
};

const basicCaps: InspectorCapabilities = {
  paging: false,
  filter: false,
  sort: false,
  pureEvaluate: false,
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(res => {
    resolve = res;
  });
  return { promise, resolve };
}

describe('VariableModal (#1105)', () => {
  it('opens a dialog with Escape close, sortable table headers, drill-in breadcrumbs, paging, and page size control', async () => {
    const onClose = vi.fn();
    const kernel = debugKernel({
      evaluate: (args: Record<string, unknown>) => {
        if (args.expression === 'records') {
          return {
            result: 'Array(130)',
            type: 'Array',
            variablesReference: 40,
            indexedVariables: 130,
            collectionKind: 'array',
          };
        }
        return {
          result: 'Object',
          type: 'Object',
          variablesReference: 41,
          namedVariables: 1,
          collectionKind: 'object',
        };
      },
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 41) {
          return {
            variables: [
              { name: 'city', value: '"Seattle"', type: 'string', variablesReference: 0 },
            ],
            total: 1,
          };
        }
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        return {
          variables: Array.from({ length: Math.min(count, Math.max(0, 130 - start)) }, (_, i) => ({
            name: String(start + i),
            value: i === 0 && start === 0 ? '{city: "Seattle"}' : String(start + i),
            type: i === 0 && start === 0 ? 'Object' : 'number',
            variablesReference: i === 0 && start === 0 ? 41 : 0,
            namedVariables: i === 0 && start === 0 ? 1 : undefined,
            collectionKind: i === 0 && start === 0 ? 'object' : 'primitive',
            entryKind: 'index',
            evaluateName: `records[${start + i}]`,
          })),
          total: 130,
        };
      },
    });

    const records: Variable = {
      name: 'records',
      value: 'Array(130)',
      type: 'Array',
      variablesReference: 4,
      indexedVariables: 130,
      collectionKind: 'array',
      evaluateName: 'records',
    };

    render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={records}
        rootPath={['records']}
        trusted={true}
        onClose={onClose}
      />,
    );

    const dialog = screen.getByRole('dialog', { name: 'records' });
    expect(dialog).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Close' })).toHaveFocus();

    // Defaults to Table view with 100 items and Index/Type/Value headers.
    await waitFor(() => expect(screen.getByText('1–100 of 130')).toBeInTheDocument());
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
    const indexHeader = screen.getByRole('columnheader', { name: /Index/ });
    expect(indexHeader).toHaveAttribute('aria-sort', 'none');

    // Clicking column header cycles sort ascending -> descending -> natural.
    await userEvent.click(within(indexHeader).getByRole('button'));
    await waitFor(() => expect(indexHeader).toHaveAttribute('aria-sort', 'ascending'));
    await userEvent.click(within(indexHeader).getByRole('button'));
    await waitFor(() => expect(indexHeader).toHaveAttribute('aria-sort', 'descending'));

    // Page forward with Next and switch page size to 50.
    await userEvent.click(screen.getByRole('button', { name: 'Next page of records' }));
    await waitFor(() => expect(screen.getByText('101–130 of 130')).toBeInTheDocument());
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Modal page size' }), '50');
    await waitFor(() => expect(screen.getByText('1–50 of 130')).toBeInTheDocument());

    // Drill into row 0 -> shows breadcrumbs -> jump back to root.
    await userEvent.click(screen.getByRole('button', { name: 'Drill into 0' }));
    await waitFor(() =>
      expect(screen.getByRole('navigation', { name: 'Variable path' })).toBeInTheDocument(),
    );
    await waitFor(() => expect(screen.getByText('"Seattle"')).toBeInTheDocument());
    await userEvent.click(
      within(screen.getByRole('navigation', { name: 'Variable path' })).getByRole('button', {
        name: 'records',
      }),
    );
    await waitFor(() =>
      expect(screen.queryByRole('navigation', { name: 'Variable path' })).toBeNull(),
    );

    // Escape closes the modal unless a sheet backdrop is above it.
    const backdrop = document.createElement('div');
    backdrop.className = 'sheet-backdrop';
    document.body.append(backdrop);
    await userEvent.keyboard('{Escape}');
    expect(onClose).not.toHaveBeenCalled();
    backdrop.remove();

    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('switches to Tree view with inline branch expansion and nested paging', async () => {
    const kernel = debugKernel({
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 1) {
          return {
            variables: [
              {
                name: 'items',
                value: 'Array(120)',
                type: 'Array',
                variablesReference: 2,
                indexedVariables: 120,
                collectionKind: 'array',
              },
            ],
            total: 1,
          };
        }
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        return {
          variables: Array.from({ length: Math.min(count, Math.max(0, 120 - start)) }, (_, i) => ({
            name: String(start + i),
            value: `"v${start + i}"`,
            type: 'string',
            variablesReference: 0,
            entryKind: 'index',
          })),
          total: 120,
        };
      },
    });
    const obj: Variable = {
      name: 'state',
      value: 'Object',
      type: 'Object',
      variablesReference: 1,
      namedVariables: 1,
      collectionKind: 'object',
    };

    render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={obj}
        rootPath={['state']}
        trusted={false}
        onClose={() => {}}
      />,
    );

    await waitFor(() =>
      expect(screen.getByRole('treegrid', { name: 'state tree' })).toBeInTheDocument(),
    );
    await userEvent.click(screen.getByRole('button', { name: 'Expand items' }));
    await waitFor(() => expect(screen.getByText('1–100 of 120')).toBeInTheDocument());
    await userEvent.click(screen.getByRole('button', { name: 'Next page of items' }));
    await waitFor(() => expect(screen.getByText('101–120 of 120')).toBeInTheDocument());
    expect(screen.getByText('"v100"')).toBeInTheDocument();
  });

  it('renders DataResource tables via RenderedTable in Table view for tabular variables', async () => {
    const kernel = debugKernel({
      richInspectVariables: () => ({
        data: {
          [DATA_RESOURCE_MIME]: {
            schema: {
              fields: [
                { name: 'moon', type: 'string' },
                { name: 'radiusKm', type: 'number' },
              ],
            },
            data: [
              { moon: 'Ganymede', radiusKm: 2634 },
              { moon: 'Io', radiusKm: 1821 },
            ],
            ganymede: { rows: 2, shown: 2 },
          },
          'text/plain': 'Ganymede 2634',
        },
        metadata: {},
      }),
    });
    const df: Variable = {
      name: 'moons',
      value: 'Table(2×2)',
      type: 'Table',
      variablesReference: 0,
      collectionKind: 'table',
      evaluateName: 'moons',
    };

    render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={df}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );

    await waitFor(() => expect(screen.getByText('Ganymede')).toBeInTheDocument(), {
      timeout: 12_000,
    });
    expect(screen.getByText('2634')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Table' })).not.toBeDisabled();
    expect(screen.getByRole('button', { name: 'Tree' })).toBeDisabled();
  }, 15_000);

  it('opens a non-expandable Object with a DataResource bundle in Table, without an empty-table flash while it loads (#1252)', async () => {
    const bundle = {
      data: {
        [DATA_RESOURCE_MIME]: {
          schema: { fields: [{ name: 'moon', type: 'string' }] },
          data: [{ moon: 'Ganymede' }],
          ganymede: { rows: 1, shown: 1 },
        },
        'text/plain': 'Ganymede',
      },
      metadata: {},
    };
    let pending: {
      promise: Promise<Record<string, unknown>>;
      resolve: (v: Record<string, unknown>) => void;
    } | null = deferred<Record<string, unknown>>();
    const first = pending;
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: [{ name: 'moons', value: 'Object', type: 'Object', variablesReference: 0 }],
      }),
      richInspectVariables: () => (pending ? pending.promise : bundle),
    });
    const obj: Variable = {
      name: 'moons',
      value: 'Object',
      type: 'Object',
      variablesReference: 0,
      evaluateName: 'moons',
    };
    const { container } = render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={obj}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    // Before the bundle arrives the viewer is in Raw and loading, never an empty Table.
    await waitFor(() =>
      expect(screen.getByRole('button', { name: 'Raw' })).toHaveAttribute('aria-pressed', 'true'),
    );
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'false');
    expect(container.textContent).not.toContain('No entries in moons.');
    first.resolve(bundle);
    await waitFor(() => expect(screen.getByText('Ganymede')).toBeInTheDocument(), {
      timeout: 12_000,
    });
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
    expect(container.textContent).not.toContain('No entries in moons.');

    // Refresh keeps Table: while the bundle reloads the pane reads "Reading", not "No entries".
    pending = deferred<Record<string, unknown>>();
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByText('Reading moons…')).toBeInTheDocument());
    expect(screen.queryByText('No entries in moons.')).not.toBeInTheDocument();
    // The pressed Table button is not disabled while the bundle reloads.
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByRole('button', { name: 'Table' })).toBeEnabled();
    pending.resolve(bundle);
    await waitFor(() => expect(screen.getByText('Ganymede')).toBeInTheDocument());
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
  }, 15_000);

  it('frames trusted HTML in Raw view, sanitizes untrusted HTML, toggles Plain text/Wrap, copies, and renders base64 images', async () => {
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText },
    });

    const htmlKernel = debugKernel({
      richInspectVariables: () => ({
        data: {
          'text/html': '<div><strong>Safe</strong><img src="x" onerror="bad=1"></div>',
          'text/plain': 'Raw plain text body',
        },
      }),
    });
    const htmlVar: Variable = {
      name: 'card',
      value: 'HTML',
      type: 'string',
      variablesReference: 0,
      evaluateName: 'card',
    };

    const { container, rerender } = render(
      <VariableModal
        kernel={htmlKernel}
        capabilities={basicCaps}
        variable={htmlVar}
        rootPath={['card']}
        trusted={true}
        onClose={() => {}}
      />,
    );

    // Primitives open in Raw view with Table & Tree tabs disabled.
    expect(screen.getByRole('button', { name: 'Table' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Tree' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Raw' })).toHaveAttribute('aria-pressed', 'true');

    // Trusted HTML uses sandboxed renderFrame iframe.
    await waitFor(() => expect(container.querySelector('iframe.gn-OutputFrame')).not.toBeNull(), {
      timeout: 5000,
    });

    // Switch to Plain text -> toggles Wrap -> Copy writes rich text.
    await userEvent.click(screen.getByRole('button', { name: 'Plain text' }));
    const pre = screen.getByText('Raw plain text body');
    expect(pre).toHaveClass('is-wrapped');
    const wrapBtn = screen.getByRole('button', { name: 'Wrap' });
    expect(wrapBtn).toHaveAttribute('aria-pressed', 'true');
    await userEvent.click(wrapBtn);
    expect(pre).not.toHaveClass('is-wrapped');

    await userEvent.click(screen.getByRole('button', { name: 'Copy raw text' }));
    expect(writeText).toHaveBeenCalledWith('Raw plain text body');
    expect(screen.getByRole('button', { name: 'Copy raw text' })).toHaveTextContent('Copied');

    // Untrusted HTML renders sanitized inline without an iframe, strips onerror, and hardens external links.
    const linkKernel = debugKernel({
      richInspectVariables: () => ({
        data: {
          'text/html':
            '<div><strong>Safe</strong><img src="x" onerror="bad=1"><a href="https://example.com">Docs</a></div>',
          'text/plain': 'Raw plain text body',
        },
      }),
    });
    rerender(
      <VariableModal
        kernel={linkKernel}
        capabilities={basicCaps}
        variable={{ ...htmlVar }}
        rootPath={['card']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByText('Safe')).toBeInTheDocument(), { timeout: 5000 });
    expect(container.querySelector('iframe')).toBeNull();
    expect(container.querySelector('img')?.getAttribute('onerror')).toBeNull();
    const link = screen.getByRole('link', { name: 'Docs' });
    expect(link).toHaveAttribute('target', '_blank');
    expect(link).toHaveAttribute('rel', 'noopener');

    // Base64 PNG renders an <img> tag.
    const imgKernel = debugKernel({
      richInspectVariables: () => ({
        data: { 'image/png': 'iVBORw0KGgo=', 'text/plain': 'PNG image' },
      }),
    });
    rerender(
      <VariableModal
        kernel={imgKernel}
        capabilities={basicCaps}
        variable={{
          name: 'plot',
          value: 'Plot',
          type: 'Image',
          variablesReference: 0,
          evaluateName: 'plot',
        }}
        rootPath={['plot']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('img', { name: 'plot' })).toBeInTheDocument());
    expect(screen.getByRole('img', { name: 'plot' })).toHaveAttribute(
      'src',
      'data:image/png;base64,iVBORw0KGgo=',
    );
  });

  it('keeps trusted HTML iframe rendered after refreshing an unchanged value and preserves RenderedTable across tableKernel closure changes', async () => {
    let richCallCount = 0;
    let resolveRefreshRich!: (value: { content: { success: boolean; body: unknown } }) => void;
    const htmlKernel = {
      info: Promise.resolve({ debugger: true }),
      requestDebug: vi.fn((req: { command: string }) => {
        if (req.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    {
                      name: 'card',
                      value: 'HTML',
                      type: 'string',
                      variablesReference: 0,
                      evaluateName: 'card',
                    },
                  ],
                },
              },
            }),
          };
        }
        if (req.command === 'richInspectVariables') {
          richCallCount++;
          const body = {
            data: { 'text/html': '<div>Hello unchanged</div>', 'text/plain': 'Hello unchanged' },
          };
          if (richCallCount === 1) {
            return { done: Promise.resolve({ content: { success: true, body } }) };
          }
          // Hold the refresh reply open so React commits `richStatus === 'loading'` and unmounts the iframe host.
          return {
            done: new Promise<{ content: { success: boolean; body: unknown } }>(resolve => {
              resolveRefreshRich = resolve;
            }),
          };
        }
        return { done: Promise.resolve({ content: { success: false, message: 'unsupported' } }) };
      }),
    } as unknown as Parameters<typeof VariableModal>[0]['kernel'];
    const htmlVar: Variable = {
      name: 'card',
      value: 'HTML',
      type: 'string',
      variablesReference: 0,
      evaluateName: 'card',
    };
    const { container, unmount } = render(
      <VariableModal
        kernel={htmlKernel}
        capabilities={basicCaps}
        variable={htmlVar}
        rootPath={['card']}
        trusted={true}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(container.querySelector('iframe.gn-OutputFrame')).not.toBeNull(), {
      timeout: 12_000,
    });
    const firstFrame = container.querySelector('iframe.gn-OutputFrame');

    // Refreshing unchanged trusted HTML unmounts the host during loading, then mounts a fresh iframe when resolved.
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(await screen.findByText('Loading full representation…')).toBeInTheDocument();
    expect(container.querySelector('iframe.gn-OutputFrame')).toBeNull();
    resolveRefreshRich({
      content: {
        success: true,
        body: {
          data: { 'text/html': '<div>Hello unchanged</div>', 'text/plain': 'Hello unchanged' },
        },
      },
    });
    await waitFor(() => expect(container.querySelector('iframe.gn-OutputFrame')).not.toBeNull(), {
      timeout: 12_000,
    });
    expect(container.querySelector('iframe.gn-OutputFrame')).not.toBe(firstFrame);
    unmount();

    // Pandas DataFrame (`type: 'DataFrame'` without `collectionKind`) opens in Table view and does not remount when tableKernel closure changes.
    const dfKernel = debugKernel({
      variables: () => ({ variables: [], total: 0 }),
      richInspectVariables: () => ({
        data: {
          [DATA_RESOURCE_MIME]: {
            schema: { fields: [{ name: 'moon', type: 'string' }] },
            data: [{ moon: 'Europa' }],
          },
          'text/plain': 'Europa',
        },
      }),
    });
    const dfVar: Variable = {
      name: 'df',
      value: 'DataFrame (1×1)',
      type: 'DataFrame',
      variablesReference: 9,
    };
    const rendered = render(
      <VariableModal
        kernel={dfKernel}
        tableKernel={() => undefined}
        capabilities={basicCaps}
        variable={dfVar}
        rootPath={['df']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByText('Europa')).toBeInTheDocument(), {
      timeout: 12_000,
    });
    const tableEl = rendered.container.querySelector('.gm-table');
    expect(tableEl).not.toBeNull();

    // Re-render with a new `tableKernel` closure identity -> must not tear down or remount `.gm-table`.
    rendered.rerender(
      <VariableModal
        kernel={dfKernel}
        tableKernel={() => undefined}
        capabilities={basicCaps}
        variable={dfVar}
        rootPath={['df']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    expect(rendered.container.querySelector('.gm-table')).toBe(tableEl);
  }, 15_000);

  it('wires Filter input, Sort select, First/Last pager buttons, and header Refresh button', async () => {
    let version = 1;
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: [
          {
            name: 'records',
            value: `Array(230) v${version}`,
            type: 'Array',
            variablesReference: 30,
            indexedVariables: 230,
            collectionKind: 'array',
          },
        ],
      }),
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        const q = String(args.query ?? '').toLowerCase();
        const sortBy = String(args.sortBy ?? 'natural');
        const sortDir = String(args.sortDir ?? 'asc');
        const all = Array.from({ length: 230 }, (_, i) => ({
          name: String(i),
          value: `v${version}-item-${String(i).padStart(3, '0')}`,
          type: 'string',
          variablesReference: 0,
          entryKind: 'index',
        }));
        const filtered = q ? all.filter(r => r.value.toLowerCase().includes(q)) : all;
        const ordered =
          sortBy === 'value' && sortDir === 'desc' ? [...filtered].reverse() : filtered;
        return {
          variables: ordered.slice(start, start + count),
          total: all.length,
          totalMatched: ordered.length,
        };
      },
    });

    const records: Variable = {
      name: 'records',
      value: 'Array(230)',
      type: 'Array',
      variablesReference: 30,
      indexedVariables: 230,
      collectionKind: 'array',
    };
    render(
      <VariableModal
        kernel={kernel}
        capabilities={{ paging: true, filter: true, sort: true, pureEvaluate: false }}
        variable={records}
        rootPath={['records']}
        trusted={false}
        onClose={() => {}}
      />,
    );

    await waitFor(() => expect(screen.getByText('1–100 of 230')).toBeInTheDocument());

    // Last and First pager buttons jump directly to page 3 and back to page 1.
    await userEvent.click(screen.getByRole('button', { name: 'Last page of records' }));
    await waitFor(() => expect(screen.getByText('201–230 of 230')).toBeInTheDocument());
    expect(screen.getByText('v1-item-200')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'First page of records' }));
    await waitFor(() => expect(screen.getByText('1–100 of 230')).toBeInTheDocument());
    expect(screen.getByText('v1-item-000')).toBeInTheDocument();

    // Sort select applies sortBy/sortDir.
    await userEvent.selectOptions(
      screen.getByRole('combobox', { name: 'Sort records' }),
      'value:desc',
    );
    await waitFor(() => expect(screen.getByText('v1-item-229')).toBeInTheDocument());

    // Filter input queries matching entries.
    await userEvent.type(screen.getByRole('searchbox', { name: 'Filter records' }), 'item-123');
    await waitFor(() => expect(screen.getByText('v1-item-123')).toBeInTheDocument());
    expect(screen.queryByText('v1-item-229')).toBeNull();

    // Header Refresh button re-reads updated values.
    version = 2;
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByText('v2-item-123')).toBeInTheDocument());
  });

  it('shows error banner with Retry and refreshes live values', async () => {
    let fail = true;
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: [
          {
            name: 'arr',
            value: 'Array(1)',
            type: 'Array',
            variablesReference: 8,
            collectionKind: 'array',
          },
        ],
      }),
      variables: () => {
        if (fail) throw new Error('Kernel timeout');
        return {
          variables: [{ name: '0', value: '777', type: 'number', variablesReference: 0 }],
          total: 1,
        };
      },
    });
    const arr: Variable = {
      name: 'arr',
      value: 'Array(1)',
      type: 'Array',
      variablesReference: 8,
      collectionKind: 'array',
    };

    render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={arr}
        rootPath={['arr']}
        trusted={false}
        onClose={() => {}}
      />,
    );

    const alert = await screen.findByRole('alert');
    expect(alert).toHaveTextContent('Couldn’t read entries: Kernel timeout');

    fail = false;
    await userEvent.click(within(alert).getByRole('button', { name: 'Retry' }));
    await waitFor(() => expect(screen.getByText('777')).toBeInTheDocument());
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('retries sanitizer loading cleanly after a transient import failure', async () => {
    const { Sanitizer: RealSanitizer } = await import('@jupyterlab/apputils');
    let failFirst = true;
    vi.resetModules();
    vi.doMock('@jupyterlab/apputils', () => ({
      Sanitizer: class MockSanitizer {
        private inner: InstanceType<typeof RealSanitizer>;
        constructor() {
          if (failFirst) {
            failFirst = false;
            throw new Error('transient sanitizer init failure');
          }
          this.inner = new RealSanitizer();
        }
        sanitize(dirty: string) {
          return this.inner.sanitize(dirty);
        }
      },
    }));
    try {
      const { VariableModal: FreshModal } = await import('./VariableModal');
      const kernel = debugKernel({
        richInspectVariables: () => ({
          data: { 'text/html': '<div><b>RecoveredSanitizer</b></div>', 'text/plain': 'plain' },
        }),
      });
      const card: Variable = {
        name: 'card',
        value: 'HTML',
        type: 'string',
        variablesReference: 0,
        evaluateName: 'card',
      };

      // First render rejects inside loadSanitizer() -> must reset sanitizerPromise instead of caching rejection.
      const first = render(
        <FreshModal
          kernel={kernel}
          capabilities={basicCaps}
          variable={card}
          rootPath={['card']}
          trusted={false}
          onClose={() => {}}
        />,
      );
      await waitFor(() =>
        expect(kernel.requestDebug).toHaveBeenCalledWith(
          expect.objectContaining({ command: 'richInspectVariables' }),
        ),
      );
      await waitFor(() => expect(failFirst).toBe(false));
      expect(screen.queryByText('RecoveredSanitizer')).toBeNull();
      first.unmount();

      // Second render retries loadSanitizer() and renders sanitized HTML.
      render(
        <FreshModal
          kernel={kernel}
          capabilities={basicCaps}
          variable={{ ...card }}
          rootPath={['card']}
          trusted={false}
          onClose={() => {}}
        />,
      );
      await waitFor(() => expect(screen.getByText('RecoveredSanitizer')).toBeInTheDocument(), {
        timeout: 12_000,
      });
    } finally {
      vi.doUnmock('@jupyterlab/apputils');
      vi.resetModules();
    }
  }, 15_000);

  it('shows a dialog over the notebook that closes on a backdrop click but not a click inside (#1134)', async () => {
    const onClose = vi.fn();
    const n: Variable = { name: 'n', value: '42', type: 'number', variablesReference: 0 };
    render(
      <VariableModal
        kernel={undefined}
        capabilities={basicCaps}
        variable={n}
        rootPath={['n']}
        trusted={true}
        onClose={onClose}
      />,
    );
    const dialog = screen.getByRole('dialog', { name: 'n' });
    const backdrop = screen.getByTestId('variable-modal-backdrop');
    // A sibling under the dialog, so a click inside or a selection dragged out of the
    // dialog never reaches it.
    expect(dialog.previousElementSibling).toBe(backdrop);
    expect(dialog.contains(backdrop)).toBe(false);

    await userEvent.click(dialog);
    expect(onClose).not.toHaveBeenCalled();

    await userEvent.click(backdrop);
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('labels a breadcrumb with the page it returns to and restores the scroll position (#1135)', async () => {
    const proto = HTMLDivElement.prototype as unknown as Record<string, unknown>;
    const scrolls = new WeakMap<object, number>();
    Object.defineProperty(proto, 'scrollTop', {
      configurable: true,
      get(this: object) {
        return scrolls.get(this) ?? 0;
      },
      set(this: object, v: number) {
        scrolls.set(this, v);
      },
    });
    try {
      const kernel = debugKernel({
        evaluate: () => ({
          result: 'Array(130)',
          type: 'Array',
          variablesReference: 40,
          indexedVariables: 130,
          collectionKind: 'array',
        }),
        variables: (args: Record<string, unknown>) => {
          if (Number(args.variablesReference) >= 500) {
            return {
              variables: [{ name: 'id', value: '"x"', type: 'string', variablesReference: 0 }],
              total: 1,
            };
          }
          const start = Number(args.start ?? 0);
          const count = Number(args.count ?? 100);
          return {
            variables: Array.from(
              { length: Math.min(count, Math.max(0, 130 - start)) },
              (_, i) => ({
                name: String(start + i),
                value: '{…}',
                type: 'Object',
                variablesReference: 500 + start + i,
                namedVariables: 1,
                collectionKind: 'object',
                entryKind: 'index',
                evaluateName: `records[${start + i}]`,
              }),
            ),
            total: 130,
          };
        },
      });
      const records: Variable = {
        name: 'records',
        value: 'Array(130)',
        type: 'Array',
        variablesReference: 4,
        indexedVariables: 130,
        collectionKind: 'array',
        evaluateName: 'records',
      };
      render(
        <VariableModal
          kernel={kernel}
          capabilities={fullCaps}
          variable={records}
          rootPath={['records']}
          trusted={true}
          onClose={() => {}}
        />,
      );
      await waitFor(() => expect(screen.getByText('1–100 of 130')).toBeInTheDocument());
      await userEvent.click(screen.getByRole('button', { name: 'Next page of records' }));
      await waitFor(() => expect(screen.getByText('101–130 of 130')).toBeInTheDocument());

      const list = document.querySelector('.variable-modal-table-wrap') as HTMLDivElement;
      list.scrollTop = 310;
      await userEvent.click(screen.getByRole('button', { name: 'Drill into 112' }));
      const path = await screen.findByRole('navigation', { name: 'Variable path' });
      await waitFor(() => expect(screen.getByText('"x"')).toBeInTheDocument());

      const crumb = within(path).getByRole('button', { name: /^records\s*·\s*101–130$/ });
      await userEvent.click(crumb);
      await waitFor(() => expect(screen.getByText('101–130 of 130')).toBeInTheDocument());
      expect(screen.queryByRole('navigation', { name: 'Variable path' })).toBeNull();
      const restored = document.querySelector('.variable-modal-table-wrap') as HTMLDivElement;
      await waitFor(() => expect(restored.scrollTop).toBe(310));

      // With a Tree branch open the list is shorter on return, so the drilled row is
      // scrolled into view instead.
      const scrolled: string[] = [];
      HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
        scrolled.push(this.dataset.path ?? '');
      };
      await userEvent.click(screen.getByRole('button', { name: 'Tree' }));
      await userEvent.click(await screen.findByRole('button', { name: 'Expand 112' }));
      await waitFor(() => expect(screen.getByText('"x"')).toBeInTheDocument());
      await userEvent.click(screen.getByRole('button', { name: 'Drill into 115' }));
      const path2 = await screen.findByRole('navigation', { name: 'Variable path' });
      await userEvent.click(within(path2).getByRole('button', { name: /^records/ }));
      await waitFor(() => expect(scrolled).toEqual(['115']));
      // Applied once: later changes to the list (here, opening a branch) leave it alone.
      await userEvent.click(screen.getByRole('button', { name: 'Expand 101' }));
      await waitFor(() =>
        expect(screen.getByRole('button', { name: 'Collapse 101' })).toBeInTheDocument(),
      );
      await waitFor(() => expect(screen.getByText('"x"')).toBeInTheDocument());
      expect(scrolled).toEqual(['115']);
    } finally {
      delete proto.scrollTop;
      delete (HTMLElement.prototype as unknown as Record<string, unknown>).scrollIntoView;
    }
  });
});

describe('VariableModal Raw colors and Copy (#1196)', () => {
  const E = '\u001b';
  const colored = `{ name: ${E}[32m'Io'${E}[39m, radiusKm: ${E}[33m1821.6${E}[39m }`;
  const plain = "{ name: 'Io', radiusKm: 1821.6 }";

  function mockClipboard() {
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    return writeText;
  }

  const arrayVar: Variable = {
    name: 'moons',
    value: 'Array(4)',
    type: 'Array',
    variablesReference: 9,
    indexedVariables: 4,
    collectionKind: 'array',
    evaluateName: 'moons',
  };

  function arrayKernel(richText: string | undefined) {
    return debugKernel({
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables:
        richText === undefined ? undefined : () => ({ data: { 'text/plain': richText } }),
    });
  }

  function open(kernel: ReturnType<typeof debugKernel>, variable: Variable) {
    return render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={variable}
        rootPath={[variable.name]}
        trusted={false}
        onClose={() => {}}
      />,
    );
  }

  it('shows ANSI colors as styled spans, never the escape characters', async () => {
    const kernel = arrayKernel(colored);
    open(kernel, { ...arrayVar, variablesReference: 0 });
    const pre = await waitFor(() => {
      const el = document.querySelector('.variable-modal-raw-pre');
      expect(el).not.toBeNull();
      expect(el?.textContent).toBe(plain);
      return el as HTMLElement;
    });
    expect(pre.textContent).not.toContain('\u001b');
    expect(pre.textContent).not.toContain('[32m');
    const spans = Array.from(pre.querySelectorAll('span'));
    expect(spans.map(s => [s.textContent, s.className])).toEqual([
      ["'Io'", 'gn-ansi-fg-2'],
      ['1821.6', 'gn-ansi-fg-3'],
    ]);
  });

  it('renders truecolor and 256-color as inline styles and drops other sequences', async () => {
    const kernel = arrayKernel(
      `${E}[38;2;10;20;30mrgb${E}[0m ${E}[2Kgone${E}]8;;u${E}\\link${E}]8;;${E}\\`,
    );
    open(kernel, { ...arrayVar, variablesReference: 0 });
    const pre = await waitFor(() => {
      const el = document.querySelector('.variable-modal-raw-pre') as HTMLElement;
      expect(el.textContent).toBe('rgb gonelink');
      return el;
    });
    expect((pre.querySelector('span') as HTMLElement).style.color).toBe('rgb(10, 20, 30)');
  });

  it('shows plain text without ANSI as it is, with no spans', async () => {
    const kernel = arrayKernel('just text');
    open(kernel, { ...arrayVar, variablesReference: 0 });
    const pre = await waitFor(() => {
      const el = document.querySelector('.variable-modal-raw-pre') as HTMLElement;
      expect(el.textContent).toBe('just text');
      return el;
    });
    expect(pre.querySelector('span')).toBeNull();
  });

  it('highlights JSON with the notebook highlighter and keeps the text', async () => {
    const kernel = debugKernel({
      richInspectVariables: () => ({ data: { 'application/json': { a: 1, b: 'x' } } }),
    });
    open(kernel, { ...arrayVar, variablesReference: 0 });
    const text = '{\n  "a": 1,\n  "b": "x"\n}';
    const pre = await waitFor(
      () => {
        const el = document.querySelector('.variable-modal-raw-pre') as HTMLElement;
        expect(el.textContent).toBe(text);
        expect(el.querySelectorAll('span[class]').length).toBeGreaterThan(0);
        return el;
      },
      { timeout: 5000 },
    );
    expect(pre.textContent).toBe(text);
  });

  const richCalls = (kernel: ReturnType<typeof debugKernel>) =>
    kernel.requestDebug.mock.calls.filter(c => c[0].command === 'richInspectVariables').length;

  /** Holds the replies to `command` until `release()`; the kernel answers others at once. */
  function holdCommand(kernel: ReturnType<typeof debugKernel>, command: string) {
    const original = kernel.requestDebug.getMockImplementation() as (req: { command: string }) => {
      done: Promise<unknown>;
    };
    const gate = deferred<void>();
    let released = false;
    kernel.requestDebug.mockImplementation(((req: { command: string }) => {
      const reply = original(req);
      if (req.command !== command || released) return reply;
      return { done: gate.promise.then(() => reply.done) };
    }) as never);
    return {
      release: () => {
        released = true;
        gate.resolve();
      },
    };
  }

  /** A `ClipboardItem` stand-in and a `clipboard.write` that reads the blob it is given. */
  function mockClipboardItem(options: { rejectPromises?: boolean } = {}) {
    class FakeClipboardItem {
      readonly items: Record<string, Promise<Blob> | Blob>;
      constructor(items: Record<string, Promise<Blob> | Blob>) {
        if (options.rejectPromises && Object.values(items).some(v => v instanceof Promise)) {
          throw new TypeError('Promise values are not supported');
        }
        this.items = items;
      }
    }
    vi.stubGlobal('ClipboardItem', FakeClipboardItem);
    const written: string[] = [];
    const writeText = vi.fn(async () => {});
    const write = vi.fn(async (items: FakeClipboardItem[]) => {
      for (const item of items) {
        const blob = await item.items['text/plain'];
        written.push(
          await new Promise<string>((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(String(reader.result));
            reader.onerror = () => reject(reader.error);
            reader.readAsText(blob);
          }),
        );
      }
    });
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText, write },
    });
    return { write, writeText, written };
  }

  const copyButton = (name = 'Copy value of moons') => screen.getByRole('button', { name });
  const tableBundle = (text: string) => ({
    data: {
      [DATA_RESOURCE_MIME]: {
        schema: { fields: [{ name: 'moon', type: 'string' }] },
        data: [{ moon: 'Ganymede' }],
        ganymede: { rows: 1, shown: 1 },
      },
      'text/plain': text,
    },
    metadata: {},
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('copies the whole rich text, stripped, from Tree view after fetching it', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(screen.getByRole('button', { name: 'Tree' }));
    await waitFor(() =>
      expect(screen.getByRole('treegrid', { name: 'moons tree' })).toBeInTheDocument(),
    );
    expect(richCalls(kernel)).toBe(0);
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
    expect(richCalls(kernel)).toBe(1);
    // Copy does not change the view, and a second Copy reuses the text it fetched.
    expect(screen.getByRole('button', { name: 'Tree' })).toHaveAttribute('aria-pressed', 'true');
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(richCalls(kernel)).toBe(1);
  });

  it('copies from Table without changing what Table shows, even when the bundle has a DataResource', async () => {
    const writeText = mockClipboard();
    const kernel = debugKernel({
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => tableBundle(colored),
    });
    const { container } = open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByText(/of 4/)).toBeInTheDocument();
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
    expect(richCalls(kernel)).toBe(1);
    // Still the kernel's paged table with its filter and footer, not the rich grid.
    expect(screen.getByRole('button', { name: 'Table' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByText(/of 4/)).toBeInTheDocument();
    expect(container.querySelector('.gm-table')).toBeNull();
  });

  it('copies the value, stripped, when the kernel has no rich text', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(undefined);
    open(kernel, { ...arrayVar, value: `${E}[33mArray(4)${E}[39m` });
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(screen.getByRole('button', { name: 'Tree' }));
    await waitFor(() =>
      expect(screen.getByRole('treegrid', { name: 'moons tree' })).toBeInTheDocument(),
    );
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith('Array(4)'));
  });

  it('copies the stripped value without asking the kernel when the variable has no inspect name', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    const { evaluateName: _drop, ...unnamed } = arrayVar;
    render(
      <VariableModal
        kernel={kernel}
        capabilities={basicCaps}
        variable={{ ...unnamed, value: `${E}[33mArray(4)${E}[39m` }}
        rootPath={['a', 'moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith('Array(4)'));
    expect(richCalls(kernel)).toBe(0);
  });

  it('makes one richInspectVariables request for two Copy clicks before it answers', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'richInspectVariables');
    await userEvent.click(copyButton());
    await userEvent.click(copyButton());
    expect(richCalls(kernel)).toBe(1);
    expect(writeText).not.toHaveBeenCalled();
    hold.release();
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(writeText).toHaveBeenNthCalledWith(1, plain);
    expect(writeText).toHaveBeenNthCalledWith(2, plain);
    expect(richCalls(kernel)).toBe(1);
  });

  it('lets Raw load normally after a Copy during a Refresh', async () => {
    const writeText = mockClipboard();
    const kernel = debugKernel({
      evaluate: () => ({
        result: 'Array(4)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 4,
        collectionKind: 'array',
      }),
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => ({ data: { 'text/plain': colored } }),
    });
    render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={arrayVar}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'evaluate');
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
    hold.release();
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    await userEvent.click(screen.getByRole('button', { name: 'Raw' }));
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe(plain),
    );
  });

  it('copies the refreshed text, not the old Raw text, when Copy is clicked during a Refresh', async () => {
    const writeText = mockClipboard();
    let version = 1;
    const kernel = debugKernel({
      evaluate: () => ({
        result: 'Array(4)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 4,
        collectionKind: 'array',
      }),
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => ({ data: { 'text/plain': `version ${version}` } }),
    });
    render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={arrayVar}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(screen.getByRole('button', { name: 'Raw' }));
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe('version 1'),
    );
    version = 2;
    const hold = holdCommand(kernel, 'evaluate');
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await userEvent.click(screen.getByRole('button', { name: 'Copy raw text' }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith('version 2'));
    hold.release();
  });

  it('writes nothing and shows no "Copied" when the dialog moved on while Copy fetched', async () => {
    const writeText = mockClipboard();
    const kernel = debugKernel({
      evaluate: () => ({
        result: 'Array(4)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 4,
        collectionKind: 'array',
      }),
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => ({ data: { 'text/plain': colored } }),
    });
    render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={arrayVar}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'richInspectVariables');
    await userEvent.click(copyButton());
    // A refresh starts a new session while the copy's fetch is out.
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(writeText).not.toHaveBeenCalled();
    expect(copyButton()).toHaveTextContent('Copy');
    expect(copyButton()).not.toHaveTextContent('Copied');
  });

  it('writes nothing when the dialog closes while Copy fetched, and sets no state after', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    const view = open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'richInspectVariables');
    await userEvent.click(copyButton());
    const timers = vi.spyOn(globalThis, 'setTimeout');
    view.unmount();
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(writeText).not.toHaveBeenCalled();
    expect(timers.mock.calls.some(c => c[1] === 1500)).toBe(false);
  });

  it('starts the clipboard write inside the click with a ClipboardItem that resolves to the full text', async () => {
    const { write, writeText, written } = mockClipboardItem();
    const kernel = arrayKernel(colored);
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'richInspectVariables');
    await userEvent.click(copyButton());
    // Written before the kernel answered: the gesture is still the click's.
    expect(write).toHaveBeenCalledTimes(1);
    expect(writeText).not.toHaveBeenCalled();
    expect(copyButton()).not.toHaveTextContent('Copied');
    hold.release();
    await waitFor(() => expect(copyButton()).toHaveTextContent('Copied'));
    expect(written).toEqual([plain]);
    expect(writeText).not.toHaveBeenCalled();
  });

  it('rejects the ClipboardItem when the text went stale, so nothing is copied', async () => {
    const { write, written } = mockClipboardItem();
    const kernel = debugKernel({
      evaluate: () => ({
        result: 'Array(4)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 4,
        collectionKind: 'array',
      }),
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => ({ data: { 'text/plain': colored } }),
    });
    render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={arrayVar}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    const hold = holdCommand(kernel, 'richInspectVariables');
    await userEvent.click(copyButton());
    expect(write).toHaveBeenCalledTimes(1);
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(written).toEqual([]);
    expect(copyButton()).not.toHaveTextContent('Copied');
  });

  it('waits for the text and uses writeText when ClipboardItem cannot take a promise', async () => {
    const { write, writeText } = mockClipboardItem({ rejectPromises: true });
    const kernel = arrayKernel(colored);
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
    expect(write).not.toHaveBeenCalled();
    await waitFor(() => expect(copyButton()).toHaveTextContent('Copied'));
  });

  it('uses writeText after the text arrives when there is no ClipboardItem', async () => {
    const writeText = mockClipboard();
    vi.stubGlobal('ClipboardItem', undefined);
    const kernel = arrayKernel(colored);
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
  });

  it('copies plain text from Raw inside the click and shows "Copied" only once the write resolves', async () => {
    const write = deferred<void>();
    const writeText = vi.fn(() => write.promise);
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    const kernel = arrayKernel(colored);
    open(kernel, { ...arrayVar, variablesReference: 0 });
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe(plain),
    );
    const button = screen.getByRole('button', { name: 'Copy raw text' });
    await userEvent.click(button);
    expect(writeText).toHaveBeenCalledWith(plain);
    expect(button).not.toHaveTextContent('Copied');
    write.resolve();
    await waitFor(() => expect(button).toHaveTextContent('Copied'));
  });

  it('copies the child, not the parent, after drilling in and clicking Copy again', async () => {
    const writeText = mockClipboard();
    const kernel = debugKernel({
      variables: (args: Record<string, unknown>) =>
        args.variablesReference === 11
          ? {
              variables: [{ name: 'k', value: '1', type: 'number', variablesReference: 0 }],
              total: 1,
            }
          : {
              variables: [
                {
                  name: '0',
                  value: 'Object',
                  type: 'Object',
                  variablesReference: 11,
                  namedVariables: 1,
                  collectionKind: 'object',
                  entryKind: 'index',
                  evaluateName: 'moons[0]',
                },
              ],
              total: 4,
            },
      richInspectVariables: (args: Record<string, unknown>) => ({
        data: { 'text/plain': args.variableName === 'moons[0]' ? 'child text' : plain },
      }),
    });
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenLastCalledWith(plain));
    await userEvent.click(screen.getByRole('button', { name: 'Drill into 0' }));
    await waitFor(() =>
      expect(screen.getByRole('navigation', { name: 'Variable path' })).toBeInTheDocument(),
    );
    await userEvent.click(await screen.findByRole('button', { name: 'Copy value of 0' }));
    await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('child text'));
    expect(writeText).toHaveBeenCalledTimes(2);
  });

  // Uses this block's fixtures; not about Copy.
  describe('Table rows (#1258)', () => {
    it('drills in on a double-click on an expandable row, but not on one in its actions cell', async () => {
      const kernel = debugKernel({
        variables: (args: Record<string, unknown>) =>
          args.variablesReference === 11
            ? {
                variables: [{ name: 'k', value: '1', type: 'number', variablesReference: 0 }],
                total: 1,
              }
            : {
                variables: [
                  {
                    name: '0',
                    value: 'Object',
                    type: 'Object',
                    variablesReference: 11,
                    namedVariables: 1,
                    collectionKind: 'object',
                    entryKind: 'index',
                    evaluateName: 'moons[0]',
                  },
                ],
                total: 1,
              },
      });
      open(kernel, arrayVar);
      const drill = await screen.findByRole('button', { name: 'Drill into 0' });
      const actions = drill.closest('td')!;
      await userEvent.dblClick(actions);
      expect(screen.queryByRole('navigation', { name: 'Variable path' })).not.toBeInTheDocument();
      await userEvent.dblClick(drill.closest('tr')!.querySelector('td')!);
      await waitFor(() =>
        expect(screen.getByRole('navigation', { name: 'Variable path' })).toBeInTheDocument(),
      );
    });
  });

  it('copies the full text, not the summary, when Copy is clicked in Raw while the bundle loads', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    const hold = holdCommand(kernel, 'richInspectVariables');
    open(kernel, { ...arrayVar, variablesReference: 0 });
    const button = await screen.findByRole('button', { name: 'Copy raw text' });
    await userEvent.click(button);
    // Still loading: the summary must not be written in place of the value.
    expect(writeText).not.toHaveBeenCalled();
    hold.release();
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(plain));
    expect(writeText).toHaveBeenCalledTimes(1);
  });

  it('writes text the view already has synchronously inside the click', async () => {
    const writeText = mockClipboard();
    const kernel = arrayKernel(colored);
    open(kernel, { ...arrayVar, variablesReference: 0 });
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe(plain),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Copy raw text' }));
    // No await between the click and this check: the write began inside the gesture.
    expect(writeText).toHaveBeenCalledWith(plain);
  });

  it('asks the kernel again on the next Copy after a fetch that failed', async () => {
    const writeText = mockClipboard();
    let calls = 0;
    const kernel = debugKernel({
      variables: () => ({
        variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
        total: 4,
      }),
      richInspectVariables: () => (++calls === 1 ? undefined : { data: { 'text/plain': colored } }),
    });
    open(kernel, arrayVar);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    expect(richCalls(kernel)).toBe(1);
    await userEvent.click(copyButton());
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(richCalls(kernel)).toBe(2);
    expect(writeText).toHaveBeenLastCalledWith(plain);
  });

  it('sets no "Copied" state when the write resolves after the dialog closed', async () => {
    const write = deferred<void>();
    const writeText = vi.fn(() => write.promise);
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    const kernel = arrayKernel(colored);
    const view = open(kernel, { ...arrayVar, variablesReference: 0 });
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe(plain),
    );
    await userEvent.click(screen.getByRole('button', { name: 'Copy raw text' }));
    const timers = vi.spyOn(globalThis, 'setTimeout');
    view.unmount();
    write.resolve();
    await new Promise(resolve => setTimeout(resolve, 20));
    expect(timers.mock.calls.some(c => c[1] === 1500)).toBe(false);
  });

  it('shows no "Copied" when the browser refuses the write', async () => {
    const writeText = vi.fn(() => Promise.reject(new Error('NotAllowedError')));
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    const kernel = arrayKernel(colored);
    open(kernel, { ...arrayVar, variablesReference: 0 });
    await waitFor(() =>
      expect(document.querySelector('.variable-modal-raw-pre')?.textContent).toBe(plain),
    );
    const button = screen.getByRole('button', { name: 'Copy raw text' });
    await userEvent.click(button);
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(writeText).toHaveBeenCalledTimes(1);
    expect(button).not.toHaveTextContent('Copied');
  });
});

describe('VariableModal row Copy (#1304)', () => {
  const E = '\u001b';
  const colored = `[ ${E}[32m'a'${E}[39m, ${E}[33m2${E}[39m ]`;
  const plain = "[ 'a', 2 ]";
  const arrayVar: Variable = {
    name: 'moons',
    value: 'Array(3)',
    type: 'Array',
    variablesReference: 9,
    indexedVariables: 3,
    collectionKind: 'array',
    evaluateName: 'moons',
  };
  const children = [
    {
      name: '0',
      value: 'Array(2)',
      type: 'Array',
      variablesReference: 11,
      indexedVariables: 2,
      collectionKind: 'array',
      entryKind: 'index',
      evaluateName: 'moons[0]',
    },
    {
      name: '1',
      value: 'Object',
      type: 'Object',
      variablesReference: 12,
      namedVariables: 1,
      collectionKind: 'object',
      entryKind: 'index',
      evaluateName: 'moons[1]',
    },
    {
      name: '2',
      value: `${E}[32mshort${E}[39m`,
      type: 'string',
      variablesReference: 0,
      entryKind: 'index',
    },
  ];

  function rowKernel(options: { fullText?: (name: string) => string } = {}) {
    const fullText = options.fullText ?? ((name: string) => `full ${name} ${colored}`);
    return debugKernel({
      evaluate: () => ({
        result: 'Array(3)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 3,
        collectionKind: 'array',
      }),
      variables: (args: Record<string, unknown>) =>
        args.variablesReference === 9
          ? { variables: children, total: 3 }
          : { variables: [], total: 0 },
      richInspectVariables: (args: Record<string, unknown>) => ({
        data: { 'text/plain': fullText(String(args.variableName)) },
      }),
    });
  }

  function open(kernel: ReturnType<typeof debugKernel>) {
    return render(
      <VariableModal
        kernel={kernel}
        capabilities={fullCaps}
        variable={arrayVar}
        rootPath={['moons']}
        trusted={false}
        onClose={() => {}}
      />,
    );
  }

  const richCalls = (kernel: ReturnType<typeof debugKernel>) =>
    kernel.requestDebug.mock.calls.filter(c => c[0].command === 'richInspectVariables');
  const rowCopy = (name: string) => screen.getByRole('button', { name: `Copy value of ${name}` });
  const full = (name: string) => `full ${name} ${plain}`;

  function mockWriteText(impl: (text: string) => Promise<void> = async () => {}) {
    const writeText = vi.fn(impl);
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    vi.stubGlobal('ClipboardItem', undefined);
    return writeText;
  }

  function mockClipboardItem() {
    class FakeClipboardItem {
      readonly items: Record<string, Promise<Blob> | Blob>;
      constructor(items: Record<string, Promise<Blob> | Blob>) {
        this.items = items;
      }
    }
    vi.stubGlobal('ClipboardItem', FakeClipboardItem);
    const written: string[] = [];
    const writeText = vi.fn(async () => {});
    const write = vi.fn(async (items: FakeClipboardItem[]) => {
      for (const item of items) {
        const blob = await item.items['text/plain'];
        written.push(
          await new Promise<string>((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(String(reader.result));
            reader.onerror = () => reject(reader.error);
            reader.readAsText(blob);
          }),
        );
      }
    });
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText, write },
    });
    return { write, writeText, written };
  }

  function holdRich(kernel: ReturnType<typeof debugKernel>) {
    const original = kernel.requestDebug.getMockImplementation() as (req: { command: string }) => {
      done: Promise<unknown>;
    };
    const gate = deferred<void>();
    let released = false;
    kernel.requestDebug.mockImplementation(((req: { command: string }) => {
      const reply = original(req);
      if (req.command !== 'richInspectVariables' || released) return reply;
      return { done: gate.promise.then(() => reply.done) };
    }) as never);
    return {
      release: () => {
        released = true;
        gate.resolve();
      },
    };
  }

  async function openView(kernel: ReturnType<typeof debugKernel>, view: 'Table' | 'Tree') {
    open(kernel);
    await waitFor(() => expect(screen.getByRole('table')).toBeInTheDocument());
    await waitFor(() => expect(rowCopy('0')).toBeInTheDocument());
    if (view === 'Tree') {
      await userEvent.click(screen.getByRole('button', { name: 'Tree' }));
      await waitFor(() => expect(screen.getByRole('treegrid')).toBeInTheDocument());
      await waitFor(() => expect(rowCopy('0')).toBeInTheDocument());
    }
  }

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  for (const view of ['Tree', 'Table'] as const) {
    it(`${view}: a row's Copy writes its whole value, ANSI stripped, and then shows Copied`, async () => {
      const writeText = mockWriteText();
      const kernel = rowKernel();
      await openView(kernel, view);
      await userEvent.click(rowCopy('0'));
      await waitFor(() => expect(writeText).toHaveBeenCalledWith(full('moons[0]')));
      expect(richCalls(kernel).map(c => c[0].arguments)).toEqual([{ variableName: 'moons[0]' }]);
      await waitFor(() => expect(rowCopy('0')).toHaveTextContent('Copied'));
      // Only the copied row says so.
      expect(rowCopy('1')).toHaveTextContent('Copy');
      expect(rowCopy('1')).not.toHaveTextContent('Copied');
      expect(rowCopy('2')).not.toHaveTextContent('Copied');
    });
  }

  it('asks the kernel once per row per session', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(richCalls(kernel)).toHaveLength(1);
    await userEvent.click(rowCopy('1'));
    await waitFor(() => expect(writeText).toHaveBeenLastCalledWith(full('moons[1]')));
    expect(richCalls(kernel)).toHaveLength(2);
  });

  it('asks again in a new session (refresh)', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    await waitFor(() => expect(rowCopy('0')).toBeInTheDocument());
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(richCalls(kernel)).toHaveLength(2);
  });

  // The row's value reaches the dialog already stripped of escapes (variables.ts does that for
  // child values), so this proves the no-name fallback path and its no-request rule, not the
  // `stripAnsi` call in `copyTextForNode`; no constructible node keeps escapes in `value`.
  it('writes the plain summary of a row the kernel cannot name, with no request', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Tree');
    await userEvent.click(rowCopy('2'));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith('short'));
    expect(richCalls(kernel)).toHaveLength(0);
    await waitFor(() => expect(rowCopy('2')).toHaveTextContent('Copied'));
  });

  it('shows no Copied when the write is refused', async () => {
    const writeText = mockWriteText(() => Promise.reject(new Error('NotAllowedError')));
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(rowCopy('0')).not.toHaveTextContent('Copied');
  });

  it('shows no Copied when ClipboardItem.write is refused', async () => {
    const { write } = mockClipboardItem();
    write.mockImplementation(async () => {
      throw new Error('NotAllowedError');
    });
    const kernel = rowKernel();
    await openView(kernel, 'Tree');
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(write).toHaveBeenCalledTimes(1));
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(rowCopy('0')).not.toHaveTextContent('Copied');
  });

  it('starts the write inside the click with a ClipboardItem that resolves to the full value', async () => {
    const { write, writeText, written } = mockClipboardItem();
    const kernel = rowKernel();
    await openView(kernel, 'Tree');
    const hold = holdRich(kernel);
    await userEvent.click(rowCopy('0'));
    expect(write).toHaveBeenCalledTimes(1);
    expect(writeText).not.toHaveBeenCalled();
    expect(rowCopy('0')).not.toHaveTextContent('Copied');
    hold.release();
    await waitFor(() => expect(rowCopy('0')).toHaveTextContent('Copied'));
    expect(written).toEqual([full('moons[0]')]);
  });

  it('writes nothing when the session changes while the row text is fetched', async () => {
    const { write, writeText, written } = mockClipboardItem();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    const hold = holdRich(kernel);
    await userEvent.click(rowCopy('0'));
    expect(write).toHaveBeenCalledTimes(1);
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(written).toEqual([]);
    expect(writeText).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Copy value of 0' })).not.toHaveTextContent('Copied');
  });

  it('writes no text when the session changes and there is no ClipboardItem', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    const hold = holdRich(kernel);
    await userEvent.click(rowCopy('0'));
    await userEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled());
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(writeText).not.toHaveBeenCalled();
  });

  it('keeps two rows copied quickly apart: each writes its own value, the last shows Copied', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Tree');
    const hold = holdRich(kernel);
    await userEvent.click(rowCopy('0'));
    await userEvent.click(rowCopy('1'));
    hold.release();
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(writeText.mock.calls.map(c => c[0]).sort()).toEqual(
      [full('moons[0]'), full('moons[1]')].sort(),
    );
    await waitFor(() => expect(rowCopy('1')).toHaveTextContent('Copied'));
    expect(rowCopy('0')).not.toHaveTextContent('Copied');
  });

  it('clears the row Copied timer when the dialog unmounts while Copied shows', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      fireEvent.click(rowCopy('0'));
      await waitFor(() => expect(rowCopy('0')).toHaveTextContent('Copied'));
      expect(writeText).toHaveBeenCalledTimes(1);
      expect(vi.getTimerCount()).toBeGreaterThan(0);
      cleanup();
      // Let React's own unmount work settle; the 1.5 s Copied timer is still pending unless
      // the unmount effect cleared it.
      await act(async () => {
        vi.advanceTimersByTime(100);
      });
      expect(vi.getTimerCount()).toBe(0);
      await act(async () => {
        vi.advanceTimersByTime(1500);
      });
      expect(vi.getTimerCount()).toBe(0);
    } finally {
      vi.useRealTimers();
    }
  });

  it('asks again after a failed fetch: the first Copy writes the summary, the second the full value', async () => {
    const writeText = mockWriteText();
    let failures = 1;
    const kernel = rowKernel();
    const base = kernel.requestDebug.getMockImplementation() as (req: { command: string }) => {
      done: Promise<unknown>;
    };
    kernel.requestDebug.mockImplementation(((req: { command: string }) => {
      if (req.command === 'richInspectVariables' && failures-- > 0) {
        return { done: Promise.resolve({ content: { success: false, message: 'boom' } }) };
      }
      return base(req);
    }) as never);
    await openView(kernel, 'Table');
    await userEvent.click(rowCopy('0'));
    // A failed fetch has no bundle, so the row's summary is what gets written.
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    expect(writeText).toHaveBeenLastCalledWith('Array(2)');
    expect(richCalls(kernel)).toHaveLength(1);
    await userEvent.click(rowCopy('0'));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(richCalls(kernel)).toHaveLength(2);
    expect(writeText).toHaveBeenLastCalledWith(full('moons[0]'));
  });

  it('writes nothing when the dialog unmounts while the row text is fetched', async () => {
    const writeText = mockWriteText();
    const kernel = rowKernel();
    await openView(kernel, 'Table');
    const hold = holdRich(kernel);
    await userEvent.click(rowCopy('0'));
    expect(richCalls(kernel)).toHaveLength(1);
    cleanup();
    hold.release();
    await new Promise(resolve => setTimeout(resolve, 50));
    expect(writeText).not.toHaveBeenCalled();
  });

  describe('Copied timers', () => {
    afterEach(() => {
      vi.useRealTimers();
    });

    it("a second row copied within the first one's 1.5 s keeps its own full 1.5 s", async () => {
      const writeText = mockWriteText();
      const kernel = rowKernel();
      await openView(kernel, 'Tree');
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      const settle = (ms: number) =>
        act(async () => {
          await vi.advanceTimersByTimeAsync(ms);
        });
      fireEvent.click(rowCopy('0'));
      await settle(0);
      expect(writeText).toHaveBeenCalledTimes(1);
      expect(rowCopy('0')).toHaveTextContent('Copied');
      await settle(1000);
      fireEvent.click(rowCopy('1'));
      await settle(0);
      expect(writeText).toHaveBeenCalledTimes(2);
      expect(rowCopy('1')).toHaveTextContent('Copied');
      // Row 0's timer would fire here (t = 1.5 s) and clear row 1's label if it were kept.
      await settle(600);
      expect(rowCopy('1')).toHaveTextContent('Copied');
      await settle(1000);
      expect(rowCopy('1')).not.toHaveTextContent('Copied');
    });

    it('starts no "Copied" timer when the dialog unmounts during the write', async () => {
      const gate = deferred<void>();
      const writeText = mockWriteText(() => gate.promise);
      const kernel = rowKernel();
      await openView(kernel, 'Table');
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      fireEvent.click(rowCopy('0'));
      await act(async () => {
        await vi.advanceTimersByTimeAsync(0);
      });
      expect(writeText).toHaveBeenCalledTimes(1);
      cleanup();
      gate.resolve();
      await act(async () => {
        await vi.advanceTimersByTimeAsync(0);
      });
      expect(vi.getTimerCount()).toBe(0);
    });
  });
});
