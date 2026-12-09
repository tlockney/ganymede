import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { debugKernel } from '../test/debug-kernel';
import { useVariableModal } from './useVariableModal';
import { DATA_RESOURCE_MIME, type InspectorCapabilities, type Variable } from './variables';

afterEach(() => {
  vi.useRealTimers();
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
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

describe('useVariableModal (#1105)', () => {
  it('isolates an eval-group ref on open, pages at 100 default, and supports 50/100/250 page sizes', async () => {
    const kernel = debugKernel({
      evaluate: () => ({
        result: 'Array(260)',
        type: 'Array',
        variablesReference: 700,
        indexedVariables: 260,
        collectionKind: 'array',
      }),
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        return {
          variables: Array.from({ length: Math.min(count, Math.max(0, 260 - start)) }, (_, i) => ({
            name: String(start + i),
            value: String((start + i) * 2),
            type: 'number',
            variablesReference: 0,
            entryKind: 'index',
          })),
          total: 260,
        };
      },
    });

    const initial: Variable = {
      name: 'nums',
      value: 'Array(260)',
      type: 'Array',
      variablesReference: 10,
      indexedVariables: 260,
      collectionKind: 'array',
      evaluateName: 'nums',
    };

    const { result } = renderHook(() =>
      useVariableModal({
        kernel,
        capabilities: fullCaps,
        initialVariable: initial,
        rootPath: ['nums'],
      }),
    );

    await waitFor(() => expect(result.current.items).toHaveLength(100));
    expect(result.current.view).toBe('table');
    expect(result.current.pageSize).toBe(100);
    expect(result.current.active.variablesReference).toBe(700);
    expect(result.current.page).toMatchObject({
      start: 0,
      pageSize: 100,
      count: 100,
      total: 260,
      hasMore: true,
      totalKnown: true,
    });

    // Uses the isolated eval ref (700), not the sidebar ref (10).
    expect(kernel.requestDebug).toHaveBeenCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: { variablesReference: 700, start: 0, count: 100 },
      }),
    );

    // Go to page 2 (start 100), then change page size to 250 (resets to start 0).
    act(() => result.current.goToPage(100));
    await waitFor(() => expect(result.current.page?.start).toBe(100));
    expect(result.current.items[0]?.name).toBe('100');

    act(() => result.current.goToPage(100, 250));
    await waitFor(() => expect(result.current.items).toHaveLength(250));
    expect(result.current.pageSize).toBe(250);
    expect(result.current.page?.start).toBe(0);
    expect(result.current.page?.hasMore).toBe(true);

    // Clamp past-end start requests cleanly.
    act(() => result.current.goToPage(500));
    await waitFor(() => expect(result.current.page?.start).toBe(250));
    expect(result.current.items).toHaveLength(10);
    expect(result.current.page?.hasMore).toBe(false);
  });

  it('debounces server-side filter, cycles column sorts, and falls back to client filter/sort on legacy kernels', async () => {
    const serverKernel = debugKernel({
      evaluate: () => ({
        result: 'Map(3)',
        type: 'Map',
        variablesReference: 50,
        indexedVariables: 3,
        collectionKind: 'map',
      }),
      variables: (args: Record<string, unknown>) => {
        const q = String(args.query ?? '');
        const rows = [
          { name: 'b', value: '20', type: 'number', variablesReference: 0 },
          { name: 'a', value: '10', type: 'number', variablesReference: 0 },
          { name: 'c', value: '30', type: 'number', variablesReference: 0 },
        ].filter(r => !q || r.name.includes(q));
        return { variables: rows, total: 3, totalMatched: rows.length };
      },
    });
    const mapVar: Variable = {
      name: 'scores',
      value: 'Map(3)',
      type: 'Map',
      variablesReference: 5,
      indexedVariables: 3,
      collectionKind: 'map',
      evaluateName: 'scores',
    };

    const { result, unmount } = renderHook(() =>
      useVariableModal({
        kernel: serverKernel,
        capabilities: fullCaps,
        initialVariable: mapVar,
        rootPath: ['scores'],
      }),
    );

    await waitFor(() => expect(result.current.items).toHaveLength(3));
    expect(result.current.clientFallbackMode).toBeNull();

    // Debounced server filter.
    act(() => result.current.setFilter('b'));
    await waitFor(() => expect(result.current.items).toHaveLength(1));
    expect(serverKernel.requestDebug).toHaveBeenLastCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: expect.objectContaining({ variablesReference: 50, query: 'b' }),
      }),
    );

    // Cycle key sort: natural -> key:asc -> key:desc -> natural.
    act(() => result.current.cycleColumnSort('key'));
    await waitFor(() => expect(result.current.sortBy).toBe('key'));
    expect(result.current.sortDir).toBe('asc');

    act(() => result.current.cycleColumnSort('key'));
    await waitFor(() => expect(result.current.sortDir).toBe('desc'));

    act(() => result.current.cycleColumnSort('key'));
    await waitFor(() => expect(result.current.sortBy).toBe('natural'));
    unmount();

    // Client fallback mode on a multi-page collection when kernel lacks filter/sort.
    const legacyKernel = debugKernel({
      variables: () => ({
        variables: [
          { name: 'zeta', value: '20', type: 'number', variablesReference: 0 },
          { name: 'alpha', value: '5', type: 'number', variablesReference: 0 },
        ],
        total: 200,
      }),
    });
    const legacyVar: Variable = {
      name: 'legacy',
      value: 'dict(200)',
      type: 'dict',
      variablesReference: 11,
      namedVariables: 200,
    };
    const legacy = renderHook(() =>
      useVariableModal({
        kernel: legacyKernel,
        capabilities: basicCaps,
        initialVariable: legacyVar,
        rootPath: ['legacy'],
      }),
    );
    await waitFor(() => expect(legacy.result.current.items).toHaveLength(2));
    expect(legacy.result.current.clientFallbackMode).toBeNull();

    act(() => legacy.result.current.setSort('value', 'asc'));
    expect(legacy.result.current.clientFallbackMode).toBe('sort');
    expect(legacy.result.current.items.map(i => i.name)).toEqual(['alpha', 'zeta']);

    act(() => legacy.result.current.setFilter('alp'));
    expect(legacy.result.current.clientFallbackMode).toBe('both');
    expect(legacy.result.current.items.map(i => i.name)).toEqual(['alpha']);
  });

  it('drills into nested containers, jumps breadcrumbs, expands tree branches, and pages inline children', async () => {
    const kernel = debugKernel({
      variables: (args: Record<string, unknown>) => {
        const ref = Number(args.variablesReference);
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        if (ref === 1) {
          return {
            variables: [
              {
                name: 'nested',
                value: 'Object',
                type: 'Object',
                variablesReference: 2,
                namedVariables: 120,
                collectionKind: 'object',
                evaluateName: 'root.nested',
              },
            ],
            total: 1,
          };
        }
        return {
          variables: Array.from({ length: Math.min(count, Math.max(0, 120 - start)) }, (_, i) => ({
            name: `k${start + i}`,
            value: String(start + i),
            type: 'number',
            variablesReference: 0,
          })),
          total: 120,
        };
      },
    });

    const rootVar: Variable = {
      name: 'root',
      value: 'Object',
      type: 'Object',
      variablesReference: 1,
      namedVariables: 1,
      collectionKind: 'object',
      evaluateName: 'root',
    };
    const { result } = renderHook(() =>
      useVariableModal({
        kernel,
        capabilities: { paging: true, filter: true, sort: true, pureEvaluate: false },
        initialVariable: rootVar,
        rootPath: ['root'],
      }),
    );

    await waitFor(() => expect(result.current.items).toHaveLength(1));
    expect(result.current.view).toBe('tree');

    // Expand nested child inline in Tree view, then page its children.
    const nestedNode = result.current.items[0]!;
    await act(() => result.current.toggleTreeNode(nestedNode));
    await waitFor(() => expect(result.current.items[0]?.children).toHaveLength(100));
    expect(result.current.expanded(result.current.items[0]!)).toBe(true);

    await act(() => result.current.setTreeNodePage(result.current.items[0]!, 100));
    await waitFor(() => expect(result.current.items[0]?.children).toHaveLength(20));
    expect(result.current.items[0]?.children?.[0]?.name).toBe('k100');

    // Collapse keeps loaded children cached.
    await act(() => result.current.toggleTreeNode(result.current.items[0]!));
    expect(result.current.expanded(result.current.items[0]!)).toBe(false);

    // Drill into nested node, then jump back to root breadcrumb.
    act(() => result.current.drillInto(nestedNode));
    await waitFor(() => expect(result.current.trail.map(t => t.name)).toEqual(['root', 'nested']));
    await waitFor(() => expect(result.current.items).toHaveLength(100));
    expect(result.current.items[0]?.name).toBe('k0');

    act(() => result.current.jumpToBreadcrumb(0));
    await waitFor(() => expect(result.current.trail.map(t => t.name)).toEqual(['root']));
    await waitFor(() => expect(result.current.items[0]?.name).toBe('nested'));
  });

  it('self-heals evicted references during loadPage when pureEvaluate is available', async () => {
    let evaluateCount = 0;
    const kernel = debugKernel({
      evaluate: () => {
        evaluateCount++;
        return {
          result: 'Array(150)',
          type: 'Array',
          variablesReference: evaluateCount === 1 ? 100 : 200,
          indexedVariables: 150,
          collectionKind: 'array',
        };
      },
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 100 && args.start === 0) {
          return {
            variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
            total: 150,
          };
        }
        if (args.variablesReference === 100) {
          throw new Error('Unknown variablesReference 100');
        }
        return {
          variables: [{ name: '100', value: '2', type: 'number', variablesReference: 0 }],
          total: 150,
        };
      },
    });

    const arr: Variable = {
      name: 'arr',
      value: 'Array(150)',
      type: 'Array',
      variablesReference: 10,
      indexedVariables: 150,
      collectionKind: 'array',
      evaluateName: 'arr',
    };
    const { result } = renderHook(() =>
      useVariableModal({ kernel, capabilities: fullCaps, initialVariable: arr, rootPath: ['arr'] }),
    );
    await waitFor(() => expect(result.current.items[0]?.name).toBe('0'));

    // Next page triggers eviction on ref 100 -> re-evaluates to ref 200 -> succeeds.
    act(() => result.current.goToPage(100));
    await waitFor(() => expect(result.current.items[0]?.name).toBe('100'));
    expect(result.current.active.variablesReference).toBe(200);
    expect(result.current.error).toBeNull();
  });

  it('drops stale out-of-order page and rich responses when navigating quickly', async () => {
    const firstPage = deferred<Record<string, unknown>>();
    const secondPage = deferred<Record<string, unknown>>();
    const firstRich = deferred<Record<string, unknown>>();
    const kernel = debugKernel({
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 1) return firstPage.promise;
        return secondPage.promise;
      },
      richInspectVariables: () => firstRich.promise,
    });

    const root: Variable = {
      name: 'root',
      value: 'Object',
      type: 'Object',
      variablesReference: 1,
      evaluateName: 'root',
    };
    const child: Variable = {
      name: 'child',
      value: 'Object',
      type: 'Object',
      variablesReference: 2,
      evaluateName: 'root.child',
    };

    const { result } = renderHook(() =>
      useVariableModal({
        kernel,
        capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
        initialVariable: root,
        rootPath: ['root'],
      }),
    );

    // Switch to Raw to kick off richInspectVariables on root, then drill into child before either settles.
    act(() => result.current.setView('raw'));
    act(() => result.current.drillInto(child));

    // Resolve child's page first, then resolve stale root page and stale root rich bundle.
    await act(async () => {
      secondPage.resolve({
        variables: [{ name: 'fresh', value: '42', type: 'number', variablesReference: 0 }],
        total: 1,
      });
      await Promise.resolve();
    });
    await waitFor(() => expect(result.current.items[0]?.name).toBe('fresh'));

    await act(async () => {
      firstPage.resolve({
        variables: [{ name: 'stale', value: '0', type: 'number', variablesReference: 0 }],
        total: 1,
      });
      firstRich.resolve({ data: { 'text/plain': 'STALE RICH' } });
      await Promise.resolve();
    });
    expect(result.current.items.map(i => i.name)).toEqual(['fresh']);
    expect(result.current.richContent.text).not.toBe('STALE RICH');
  });

  it('refreshes via pureEvaluate or non-pureEvaluate path walk and surfaces notices when variables vanish', async () => {
    // 1. pureEvaluate refresh: updates value, then notices when variable is undefined.
    let evalMode: 'updated' | 'sideEffect' | 'missing' = 'updated';
    const evalKernel = debugKernel({
      evaluate: () => {
        if (evalMode === 'updated') {
          return { result: '"v2"', type: 'string', variablesReference: 0 };
        }
        if (evalMode === 'sideEffect') {
          throw new Error('Possible side-effect in debug-evaluation');
        }
        throw new Error('ReferenceError: x is not defined');
      },
      richInspectVariables: () => ({ data: { 'text/plain': 'v2' } }),
    });
    const prim: Variable = {
      name: 'x',
      value: '"v1"',
      type: 'string',
      variablesReference: 0,
      evaluateName: 'x',
    };
    const evalHook = renderHook(() =>
      useVariableModal({
        kernel: evalKernel,
        capabilities: fullCaps,
        initialVariable: prim,
        rootPath: ['\u0001eval'],
      }),
    );
    await waitFor(() => expect(evalHook.result.current.richStatus).toBe('ready'));

    await act(() => evalHook.result.current.refresh());
    expect(evalHook.result.current.active.value).toBe('"v2"');
    expect(evalHook.result.current.notice).toBeNull();

    evalMode = 'sideEffect';
    await act(() => evalHook.result.current.refresh());
    expect(evalHook.result.current.error).toMatch(/read-only/i);
    expect(evalHook.result.current.notice).toBeNull();

    evalMode = 'missing';
    await act(() => evalHook.result.current.refresh());
    expect(evalHook.result.current.notice).toBe('x is no longer defined in this kernel.');
    evalHook.unmount();

    // 2. Non-pureEvaluate refresh walks inspectVariables + drilled trail, and notices when a drilled child vanishes.
    let childPresent = true;
    const walkKernel = debugKernel({
      inspectVariables: () => ({
        variables: [
          {
            name: 'bag',
            value: 'dict(1)',
            type: 'dict',
            variablesReference: 30,
            namedVariables: 1,
          },
        ],
      }),
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 30) {
          return {
            variables: childPresent
              ? [{ name: 'inner', value: 'dict(1)', type: 'dict', variablesReference: 31 }]
              : [],
            total: childPresent ? 1 : 0,
          };
        }
        return {
          variables: [{ name: 'leaf', value: '99', type: 'int', variablesReference: 0 }],
          total: 1,
        };
      },
      richInspectVariables: () => ({
        data: {
          [DATA_RESOURCE_MIME]: { schema: { fields: [{ name: 'leaf' }] }, data: [{ leaf: 99 }] },
        },
      }),
    });
    const bag: Variable = { name: 'bag', value: 'dict(1)', type: 'dict', variablesReference: 30 };
    const walkHook = renderHook(() =>
      useVariableModal({
        kernel: walkKernel,
        capabilities: basicCaps,
        initialVariable: bag,
        rootPath: ['bag'],
      }),
    );
    await waitFor(() => expect(walkHook.result.current.items[0]?.name).toBe('inner'));
    act(() => walkHook.result.current.drillInto(walkHook.result.current.items[0]!));
    await waitFor(() => expect(walkHook.result.current.items[0]?.name).toBe('leaf'));

    // Refresh while child still exists succeeds.
    await act(() => walkHook.result.current.refresh());
    await waitFor(() => expect(walkHook.result.current.items[0]?.name).toBe('leaf'));
    expect(walkHook.result.current.notice).toBeNull();

    // Refresh after drilled child vanishes shows notice.
    childPresent = false;
    await act(() => walkHook.result.current.refresh());
    expect(walkHook.result.current.notice).toBe('inner is no longer defined in this kernel.');
  });

  it('self-heals cdp-kernel empty-reply evicted references ({ variables: [] } with no total)', async () => {
    let evaluateCount = 0;
    const kernel = debugKernel({
      evaluate: () => {
        evaluateCount++;
        return {
          result: 'Array(260)',
          type: 'Array',
          variablesReference: evaluateCount === 1 ? 100 : 200,
          indexedVariables: 260,
          collectionKind: 'array',
        };
      },
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 100 && args.start === 0) {
          return {
            variables: [{ name: '0', value: '1', type: 'number', variablesReference: 0 }],
            total: 260,
            totalMatched: 260,
          };
        }
        // cdp-kernel returns `{ variables: [] }` with no total/totalMatched on evicted ref.
        if (args.variablesReference === 100) {
          return { variables: [] };
        }
        return {
          variables: [{ name: '100', value: '2', type: 'number', variablesReference: 0 }],
          total: 260,
          totalMatched: 260,
        };
      },
    });

    const arr: Variable = {
      name: 'arr',
      value: 'Array(260)',
      type: 'Array',
      variablesReference: 10,
      indexedVariables: 260,
      collectionKind: 'array',
      evaluateName: 'arr',
    };
    const { result } = renderHook(() =>
      useVariableModal({ kernel, capabilities: fullCaps, initialVariable: arr, rootPath: ['arr'] }),
    );
    await waitFor(() => expect(result.current.items[0]?.name).toBe('0'));

    act(() => result.current.goToPage(100));
    await waitFor(() => expect(result.current.items[0]?.name).toBe('100'));
    expect(result.current.active.variablesReference).toBe(200);
    expect(result.current.page?.total).toBe(260);
    expect(result.current.error).toBeNull();
  });

  it('slices non-paging kernels client-side and clamps cleanly when collection shrinks below pageSize', async () => {
    let length = 120;
    const kernel = debugKernel({
      // Non-paging kernel ignores start/count and always returns all items from 0.
      variables: () => ({
        variables: Array.from({ length }, (_, i) => ({
          name: String(i),
          value: String(i),
          type: 'number',
          variablesReference: 0,
        })),
      }),
    });
    const arr: Variable = {
      name: 'items',
      value: 'Array(120)',
      type: 'Array',
      variablesReference: 55,
      collectionKind: 'array',
    };
    const { result } = renderHook(() =>
      useVariableModal({
        kernel,
        capabilities: basicCaps,
        initialVariable: arr,
        rootPath: ['items'],
      }),
    );

    await waitFor(() => expect(result.current.items).toHaveLength(100));
    expect(result.current.items[0]?.name).toBe('0');
    expect(result.current.page).toMatchObject({ start: 0, count: 100, total: 120, hasMore: true });

    // Page 2 slices indices 100..119.
    act(() => result.current.goToPage(100));
    await waitFor(() => expect(result.current.page?.start).toBe(100));
    expect(result.current.items).toHaveLength(20);
    expect(result.current.items[0]?.name).toBe('100');

    // Collection shrinks to 80 (<= pageSize 100); requesting start 100 stays client-sliced and clamps to 0..79.
    length = 80;
    act(() => result.current.goToPage(100));
    await waitFor(() => expect(result.current.page?.total).toBe(80));
    expect(result.current.page).toMatchObject({ start: 0, count: 80, total: 80, hasMore: false });
    expect(result.current.items).toHaveLength(80);
    expect(result.current.items[0]?.name).toBe('0');
  });

  it('handles primitive ancestor replacement, stale tableResource reset, loading cleanup, and table-view preservation on refresh', async () => {
    // 1. Nested rootPath ['bag', 'inner'] when `bag` becomes primitive 42 must report not-defined, not overwrite with `bag`.
    const nestedKernel = debugKernel({
      inspectVariables: () => ({
        variables: [{ name: 'bag', value: '42', type: 'int', variablesReference: 0 }],
      }),
      variables: () => ({ variables: [], total: 0 }),
    });
    const innerVar: Variable = {
      name: 'inner',
      value: 'dict(1)',
      type: 'dict',
      variablesReference: 9,
    };
    const nested = renderHook(() =>
      useVariableModal({
        kernel: nestedKernel,
        capabilities: basicCaps,
        initialVariable: innerVar,
        rootPath: ['bag', 'inner'],
      }),
    );
    await waitFor(() => expect(nested.result.current.loading).toBe(false));
    await act(() => nested.result.current.refresh());
    expect(nested.result.current.notice).toBe('inner is no longer defined in this kernel.');
    expect(nested.result.current.active.name).toBe('inner');
    expect(nested.result.current.loading).toBe(false);
    nested.unmount();

    // 2. DataFrame reassigned to Array clears stale tableResource; variablesReference:0 table stays in Table view.
    let mode: 'df' | 'array' | 'empty-table' = 'df';
    const tableKernel = debugKernel({
      inspectVariables: () => ({
        variables:
          mode === 'array'
            ? [
                {
                  name: 'df',
                  value: 'Array(2)',
                  type: 'Array',
                  variablesReference: 77,
                  indexedVariables: 2,
                  collectionKind: 'array',
                  evaluateName: 'df',
                },
              ]
            : [
                {
                  name: 'df',
                  value: 'Table(1×1)',
                  type: 'Table',
                  variablesReference: 0,
                  collectionKind: 'table',
                  evaluateName: 'df',
                },
              ],
      }),
      variables: () => ({
        variables: [
          { name: '0', value: '10', type: 'number', variablesReference: 0 },
          { name: '1', value: '20', type: 'number', variablesReference: 0 },
        ],
        total: 2,
      }),
      richInspectVariables: () =>
        mode === 'empty-table'
          ? { data: { 'text/plain': 'plain fallback' } }
          : {
              data: {
                [DATA_RESOURCE_MIME]: { schema: { fields: [{ name: 'a' }] }, data: [{ a: 1 }] },
                'text/plain': 'a=1',
              },
            },
    });
    const dfVar: Variable = {
      name: 'df',
      value: 'Table(1×1)',
      type: 'Table',
      variablesReference: 0,
      collectionKind: 'table',
      evaluateName: 'df',
    };
    const tbl = renderHook(() =>
      useVariableModal({
        kernel: tableKernel,
        capabilities: basicCaps,
        initialVariable: dfVar,
        rootPath: ['df'],
      }),
    );
    await waitFor(() => expect(tbl.result.current.richContent.tableResource).toBeDefined());
    expect(tbl.result.current.view).toBe('table');

    // Refreshing a variablesReference:0 table keeps Table view.
    await act(() => tbl.result.current.refresh());
    await waitFor(() => expect(tbl.result.current.richStatus).toBe('ready'));
    expect(tbl.result.current.view).toBe('table');
    expect(tbl.result.current.richContent.tableResource).toBeDefined();

    // If richInspectVariables returns no DataResource for a variablesReference:0 table, falls back from disabled Table tab to Raw.
    mode = 'empty-table';
    await act(() => tbl.result.current.refresh());
    await waitFor(() => expect(tbl.result.current.view).toBe('raw'));
    expect(tbl.result.current.availability.table).toBe(false);
    expect(tbl.result.current.richContent.text).toBe('plain fallback');

    // Reassigning a DataFrame to an Array clears stale tableResource and loads array items in Table view.
    mode = 'df';
    await act(() => tbl.result.current.refresh());
    await waitFor(() => expect(tbl.result.current.richContent.tableResource).toBeDefined());
    act(() => tbl.result.current.setView('table'));

    mode = 'array';
    await act(() => tbl.result.current.refresh());
    await waitFor(() => expect(tbl.result.current.items).toHaveLength(2));
    expect(tbl.result.current.richContent.tableResource).toBeUndefined();
    tbl.unmount();

    // 3. navigateTo a primitive clears in-flight loading state immediately.
    const stuckPage = deferred<Record<string, unknown>>();
    const navKernel = debugKernel({
      variables: () => stuckPage.promise,
    });
    const navRoot: Variable = {
      name: 'root',
      value: 'Object',
      type: 'Object',
      variablesReference: 1,
    };
    const navHook = renderHook(() =>
      useVariableModal({
        kernel: navKernel,
        capabilities: basicCaps,
        initialVariable: navRoot,
        rootPath: ['root'],
      }),
    );
    expect(navHook.result.current.loading).toBe(true);
    act(() =>
      navHook.result.current.drillInto({
        name: 'leaf',
        value: '7',
        type: 'number',
        variablesReference: 0,
      }),
    );
    expect(navHook.result.current.loading).toBe(false);
    expect(navHook.result.current.view).toBe('raw');
    navHook.unmount();
  });

  it('opens pandas DataFrames without collectionKind or evaluateName in Table view, syncs viewRef on same-turn refresh, reports transient errors, and walks multi-page/ancestor trails', async () => {
    // 1. Pandas DataFrame (`type: 'DataFrame'`, no `collectionKind`, no `evaluateName`) opens in Table and queries richInspectVariables with `df`.
    const dfKernel = debugKernel({
      variables: () => ({ variables: [], total: 0 }),
      richInspectVariables: () => ({
        data: {
          [DATA_RESOURCE_MIME]: { schema: { fields: [{ name: 'col' }] }, data: [{ col: 1 }] },
          'text/plain': 'col\n0  1',
        },
      }),
    });
    const pandasDf: Variable = {
      name: 'df',
      value: 'DataFrame (1×1)',
      type: 'DataFrame',
      variablesReference: 12,
    };
    const dfHook = renderHook(() =>
      useVariableModal({
        kernel: dfKernel,
        capabilities: basicCaps,
        initialVariable: pandasDf,
        rootPath: ['df'],
      }),
    );
    expect(dfHook.result.current.view).toBe('table');
    await waitFor(() => expect(dfHook.result.current.richContent.tableResource).toBeDefined());
    expect(dfKernel.requestDebug).toHaveBeenCalledWith(
      expect.objectContaining({
        command: 'richInspectVariables',
        arguments: { variableName: 'df' },
      }),
    );
    dfHook.unmount();

    // 2. Same-turn setView('raw') + refresh() sees updated viewRef directly (before post-commit effects), updates ancestor breadcrumbs, and distinguishes transient errors from missing variables.
    let evalGen = 0;
    let transientFail = false;
    let richCalls = 0;
    const syncKernel = debugKernel({
      evaluate: (args: Record<string, unknown>) => {
        if (transientFail) throw new Error('Kernel timeout');
        evalGen++;
        if (args.expression === 'root') {
          return {
            result: 'Object',
            type: 'Object',
            variablesReference: 100 + evalGen,
            collectionKind: 'object',
          };
        }
        return {
          result: 'Object',
          type: 'Object',
          variablesReference: 200 + evalGen,
          collectionKind: 'object',
        };
      },
      variables: () => ({
        variables: [
          {
            name: 'child',
            value: 'Object',
            type: 'Object',
            variablesReference: 200,
            collectionKind: 'object',
            evaluateName: 'root.child',
          },
        ],
        total: 1,
      }),
      richInspectVariables: () => {
        richCalls++;
        return { data: { 'text/plain': 'FRESH RAW' } };
      },
    });
    const syncRoot: Variable = {
      name: 'root',
      value: 'Object',
      type: 'Object',
      variablesReference: 10,
      collectionKind: 'object',
      evaluateName: 'root',
    };
    const syncHook = renderHook(() =>
      useVariableModal({
        kernel: syncKernel,
        capabilities: fullCaps,
        initialVariable: syncRoot,
        rootPath: ['root'],
      }),
    );
    await waitFor(() => expect(syncHook.result.current.items[0]?.name).toBe('child'));
    act(() => syncHook.result.current.drillInto(syncHook.result.current.items[0]!));
    await waitFor(() => expect(syncHook.result.current.trail).toHaveLength(2));

    const prevParentRef = syncHook.result.current.trail[0]!.variablesReference;
    // Call setView('raw') and refresh() in the exact same turn before React commits:
    // assert richInspectVariables fired DURING refresh() before act() flushes post-commit lazy effects.
    const richBefore = richCalls;
    await act(async () => {
      syncHook.result.current.setView('raw');
      await syncHook.result.current.refresh();
      expect(richCalls).toBe(richBefore + 1);
    });
    expect(syncHook.result.current.richContent.text).toBe('FRESH RAW');
    // Ancestor breadcrumb ref was also refreshed.
    expect(syncHook.result.current.trail[0]!.variablesReference).not.toBe(prevParentRef);

    // Same-turn consecutive drillInto + drillInto relies on synchronous trailRef/activeRef updates.
    const grandChild: Variable = {
      name: 'grand',
      value: 'Object',
      type: 'Object',
      variablesReference: 201,
      collectionKind: 'object',
      evaluateName: 'root.child.grand',
    };
    const greatGrandChild: Variable = {
      name: 'leafObj',
      value: 'Object',
      type: 'Object',
      variablesReference: 202,
      collectionKind: 'object',
      evaluateName: 'root.child.grand.leafObj',
    };
    act(() => {
      syncHook.result.current.drillInto(grandChild);
      syncHook.result.current.drillInto(greatGrandChild);
    });
    expect(syncHook.result.current.trail.map(v => v.name)).toEqual([
      'root',
      'child',
      'grand',
      'leafObj',
    ]);

    // Transient transport error surfaces error banner (not "no longer defined" notice).
    transientFail = true;
    await act(() => syncHook.result.current.refresh());
    expect(syncHook.result.current.error).toContain('Kernel timeout');
    expect(syncHook.result.current.notice).toBeNull();
    syncHook.unmount();

    // 3. Non-pureEvaluate path walk finds drilled entry #150 on page 2 during refresh.
    const pagedWalkKernel = debugKernel({
      inspectVariables: () => ({
        variables: [{ name: 'big', value: 'list(160)', type: 'list', variablesReference: 90 }],
      }),
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 90) {
          const start = Number(args.start ?? 0);
          const count = Number(args.count ?? 100);
          return {
            variables: Array.from(
              { length: Math.min(count, Math.max(0, 160 - start)) },
              (_, i) => ({
                name: String(start + i),
                value: `v${start + i}`,
                type: 'str',
                variablesReference: start + i === 150 ? 91 : 0,
              }),
            ),
            total: 160,
          };
        }
        return {
          variables: [{ name: 'found', value: 'true', type: 'bool', variablesReference: 0 }],
          total: 1,
        };
      },
    });
    const bigVar: Variable = {
      name: 'big',
      value: 'list(160)',
      type: 'list',
      variablesReference: 90,
    };
    const pagedWalk = renderHook(() =>
      useVariableModal({
        kernel: pagedWalkKernel,
        capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
        initialVariable: bigVar,
        rootPath: ['big'],
      }),
    );
    await waitFor(() => expect(pagedWalk.result.current.items).toHaveLength(100));
    act(() => pagedWalk.result.current.goToPage(100));
    await waitFor(() => expect(pagedWalk.result.current.items[50]?.name).toBe('150'));
    act(() => pagedWalk.result.current.drillInto(pagedWalk.result.current.items[50]!));
    await waitFor(() => expect(pagedWalk.result.current.items[0]?.name).toBe('found'));

    await act(() => pagedWalk.result.current.refresh());
    await waitFor(() => expect(pagedWalk.result.current.items[0]?.name).toBe('found'));
    expect(pagedWalk.result.current.notice).toBeNull();
    pagedWalk.unmount();

    // 4. Calling refresh() while an initial loadPage is still in-flight (loading === true) clears loading across catch, not-found, and primitive exits.
    for (const mode of ['catch', 'missing', 'primitive'] as const) {
      const slowKernel = {
        info: Promise.resolve({ debugger: true }),
        requestDebug: vi.fn((req: { command: string }) => {
          if (req.command === 'variables') {
            // Never resolves, keeping loading === true until refresh() cancels it.
            return { done: new Promise(() => {}) };
          }
          if (req.command === 'inspectVariables') {
            if (mode === 'catch') {
              return { done: Promise.reject(new Error('transport dropped')) };
            }
            if (mode === 'missing') {
              return {
                done: Promise.resolve({ content: { success: true, body: { variables: [] } } }),
              };
            }
            return {
              done: Promise.resolve({
                content: {
                  success: true,
                  body: {
                    variables: [
                      {
                        name: 'item',
                        value: '42',
                        type: 'number',
                        variablesReference: 0,
                        collectionKind: 'primitive',
                      },
                    ],
                  },
                },
              }),
            };
          }
          return { done: Promise.resolve({ content: { success: false, message: 'unsupported' } }) };
        }),
      } as unknown as Parameters<typeof useVariableModal>[0]['kernel'];
      const itemVar: Variable = {
        name: 'item',
        value: 'Array(10)',
        type: 'Array',
        variablesReference: 55,
        collectionKind: 'array',
      };
      const slowHook = renderHook(() =>
        useVariableModal({
          kernel: slowKernel,
          capabilities: basicCaps,
          initialVariable: itemVar,
          rootPath: ['item'],
        }),
      );
      expect(slowHook.result.current.loading).toBe(true);
      await act(() => slowHook.result.current.refresh());
      expect(slowHook.result.current.loading).toBe(false);
      if (mode === 'catch') expect(slowHook.result.current.error).toContain('transport dropped');
      if (mode === 'missing') expect(slowHook.result.current.notice).toContain('no longer defined');
      if (mode === 'primitive') expect(slowHook.result.current.view).toBe('raw');
      slowHook.unmount();
    }

    // 5. loadRich early `!inspectName` exit falls back from disabled Table tab to Raw on synthetic variables without evaluateName.
    const noNameKernel = debugKernel({});
    const synthTable: Variable = {
      name: 'eval_table',
      value: 'Table',
      type: 'Table',
      variablesReference: 0,
      collectionKind: 'table',
    };
    const synthHook = renderHook(() =>
      useVariableModal({
        kernel: noNameKernel,
        capabilities: basicCaps,
        initialVariable: synthTable,
        rootPath: ['\u0001eval'],
      }),
    );
    await waitFor(() => expect(synthHook.result.current.view).toBe('raw'));
    expect(noNameKernel.requestDebug).not.toHaveBeenCalledWith(
      expect.objectContaining({ command: 'richInspectVariables' }),
    );
    synthHook.unmount();

    // 6. Opening a pureEvaluate tabular variable with variablesReference > 0 sends richInspectVariables only once and drops stale container metadata on type change.
    let dfRichCalls = 0;
    const pureDfKernel = debugKernel({
      evaluate: () => ({
        result: '{ a: 1 }',
        type: 'Object',
        variablesReference: 300,
        namedVariables: 1,
        collectionKind: 'object',
      }),
      variables: () => ({
        variables: [{ name: 'a', value: '1', type: 'number', variablesReference: 0 }],
        total: 1,
      }),
      richInspectVariables: () => {
        dfRichCalls++;
        return { data: { 'text/plain': '{ a: 1 }' } };
      },
    });
    const staleTabularVar: Variable = {
      name: 'df',
      value: 'Table (10×2)',
      type: 'DataFrame',
      variablesReference: 15,
      indexedVariables: 10,
      collectionKind: 'table',
      evaluateName: 'df',
    };
    const pureDfHook = renderHook(() =>
      useVariableModal({
        kernel: pureDfKernel,
        capabilities: fullCaps,
        initialVariable: staleTabularVar,
        rootPath: ['df'],
      }),
    );
    await waitFor(() => expect(pureDfHook.result.current.active.variablesReference).toBe(300));
    await waitFor(() => expect(pureDfHook.result.current.richStatus).toBe('ready'));
    expect(dfRichCalls).toBe(1);
    expect(pureDfHook.result.current.active.indexedVariables).toBeUndefined();
    expect(pureDfHook.result.current.active.collectionKind).toBe('object');
    pureDfHook.unmount();
  });

  // A 260-item array of objects; each object has one `id` field.
  function rowsKernel() {
    return debugKernel({
      evaluate: (args: Record<string, unknown>) =>
        args.expression === 'rows'
          ? {
              result: 'Array(260)',
              type: 'Array',
              variablesReference: 700,
              indexedVariables: 260,
              collectionKind: 'array',
            }
          : {
              result: 'Object',
              type: 'Object',
              variablesReference: 900,
              namedVariables: 1,
              collectionKind: 'object',
            },
      variables: (args: Record<string, unknown>) => {
        if (Number(args.variablesReference) >= 800) {
          return {
            variables: [{ name: 'id', value: '"x"', type: 'string', variablesReference: 0 }],
            total: 1,
          };
        }
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 100);
        return {
          variables: Array.from({ length: Math.min(count, Math.max(0, 260 - start)) }, (_, i) => ({
            name: String(start + i),
            value: '{…}',
            type: 'Object',
            variablesReference: 800 + start + i,
            namedVariables: 1,
            collectionKind: 'object',
            entryKind: 'index',
            evaluateName: `rows[${start + i}]`,
          })),
          total: 260,
        };
      },
    });
  }

  const rowsVar: Variable = {
    name: 'rows',
    value: 'Array(260)',
    type: 'Array',
    variablesReference: 70,
    indexedVariables: 260,
    collectionKind: 'array',
    evaluateName: 'rows',
  };

  async function openRowsAtPage(start: number, size: number) {
    const kernel = rowsKernel();
    const hook = renderHook(
      ({ variable }: { variable: Variable }) =>
        useVariableModal({
          kernel,
          capabilities: fullCaps,
          initialVariable: variable,
          rootPath: [variable.name],
        }),
      { initialProps: { variable: rowsVar } },
    );
    await waitFor(() => expect(hook.result.current.items).toHaveLength(100));
    act(() => hook.result.current.goToPage(0, size));
    await waitFor(() => expect(hook.result.current.page?.pageSize).toBe(size));
    act(() => hook.result.current.goToPage(start));
    await waitFor(() => expect(hook.result.current.items[0]?.name).toBe(String(start)));
    return hook;
  }

  it('returns to the page, page size, filter, sort, view and scroll a breadcrumb was left at (#1135)', async () => {
    const { result } = await openRowsAtPage(150, 50);
    act(() => result.current.setView('tree'));
    expect(result.current.levelStates).toEqual([]);

    act(() => result.current.drillInto(result.current.items[3]!, 420));
    await waitFor(() => expect(result.current.trail.map(t => t.name)).toEqual(['rows', '153']));
    await waitFor(() => expect(result.current.items[0]?.name).toBe('id'));
    expect(result.current.levelStates).toEqual([
      {
        start: 150,
        pageSize: 50,
        end: 200,
        filter: '',
        sortBy: 'natural',
        sortDir: 'asc',
        view: 'tree',
        viewPicked: true,
        scrollTop: 420,
        anchor: '153',
        branchesOpen: false,
      },
    ]);
    expect(result.current.pendingScroll).toBeNull();

    // A different page size at the child level doesn't leak back to the parent.
    act(() => result.current.goToPage(0, 250));
    await waitFor(() => expect(result.current.pageSize).toBe(250));

    act(() => result.current.jumpToBreadcrumb(0));
    await waitFor(() => expect(result.current.trail.map(t => t.name)).toEqual(['rows']));
    await waitFor(() => expect(result.current.items[0]?.name).toBe('150'));
    expect(result.current.page?.start).toBe(150);
    expect(result.current.pageSize).toBe(50);
    expect(result.current.page?.pageSize).toBe(50);
    expect(result.current.view).toBe('tree');
    expect(result.current.levelStates).toEqual([]);
    expect(result.current.pendingScroll).toEqual({ top: 420, anchor: null });
    act(() => result.current.consumePendingScroll());
    expect(result.current.pendingScroll).toBeNull();

    // Filter and sort come back too.
    act(() => result.current.setSort('key', 'desc'));
    act(() => result.current.setFilter('1'));
    await waitFor(() => expect(result.current.loading).toBe(false));
    act(() => result.current.drillInto(result.current.items[0]!));
    await waitFor(() => expect(result.current.trail).toHaveLength(2));
    expect(result.current.filter).toBe('');
    expect(result.current.sortBy).toBe('natural');
    act(() => result.current.jumpToBreadcrumb(0));
    await waitFor(() => expect(result.current.trail).toHaveLength(1));
    expect(result.current.filter).toBe('1');
    expect(result.current.sortBy).toBe('key');
    expect(result.current.sortDir).toBe('desc');
    // No scroll to restore when the list was at the top.
    expect(result.current.pendingScroll).toBeNull();
  });

  it('anchors on the drilled row instead of the offset when Tree branches were open (#1135)', async () => {
    const { result } = await openRowsAtPage(100, 100);
    act(() => result.current.setView('tree'));
    await act(() => result.current.toggleTreeNode(result.current.items[2]!));
    await waitFor(() => expect(result.current.items[2]?.children).toHaveLength(1));
    const nested = result.current.items[5]!;
    act(() => result.current.drillInto(nested, 900));
    await waitFor(() => expect(result.current.trail).toHaveLength(2));
    expect(result.current.levelStates[0]).toMatchObject({ anchor: '105', branchesOpen: true });
    act(() => result.current.jumpToBreadcrumb(0));
    await waitFor(() => expect(result.current.trail).toHaveLength(1));
    expect(result.current.pendingScroll).toEqual({ top: 0, anchor: '105' });

    // Switching to Table keeps the open branch, but Table shows no nested rows, so the
    // saved offset is exact there and is used instead of the anchor.
    act(() => result.current.setView('table'));
    await waitFor(() => expect(result.current.loading).toBe(false));
    await act(() => result.current.toggleTreeNode(result.current.items[2]!));
    act(() => result.current.setView('table'));
    act(() => result.current.drillInto(result.current.items[5]!, 640));
    await waitFor(() => expect(result.current.trail).toHaveLength(2));
    expect(result.current.levelStates[0]).toMatchObject({ view: 'table', branchesOpen: false });
    act(() => result.current.jumpToBreadcrumb(0));
    expect(result.current.pendingScroll).toEqual({ top: 640, anchor: null });
  });

  it('drops a pending scroll when the person pages, filters, sorts, refreshes or opens another variable (#1135)', async () => {
    const hook = await openRowsAtPage(100, 100);
    const { result } = hook;
    const leaveAndComeBack = async () => {
      act(() => result.current.drillInto(result.current.items[0]!, 300));
      await waitFor(() => expect(result.current.trail).toHaveLength(2));
      act(() => result.current.jumpToBreadcrumb(0));
      expect(result.current.pendingScroll).toEqual({ top: 300, anchor: null });
    };

    await leaveAndComeBack();
    act(() => result.current.goToPage(200));
    expect(result.current.pendingScroll).toBeNull();
    await waitFor(() => expect(result.current.loading).toBe(false));

    await leaveAndComeBack();
    act(() => result.current.setFilter('2'));
    expect(result.current.pendingScroll).toBeNull();
    await waitFor(() => expect(result.current.loading).toBe(false));

    await leaveAndComeBack();
    act(() => result.current.setSort('key', 'desc'));
    expect(result.current.pendingScroll).toBeNull();
    await waitFor(() => expect(result.current.loading).toBe(false));

    await leaveAndComeBack();
    await act(() => result.current.refresh());
    expect(result.current.pendingScroll).toBeNull();
    await waitFor(() => expect(result.current.loading).toBe(false));

    // Opening another variable drops a pending scroll...
    await leaveAndComeBack();
    hook.rerender({ variable: { ...rowsVar } });
    expect(result.current.pendingScroll).toBeNull();
    await waitFor(() => expect(result.current.loading).toBe(false));
    // ...and the saved levels.
    act(() => result.current.drillInto(result.current.items[0]!, 300));
    await waitFor(() => expect(result.current.trail).toHaveLength(2));
    expect(result.current.levelStates).toHaveLength(1);
    hook.rerender({ variable: { ...rowsVar } });
    expect(result.current.levelStates).toEqual([]);
    expect(result.current.trail).toHaveLength(1);
  });
});

