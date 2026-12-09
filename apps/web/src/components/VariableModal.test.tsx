import '../test/notebook-env';
import { render, screen, waitFor, within } from '@testing-library/react';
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