describe('useVariableModal opens a rich DataResource table in Table (#1252)', () => {
  const tableBundle = {
    data: {
      [DATA_RESOURCE_MIME]: { schema: { fields: [{ name: 'a' }] }, data: [{ a: 1 }] },
      'text/plain': 'a=1',
    },
  };
  const tableVar: Variable = {
    name: 't',
    value: 'Object',
    type: 'Object',
    variablesReference: 0,
    evaluateName: 't',
  };
  const open = (kernel: ReturnType<typeof debugKernel>, initialVariable: Variable = tableVar) =>
    renderHook(() =>
      useVariableModal({ kernel, capabilities: basicCaps, initialVariable, rootPath: ['t'] }),
    );

  it('switches a non-expandable value to Table once its bundle has a table', async () => {
    const rich = deferred<Record<string, unknown>>();
    const { result } = open(debugKernel({ richInspectVariables: () => rich.promise }));
    expect(result.current.view).toBe('raw');
    await act(async () => rich.resolve(tableBundle));
    await waitFor(() => expect(result.current.view).toBe('table'));
    expect(result.current.richContent.tableResource).toBeDefined();
  });

  it('stays in Raw when the bundle has no table', async () => {
    const { result } = open(
      debugKernel({
        richInspectVariables: () => ({
          data: { 'text/html': '<b>x</b>', 'text/plain': 'x', 'image/png': 'AAAA' },
        }),
      }),
    );
    await waitFor(() => expect(result.current.richStatus).toBe('ready'));
    expect(result.current.view).toBe('raw');
  });

  it('does not override a view the person picked before the bundle arrived', async () => {
    const rich = deferred<Record<string, unknown>>();
    const { result } = open(debugKernel({ richInspectVariables: () => rich.promise }));
    act(() => result.current.setView('raw'));
    await act(async () => rich.resolve(tableBundle));
    await waitFor(() => expect(result.current.richStatus).toBe('ready'));
    expect(result.current.richContent.tableResource).toBeDefined();
    expect(result.current.view).toBe('raw');
  });

  it('drops a stale bundle after the person opens another variable', async () => {
    const rich = deferred<Record<string, unknown>>();
    const other: Variable = { name: 'n', value: '7', type: 'number', variablesReference: 0 };
    const kernel = debugKernel({
      richInspectVariables: (args: Record<string, unknown>) =>
        JSON.stringify(args).includes('"t"') ? rich.promise : { data: { 'text/plain': '7' } },
    });
    const hook = renderHook(
      ({ variable }: { variable: Variable }) =>
        useVariableModal({
          kernel,
          capabilities: basicCaps,
          initialVariable: variable,
          rootPath: [variable.name],
        }),
      { initialProps: { variable: tableVar } },
    );
    hook.rerender({ variable: other });
    await waitFor(() => expect(hook.result.current.richStatus).toBe('ready'));
    await act(async () => rich.resolve(tableBundle));
    expect(hook.result.current.active.name).toBe('n');
    expect(hook.result.current.view).toBe('raw');
    expect(hook.result.current.richContent.tableResource).toBeUndefined();
  });

  it('resets the pick when the person drills into a table-valued child', async () => {
    const child: Variable = { ...tableVar, name: 'child', evaluateName: 'root.child' };
    const root: Variable = {
      ...tableVar,
      name: 'root',
      variablesReference: 1,
      evaluateName: 'root',
    };
    const kernel = debugKernel({
      variables: () => ({ variables: [child], total: 1 }),
      richInspectVariables: () => tableBundle,
    });
    const { result } = open(kernel, root);
    await waitFor(() => expect(result.current.items).toHaveLength(1));
    act(() => result.current.setView('tree'));
    expect(result.current.view).toBe('tree');
    act(() => result.current.drillInto(child));
    await waitFor(() => expect(result.current.trail).toHaveLength(2));
    await waitFor(() => expect(result.current.view).toBe('table'));
  });

  it('resets the pick when the opened variable changes', async () => {
    const other: Variable = { ...tableVar, name: 'u', evaluateName: 'u' };
    const kernel = debugKernel({ richInspectVariables: () => tableBundle });
    const hook = renderHook(
      ({ variable }: { variable: Variable }) =>
        useVariableModal({
          kernel,
          capabilities: basicCaps,
          initialVariable: variable,
          rootPath: [variable.name],
        }),
      { initialProps: { variable: { ...tableVar, name: 'plain', value: '1', type: 'number' } } },
    );
    act(() => hook.result.current.setView('raw'));
    hook.rerender({ variable: other });
    await waitFor(() => expect(hook.result.current.active.name).toBe('u'));
    await waitFor(() => expect(hook.result.current.view).toBe('table'));
  });

  describe('breadcrumb restore after a refresh made the ancestor a table value', () => {
    const leaf: Variable = {
      name: 'leaf',
      value: '7',
      type: 'number',
      variablesReference: 0,
      evaluateName: 'root.leaf',
    };
    const root: Variable = {
      ...tableVar,
      name: 'root',
      variablesReference: 1,
      evaluateName: 'root',
    };
    async function restoreRoot(pickFirst: 'tree' | 'raw' | null) {
      const kernel = debugKernel({
        variables: () => ({ variables: [leaf], total: 1 }),
        evaluate: (args: Record<string, unknown>) =>
          args.expression === 'root'
            ? { result: 'Object', type: 'Object', variablesReference: 0 }
            : { result: '7', type: 'number', variablesReference: 0 },
        richInspectVariables: (args: Record<string, unknown>) =>
          JSON.stringify(args).includes('leaf') ? { data: { 'text/plain': '7' } } : tableBundle,
      });
      const hook = renderHook(() =>
        useVariableModal({
          kernel,
          capabilities: fullCaps,
          initialVariable: root,
          rootPath: ['root'],
        }),
      );
      await waitFor(() => expect(hook.result.current.trail).toHaveLength(1));
      await waitFor(() => expect(hook.result.current.loading).toBe(false));
      if (pickFirst) act(() => hook.result.current.setView(pickFirst));
      act(() => hook.result.current.drillInto(leaf));
      await waitFor(() => expect(hook.result.current.trail).toHaveLength(2));
      await act(() => hook.result.current.refresh());
      await waitFor(() => expect(hook.result.current.richStatus).toBe('ready'));
      expect(hook.result.current.trail[0]?.variablesReference).toBe(0);
      act(() => hook.result.current.jumpToBreadcrumb(0));
      await waitFor(() => expect(hook.result.current.trail).toHaveLength(1));
      await waitFor(() => expect(hook.result.current.richStatus).toBe('ready'));
      return hook;
    }

    it('keeps a view the person picked', async () => {
      const hook = await restoreRoot('raw');
      expect(hook.result.current.richContent.tableResource).toBeDefined();
      expect(hook.result.current.view).toBe('raw');
    });

    it('moves a view the app chose to Table', async () => {
      const hook = await restoreRoot(null);
      expect(hook.result.current.richContent.tableResource).toBeDefined();
      expect(hook.result.current.view).toBe('table');
    });

    it('moves a picked Tree that the value no longer has to Table', async () => {
      const hook = await restoreRoot('tree');
      expect(hook.result.current.richContent.tableResource).toBeDefined();
      expect(hook.result.current.view).toBe('table');
    });
  });

  it('moves a picked Tree to Table when a refresh makes the value a table', async () => {
    let expandable = true;
    const root: Variable = { ...tableVar, variablesReference: 1 };
    const { result } = open(
      debugKernel({
        variables: () => ({
          variables: [{ name: 'a', value: '1', type: 'number', variablesReference: 0 }],
          total: 1,
        }),
        inspectVariables: () => ({
          variables: [
            { name: 't', value: 'Object', type: 'Object', variablesReference: expandable ? 1 : 0 },
          ],
        }),
        richInspectVariables: () => tableBundle,
      }),
      root,
    );
    await waitFor(() => expect(result.current.items).toHaveLength(1));
    act(() => result.current.setView('tree'));
    expect(result.current.view).toBe('tree');

    expandable = false;
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.richStatus).toBe('ready'));
    expect(result.current.active.variablesReference).toBe(0);
    expect(result.current.view).toBe('table');
  });

  it('leaves Raw alone when a table arrives for a value that is expandable again', async () => {
    let state: 'table' | 'plain' | 'expandable' = 'table';
    const { result } = open(
      debugKernel({
        variables: () => ({
          variables: [{ name: 'a', value: '1', type: 'number', variablesReference: 0 }],
          total: 1,
        }),
        inspectVariables: () => ({
          variables: [
            {
              name: 't',
              value: 'Object',
              type: 'Object',
              variablesReference: state === 'expandable' ? 5 : 0,
            },
          ],
        }),
        richInspectVariables: () =>
          state === 'plain' ? { data: { 'text/plain': 'plain' } } : tableBundle,
      }),
    );
    await waitFor(() => expect(result.current.view).toBe('table'));

    state = 'plain';
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.view).toBe('raw'));

    state = 'expandable';
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.richStatus).toBe('ready'));
    expect(result.current.active.variablesReference).toBe(5);
    expect(result.current.richContent.tableResource).toBeDefined();
    expect(result.current.view).toBe('raw');
  });

  it('stays in Table across a refresh, then falls back to Raw when the bundle has no table', async () => {
    let withTable = true;
    const { result } = open(
      debugKernel({
        inspectVariables: () => ({
          variables: [{ name: 't', value: 'Object', type: 'Object', variablesReference: 0 }],
        }),
        richInspectVariables: () => (withTable ? tableBundle : { data: { 'text/plain': 'plain' } }),
      }),
    );
    await waitFor(() => expect(result.current.view).toBe('table'));

    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.richStatus).toBe('ready'));
    expect(result.current.view).toBe('table');
    expect(result.current.richContent.tableResource).toBeDefined();

    withTable = false;
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.view).toBe('raw'));
    expect(result.current.richContent.text).toBe('plain');

    // A refresh is not a pick: Raw returns to Table when the table comes back.
    withTable = true;
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.view).toBe('table'));
  });

  it('forgets a Table pick when a refresh drops the table, so a returning table shows Table', async () => {
    let withTable = true;
    const { result } = open(
      debugKernel({
        inspectVariables: () => ({
          variables: [{ name: 't', value: 'Object', type: 'Object', variablesReference: 0 }],
        }),
        richInspectVariables: () => (withTable ? tableBundle : { data: { 'text/plain': 'plain' } }),
      }),
    );
    await waitFor(() => expect(result.current.view).toBe('table'));
    act(() => result.current.setView('table'));

    withTable = false;
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.view).toBe('raw'));

    withTable = true;
    await act(() => result.current.refresh());
    await waitFor(() => expect(result.current.view).toBe('table'));
  });
});
