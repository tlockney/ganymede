import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { debugKernel } from '../test/debug-kernel';
import { EVAL_PATH_ROOT, resetHideFunctionsForTests, type DebugKernel } from './variables';
import {
  EXPAND_ALL_BUDGET,
  EXPAND_ALL_DEPTH,
  findVariableNode,
  nodeAt,
  pinSucceeded,
  useVariables,
  type PinResult,
  type VariableNode,
} from './useVariables';

afterEach(() => {
  resetHideFunctionsForTests();
});

const kernelWith = (name: string) =>
  debugKernel({
    inspectVariables: { variables: [{ name, value: '1', type: 'number', variablesReference: 0 }] },
  });

describe('useVariables', () => {
  it('doesn’t show the old kernel’s rows when shown again after a kernel change', async () => {
    const first = kernelWith('a');
    const { result, rerender } = renderHook(
      ({ kernel, active }) => useVariables(kernel, 'idle', active),
      { initialProps: { kernel: first, active: true } },
    );
    await waitFor(() =>
      expect(result.current.state).toMatchObject({ kind: 'ready', variables: [{ name: 'a' }] }),
    );
    // Hidden, then another notebook's kernel.
    rerender({ kernel: first, active: false });
    const second = kernelWith('b');
    rerender({ kernel: second, active: false });
    expect(second.requestDebug).not.toHaveBeenCalled();
    act(() => rerender({ kernel: second, active: true }));
    expect(result.current.state).toEqual({ kind: 'loading' });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({ kind: 'ready', variables: [{ name: 'b' }] }),
    );
  });

  it('pages through a large collection and clamps when it shrinks after a run', async () => {
    let total = 120;
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true },
      inspectVariables: () => ({
        variables: [
          {
            name: 'flights',
            value: `Map(${total})`,
            type: 'Map',
            variablesReference: 10,
            indexedVariables: total,
            collectionKind: 'map',
          },
        ],
      }),
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        const end = Math.min(total, start + count);
        return {
          variables: Array.from({ length: Math.max(0, end - start) }, (_, i) => ({
            name: `"K${start + i}"`,
            value: String(start + i),
            type: 'number',
            variablesReference: 0,
            entryKind: 'map-entry',
          })),
          total,
        };
      },
    });

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });

    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const root = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    await act(async () => {
      await result.current.toggle(root());
    });
    expect(root().children).toHaveLength(50);
    expect(root().children?.[0]?.name).toBe('"K0"');
    expect(root().page).toEqual({ start: 0, count: 50, total: 120, pageSize: 50 });

    // Page 3 (start = 100): 20 remaining entries.
    await act(async () => {
      await result.current.setPage(root(), 100);
    });
    expect(root().children).toHaveLength(20);
    expect(root().children?.[0]?.name).toBe('"K100"');
    expect(root().page).toEqual({ start: 100, count: 20, total: 120, pageSize: 50 });

    // Shrink the collection to 30 entries and trigger a cell run: offset clamps back to 0.
    total = 30;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(root().children).toHaveLength(30));
    expect(root().children?.[0]?.name).toBe('"K0"');
    expect(root().page).toEqual({ start: 0, count: 30, total: 30, pageSize: 50 });
  });

  it('falls back to client-side slicing when an older kernel ignores count', async () => {
    const all = Array.from({ length: 80 }, (_, i) => ({
      name: String(i),
      value: String(i * 2),
      type: 'number',
      variablesReference: 0,
    }));
    const kernel = debugKernel({
      inspectVariables: {
        variables: [{ name: 'nums', value: '[…]', type: 'list', variablesReference: 7 }],
      },
      // Ignores start/count and returns all 80 entries every time (like older ipykernel).
      variables: { variables: all },
    });

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const nums = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    await act(async () => {
      await result.current.toggle(nums());
    });
    expect(nums().children).toHaveLength(50);
    expect(nums().children?.[0]?.name).toBe('0');
    expect(nums().page).toEqual({ start: 0, count: 50, total: 80, pageSize: 50 });

    await act(async () => {
      await result.current.setPage(nums(), 50);
    });
    expect(nums().children).toHaveLength(30);
    expect(nums().children?.[0]?.name).toBe('50');
    expect(nums().page).toEqual({ start: 50, count: 30, total: 80, pageSize: 50 });
  });

  it('drops out-of-order page replies for the same container', async () => {
    let resolveFirst!: (v: unknown) => void;
    let resolveSecond!: (v: unknown) => void;
    let calls = 0;

    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: { success: true, body: { supportsVariablePaging: true } },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    {
                      name: 'big',
                      value: 'Array(200)',
                      type: 'Array',
                      variablesReference: 9,
                      indexedVariables: 200,
                    },
                  ],
                },
              },
            }),
          };
        }
        calls++;
        if (calls === 1) {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [{ name: '0', value: '"p0"', type: 'string', variablesReference: 0 }],
                  total: 200,
                },
              },
            }),
          };
        }
        return {
          done: new Promise(resolve => {
            if (calls === 2) resolveFirst = resolve;
            else resolveSecond = resolve;
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const big = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    await act(async () => {
      await result.current.toggle(big());
    });

    let p1!: Promise<void>;
    let p2!: Promise<void>;
    act(() => {
      p1 = result.current.setPage(big(), 50);
      p2 = result.current.setPage(big(), 100);
    });

    // Second request resolves first, then stale first request resolves later.
    resolveSecond({
      content: {
        success: true,
        body: {
          variables: [{ name: '100', value: '"p2"', type: 'string', variablesReference: 0 }],
          total: 200,
        },
      },
    });
    await act(async () => {
      await p2;
    });
    expect(big().children?.[0]?.name).toBe('100');

    resolveFirst({
      content: {
        success: true,
        body: {
          variables: [{ name: '50', value: '"p1"', type: 'string', variablesReference: 0 }],
          total: 200,
        },
      },
    });
    await act(async () => {
      await p1;
    });
    // Must stay on page 2 (start 100), not revert to stale page 1 (start 50).
    expect(big().children?.[0]?.name).toBe('100');
  });

  it('supports Focus drill-in and returns to Globals if the focused variable vanishes', async () => {
    let present = true;
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: present
          ? [{ name: 'nested', value: '{…}', type: 'object', variablesReference: 5 }]
          : [{ name: 'other', value: '1', type: 'number', variablesReference: 0 }],
      }),
      variables: {
        variables: [{ name: 'inner', value: '"ok"', type: 'string', variablesReference: 0 }],
      },
    });

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const first =
      result.current.state.kind === 'ready' ? result.current.state.variables[0]! : undefined;

    await act(async () => {
      await result.current.focus(['nested'], first);
    });
    expect(result.current.state).toMatchObject({
      kind: 'ready',
      focusPath: ['nested'],
    });

    // After a run where `nested` still exists, focus stays on `nested`.
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: ['nested'] }),
    );

    // After a run where `nested` vanishes, focus resets to Globals ([]).
    present = false;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({
        kind: 'ready',
        focusPath: [],
        variables: [{ name: 'other' }],
      }),
    );
  });

  it('clamps non-paging kernels cleanly when a collection shrinks from page 2 to <= pageSize or 0', async () => {
    let count = 80;
    const kernel = debugKernel({
      inspectVariables: () => ({
        variables: [{ name: 'nums', value: '[…]', type: 'list', variablesReference: 7 }],
      }),
      // Older/non-paging kernel: ignores start/count and returns all current items from 0.
      variables: () => ({
        variables: Array.from({ length: count }, (_, i) => ({
          name: String(i),
          value: String(i),
          type: 'number',
          variablesReference: 0,
        })),
      }),
    });

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const nums = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    await act(async () => {
      await result.current.toggle(nums());
    });
    await act(async () => {
      await result.current.setPage(nums(), 50);
    });
    expect(nums().page).toEqual({ start: 50, count: 30, total: 80, pageSize: 50 });

    // Shrink from 80 -> 30: must clamp back to 0..29 (NOT fabricate 51-80 of 80).
    count = 30;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() =>
      expect(nums().page).toEqual({ start: 0, count: 30, total: 30, pageSize: 50 }),
    );
    expect(nums().children?.[0]?.name).toBe('0');

    // Shrink to 0: resets start to 0.
    count = 0;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() =>
      expect(nums().page).toEqual({ start: 0, count: 0, total: 0, pageSize: 50 }),
    );
  });

  it('resets expanded, focusPath, and page offsets on kernel switch and caches debugInfo per kernel', async () => {
    const makeKernel = (prefix: string) => {
      let inspectCount = 0;
      return debugKernel({
        debugInfo: { supportsVariablePaging: true },
        inspectVariables: () => {
          inspectCount++;
          return {
            variables: [
              {
                name: 'items',
                value: 'Array(100)',
                type: 'Array',
                variablesReference: 4,
                indexedVariables: 100,
              },
            ],
          };
        },
        variables: (args: Record<string, unknown>) => {
          const start = Number(args.start ?? 0);
          return {
            variables: [
              {
                name: `${prefix}${start}`,
                value: String(inspectCount),
                type: 'number',
                variablesReference: 0,
              },
            ],
            total: 100,
          };
        },
      });
    };

    const first = makeKernel('a');
    const second = makeKernel('b');
    const { result, rerender } = renderHook(
      ({ kernel, status }) => useVariables(kernel, status, true),
      { initialProps: { kernel: first, status: 'idle' } },
    );
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const root = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    // Expand, page to start=50, and focus on kernel 1.
    await act(async () => {
      await result.current.toggle(root());
      await result.current.setPage(root(), 50);
      await result.current.focus(['items'], root());
    });
    expect(result.current.expanded(root())).toBe(true);
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: ['items'] });
    expect(root().children?.[0]?.value).toBe('1');

    // Refresh on the same kernel actually runs a second load() and reuses cached debugInfo.
    rerender({ kernel: first, status: 'busy' });
    rerender({ kernel: first, status: 'idle' });
    await waitFor(() => expect(root().children?.[0]?.value).toBe('2'));
    const inspectCalls = first.requestDebug.mock.calls.filter(
      ([req]) => req.command === 'inspectVariables',
    );
    expect(inspectCalls).toHaveLength(2);
    const debugInfoCalls = first.requestDebug.mock.calls.filter(
      ([req]) => req.command === 'debugInfo',
    );
    expect(debugInfoCalls).toHaveLength(1);

    // Switching to kernel 2 resets expanded, focusPath, and page offset back to 0.
    rerender({ kernel: second, status: 'idle' });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: [] }),
    );
    expect(result.current.expanded(root())).toBe(false);
    await act(async () => {
      await result.current.toggle(root());
    });
    expect(root().children?.[0]?.name).toBe('b0');
    expect(root().page?.start).toBe(0);
  });

  it('drops stale loadNodePage replies after refresh commits and respects concurrent focus([])', async () => {
    let inspectCount = 0;
    let resolveStalePage!: (v: unknown) => void;
    let resolveRefreshInspect!: (v: unknown) => void;
    let resolveRefreshFill!: (v: unknown) => void;

    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: { success: true, body: { supportsVariablePaging: true } },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          inspectCount++;
          if (inspectCount === 1) {
            return {
              done: Promise.resolve({
                content: {
                  success: true,
                  body: {
                    variables: [
                      {
                        name: 'bag',
                        value: 'Array(100)',
                        type: 'Array',
                        variablesReference: 1,
                        indexedVariables: 100,
                      },
                    ],
                  },
                },
              }),
            };
          }
          return {
            done: new Promise(resolve => {
              resolveRefreshInspect = resolve;
            }),
          };
        }
        const ref = Number(content.arguments?.variablesReference);
        if (ref === 1 && Number(content.arguments?.start ?? 0) === 0) {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    { name: '0', value: '"old0"', type: 'string', variablesReference: 0 },
                  ],
                  total: 100,
                },
              },
            }),
          };
        }
        if (ref === 1) {
          return {
            done: new Promise(resolve => {
              resolveStalePage = resolve;
            }),
          };
        }
        return {
          done: new Promise(resolve => {
            resolveRefreshFill = resolve;
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const bag = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    await act(async () => {
      await result.current.toggle(bag());
      await result.current.focus(['bag'], bag());
    });

    // Trigger refresh (inspectVariables #2 is pending).
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(inspectCount).toBe(2));

    // While refresh is in flight, start a page request against stale ref=1.
    let stalePagePromise!: Promise<void>;
    act(() => {
      stalePagePromise = result.current.setPage(bag(), 50);
    });

    // Refresh inspect resolves with ref=2, enters fill(nodes).
    resolveRefreshInspect({
      content: {
        success: true,
        body: {
          variables: [
            {
              name: 'bag',
              value: 'Array(100)',
              type: 'Array',
              variablesReference: 2,
              indexedVariables: 100,
            },
          ],
        },
      },
    });
    await waitFor(() => expect(resolveRefreshFill).toBeDefined());

    // User clicks Globals while fill(nodes) is still awaiting!
    await act(async () => {
      await result.current.focus([]);
    });

    // Refresh fill finishes and commits ref=2 children.
    resolveRefreshFill({
      content: {
        success: true,
        body: {
          variables: [{ name: '0', value: '"fresh0"', type: 'string', variablesReference: 0 }],
          total: 100,
        },
      },
    });
    await waitFor(() => expect(bag().children?.[0]?.value).toBe('"fresh0"'));
    // Must stay at Globals ([]), NOT snap back to ['bag']!
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: [] });

    // Now the stale page request (from ref=1) resolves late — must be dropped!
    resolveStalePage({
      content: {
        success: true,
        body: {
          variables: [{ name: '50', value: '"stale50"', type: 'string', variablesReference: 0 }],
          total: 100,
        },
      },
    });
    await act(async () => {
      await stalePagePromise;
    });
    expect(bag().children?.[0]?.value).toBe('"fresh0"');
  });

  it('pages standard DAP kernels that honor start/count without supportsVariablePaging or reply.total', async () => {
    // Standard Jupyter DAP kernel (no custom supportsVariablePaging, no custom reply.total).
    const standardKernel = debugKernel({
      debugInfo: {},
      inspectVariables: {
        variables: [
          {
            name: 'rows',
            value: 'list',
            type: 'list',
            variablesReference: 10,
            indexedVariables: 120,
          },
        ],
      },
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 120);
        return {
          variables: Array.from({ length: Math.max(0, Math.min(count, 120 - start)) }, (_, i) => ({
            name: String(start + i),
            value: String(start + i),
            type: 'int',
            variablesReference: 0,
          })),
        };
      },
    });

    const first = renderHook(() => useVariables(standardKernel, 'idle', true));
    await waitFor(() => expect(first.result.current.state.kind).toBe('ready'));
    const rows = () => {
      if (first.result.current.state.kind !== 'ready') throw new Error('expected ready');
      return first.result.current.state.variables[0]!;
    };
    await act(async () => {
      await first.result.current.toggle(rows());
    });
    expect(rows().page).toEqual({ start: 0, count: 50, total: 120, pageSize: 50 });
    await act(async () => {
      await first.result.current.setPage(rows(), 50);
    });
    expect(rows().page).toEqual({ start: 50, count: 50, total: 120, pageSize: 50 });
    expect(rows().children?.[0]?.name).toBe('50');
    expect(rows().children?.[49]?.name).toBe('99');

    // Kernel honoring start/count with reply.total even when debugInfo transiently fails.
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return { done: Promise.reject(new Error('debugInfo unavailable')) };
        }
        if (content.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    {
                      name: 'items',
                      value: 'Array(120)',
                      type: 'Array',
                      variablesReference: 11,
                      indexedVariables: 120,
                    },
                  ],
                },
              },
            }),
          };
        }
        const start = Number(content.arguments?.start ?? 0);
        const count = Number(content.arguments?.count ?? 120);
        return {
          done: Promise.resolve({
            content: {
              success: true,
              body: {
                variables: Array.from(
                  { length: Math.max(0, Math.min(count, 120 - start)) },
                  (_, i) => ({
                    name: String(start + i),
                    value: String(start + i),
                    type: 'number',
                    variablesReference: 0,
                  }),
                ),
                total: 120,
              },
            },
          }),
        };
      },
    );
    const failedDebugInfoKernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const second = renderHook(() => useVariables(failedDebugInfoKernel, 'idle', true));
    await waitFor(() => expect(second.result.current.state.kind).toBe('ready'));
    const items = () => {
      if (second.result.current.state.kind !== 'ready') throw new Error('expected ready');
      return second.result.current.state.variables[0]!;
    };
    await act(async () => {
      await second.result.current.toggle(items());
      await second.result.current.setPage(items(), 50);
    });
    expect(items().page).toEqual({ start: 50, count: 50, total: 120, pageSize: 50 });
    expect(items().children).toHaveLength(50);
    expect(items().children?.[0]?.name).toBe('50');
  });

  it('fills newly focused containers across multiple concurrent focus switches during load()', async () => {
    let inspectCount = 0;
    const pendingByRef = new Map<number, (v: unknown) => void>();

    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: { success: true, body: { supportsVariablePaging: true } },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          inspectCount++;
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    { name: 'a', value: '{…}', type: 'object', variablesReference: 1 },
                    { name: 'b', value: '{…}', type: 'object', variablesReference: 2 },
                    { name: 'c', value: '{…}', type: 'object', variablesReference: 3 },
                  ],
                },
              },
            }),
          };
        }
        const ref = Number(content.arguments?.variablesReference);
        if (inspectCount === 1) {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    { name: `k${ref}`, value: '"init"', type: 'string', variablesReference: 0 },
                  ],
                  total: 1,
                },
              },
            }),
          };
        }
        return {
          done: new Promise(resolve => {
            pendingByRef.set(ref, resolve);
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const byName = (name: string) => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables.find(v => v.name === name)!;
    };

    // Start focused on `a`.
    await act(async () => {
      await result.current.focus(['a'], byName('a'));
    });

    // Trigger refresh #2: fill(nodes) starts awaiting ref=1 (`a`).
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(pendingByRef.has(1)).toBe(true));

    // Switch focus to `b` while `a` is awaiting.
    await act(async () => {
      await result.current.focus(['b']);
    });
    pendingByRef.get(1)!({
      content: {
        success: true,
        body: {
          variables: [{ name: 'ka', value: '"a2"', type: 'string', variablesReference: 0 }],
          total: 1,
        },
      },
    });
    await waitFor(() => expect(pendingByRef.has(2)).toBe(true));

    // Switch focus again to `c` while `b` is awaiting!
    await act(async () => {
      await result.current.focus(['c']);
    });
    pendingByRef.get(2)!({
      content: {
        success: true,
        body: {
          variables: [{ name: 'kb', value: '"b2"', type: 'string', variablesReference: 0 }],
          total: 1,
        },
      },
    });
    await waitFor(() => expect(pendingByRef.has(3)).toBe(true));

    pendingByRef.get(3)!({
      content: {
        success: true,
        body: {
          variables: [{ name: 'kc', value: '"c2"', type: 'string', variablesReference: 0 }],
          total: 1,
        },
      },
    });

    await waitFor(() => expect(byName('c').children?.[0]?.value).toBe('"c2"'));
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: ['c'] });
  });

  it('pre-clamps start using fallbackTotal before RPC and resets start to 0 when paging kernels shrink to 0', async () => {
    // Case A: Parent carries indexedVariables so fallbackTotal pre-clamps before sending `variables`.
    let total = 120;
    const withCountKernel = debugKernel({
      debugInfo: { supportsVariablePaging: true },
      inspectVariables: () => ({
        variables: [
          {
            name: 'arr',
            value: `Array(${total})`,
            type: 'Array',
            variablesReference: 20,
            indexedVariables: total,
          },
        ],
      }),
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        return {
          variables: Array.from(
            { length: Math.max(0, Math.min(count, total - start)) },
            (_, i) => ({
              name: String(start + i),
              value: String(start + i),
              type: 'number',
              variablesReference: 0,
            }),
          ),
          total,
        };
      },
    });

    const first = renderHook(({ status }) => useVariables(withCountKernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(first.result.current.state.kind).toBe('ready'));
    const arr = () => {
      if (first.result.current.state.kind !== 'ready') throw new Error('expected ready');
      return first.result.current.state.variables[0]!;
    };
    await act(async () => {
      await first.result.current.toggle(arr());
      await first.result.current.setPage(arr(), 50);
    });
    expect(arr().page).toEqual({ start: 50, count: 50, total: 120, pageSize: 50 });

    // Shrink 120 -> 30: pre-clamp must send start=0 directly (no wasted start=50 RPC).
    const beforeShrinkCalls = withCountKernel.requestDebug.mock.calls.length;
    total = 30;
    first.rerender({ status: 'busy' });
    first.rerender({ status: 'idle' });
    await waitFor(() =>
      expect(arr().page).toEqual({ start: 0, count: 30, total: 30, pageSize: 50 }),
    );
    const shrinkVarCalls = withCountKernel.requestDebug.mock.calls
      .slice(beforeShrinkCalls)
      .filter(([req]) => req.command === 'variables');
    expect(shrinkVarCalls).toHaveLength(1);
    expect(shrinkVarCalls[0]![0].arguments).toMatchObject({ start: 0, count: 50 });

    // Jump to start=10 (by paging with size 25 -> start=25) then shrink 30 -> 0: pre-clamps to start=0.
    await act(async () => {
      await first.result.current.setPage(arr(), 25, 25);
    });
    const beforeZeroCalls = withCountKernel.requestDebug.mock.calls.length;
    total = 0;
    first.rerender({ status: 'busy' });
    first.rerender({ status: 'idle' });
    await waitFor(() => expect(arr().page).toEqual({ start: 0, count: 0, total: 0, pageSize: 25 }));
    const zeroVarCalls = withCountKernel.requestDebug.mock.calls
      .slice(beforeZeroCalls)
      .filter(([req]) => req.command === 'variables');
    expect(zeroVarCalls).toHaveLength(1);
    expect(zeroVarCalls[0]![0].arguments).toMatchObject({ start: 0, count: 25 });

    // Case B: Paging kernel omits indexedVariables on parent; reply.total === 0 resets start from 50 to 0.
    let dynamicTotal = 120;
    const withoutCountKernel = debugKernel({
      debugInfo: { supportsVariablePaging: true },
      inspectVariables: () => ({
        variables: [{ name: 'dyn', value: 'Map', type: 'Map', variablesReference: 21 }],
      }),
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        return {
          variables: Array.from(
            { length: Math.max(0, Math.min(count, dynamicTotal - start)) },
            (_, i) => ({
              name: String(start + i),
              value: String(start + i),
              type: 'number',
              variablesReference: 0,
            }),
          ),
          total: dynamicTotal,
        };
      },
    });

    const second = renderHook(({ status }) => useVariables(withoutCountKernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(second.result.current.state.kind).toBe('ready'));
    const dyn = () => {
      if (second.result.current.state.kind !== 'ready') throw new Error('expected ready');
      return second.result.current.state.variables[0]!;
    };
    await act(async () => {
      await second.result.current.toggle(dyn());
      await second.result.current.setPage(dyn(), 50);
    });
    expect(dyn().page).toEqual({ start: 50, count: 50, total: 120, pageSize: 50 });

    dynamicTotal = 0;
    second.rerender({ status: 'busy' });
    second.rerender({ status: 'idle' });
    await waitFor(() => expect(dyn().page).toEqual({ start: 0, count: 0, total: 0, pageSize: 50 }));
  });

  it('sends debounced kernel-side filter/sort for focused collections and restores unfiltered entries on Globals', async () => {
    const allItems = Array.from({ length: 120 }, (_, i) => ({
      name: i % 2 === 0 ? `sea_${i}` : `sfo_${i}`,
      value: String(120 - i),
      type: 'number',
      variablesReference: 0,
    }));

    const kernel = debugKernel({
      debugInfo: {
        supportsVariablePaging: true,
        supportsVariableFilter: true,
        supportsVariableSort: true,
      },
      inspectVariables: {
        variables: [
          {
            name: 'routes',
            value: 'Map(120)',
            type: 'Map',
            variablesReference: 30,
            indexedVariables: 120,
            collectionKind: 'map',
          },
        ],
      },
      variables: (args: Record<string, unknown>) => {
        const start = Number(args.start ?? 0);
        const count = Number(args.count ?? 50);
        const q = typeof args.query === 'string' ? args.query.toLowerCase() : '';
        const list = q ? allItems.filter(it => it.name.toLowerCase().includes(q)) : [...allItems];
        if (args.sortBy === 'key') {
          const dir = args.sortDir === 'desc' ? -1 : 1;
          list.sort((a, b) => dir * a.name.localeCompare(b.name, undefined, { numeric: true }));
        }
        return {
          variables: list.slice(start, start + count),
          total: allItems.length,
          totalMatched: list.length,
        };
      },
    });

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const routes = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    // Expand in Globals first, then Focus into `routes`.
    await act(async () => {
      await result.current.toggle(routes());
      await result.current.focus(['routes'], routes());
    });
    expect(routes().page).toEqual({ start: 0, count: 50, total: 120, pageSize: 50 });

    // Apply debounced filter "sea" and key:desc sort.
    act(() => {
      result.current.setCollectionFilter('sea');
    });
    await waitFor(() => expect(routes().page?.total).toBe(60));
    expect(routes().page?.unfilteredTotal).toBe(120);
    expect(routes().children?.every(c => c.name.startsWith('sea_'))).toBe(true);

    act(() => {
      result.current.setCollectionSort('key', 'desc');
    });
    await waitFor(() => expect(routes().children?.[0]?.name).toBe('sea_118'));

    // Stepping to page 2 preserves active query + sortBy + sortDir!
    await act(async () => {
      await result.current.setPage(routes(), 50);
    });
    expect(routes().page).toEqual({
      start: 50,
      count: 10,
      total: 60,
      unfilteredTotal: 120,
      pageSize: 50,
    });
    expect(kernel.requestDebug).toHaveBeenLastCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: {
          variablesReference: 30,
          start: 50,
          count: 50,
          query: 'sea',
          sortBy: 'key',
          sortDir: 'desc',
        },
      }),
    );

    // Leaving focus to Globals reloads expanded `routes` unfiltered so filtered subset does not leak!
    await act(async () => {
      await result.current.focus([]);
    });
    await waitFor(() => expect(routes().page?.total).toBe(120));
    expect(routes().page?.unfilteredTotal).toBeUndefined();
    expect(routes().children?.[1]?.name).toBe('sfo_1');
  });

  it('does not send query or sort args to kernels without filter/sort capabilities and syncs hideFunctions across tabs', async () => {
    const kernel = debugKernel({
      debugInfo: {},
      inspectVariables: {
        variables: [{ name: 'arr', value: 'list', type: 'list', variablesReference: 40 }],
      },
      variables: {
        variables: [
          { name: '0', value: '"b"', type: 'str', variablesReference: 0 },
          { name: '1', value: '"a"', type: 'str', variablesReference: 0 },
        ],
      },
    });
    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const arr = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };
    await act(async () => {
      await result.current.focus(['arr'], arr());
    });
    const callsBefore = kernel.requestDebug.mock.calls.length;
    act(() => {
      result.current.setCollectionFilter('a');
      result.current.setCollectionSort('value', 'asc');
    });
    await act(() => new Promise(r => setTimeout(r, 200)));
    expect(kernel.requestDebug.mock.calls.length).toBe(callsBefore);

    // Cross-tab storage event updates state.query.hideFunctions live.
    if (result.current.state.kind !== 'ready') throw new Error('expected ready');
    expect(result.current.state.query?.hideFunctions).toBe(true);
    act(() => {
      localStorage.setItem('ganymede-ui:variables-hide-functions', 'off');
      window.dispatchEvent(
        new StorageEvent('storage', { key: 'ganymede-ui:variables-hide-functions' }),
      );
    });
    expect(result.current.state.query?.hideFunctions).toBe(false);
  });

  it('gates read-only evaluate on pureEvaluate, expands/pages results, drops stale replies, and rejects synthetic focus', async () => {
    const unsupported = debugKernel({
      debugInfo: {},
      inspectVariables: {
        variables: [{ name: 'x', value: '1', type: 'int', variablesReference: 0 }],
      },
    });
    const first = renderHook(() => useVariables(unsupported, 'idle', true));
    await waitFor(() => expect(first.result.current.state.kind).toBe('ready'));
    await act(async () => {
      await first.result.current.evaluate('x + 1');
    });
    expect(unsupported.requestDebug).not.toHaveBeenCalledWith(
      expect.objectContaining({ command: 'evaluate' }),
    );
    expect(first.result.current.state).toMatchObject({
      kind: 'ready',
      evalState: { kind: 'error', sideEffect: false },
    });

    // Kernel with pureEvaluate: test stale reply drop + expandable/pageable result + dismiss.
    let resolveSlow!: (v: unknown) => void;
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [{ name: 'x', value: '1', type: 'number', variablesReference: 0 }],
                },
              },
            }),
          };
        }
        if (content.command === 'evaluate') {
          if (content.arguments?.expression === 'slowExpr') {
            return {
              done: new Promise(resolve => {
                resolveSlow = resolve;
              }),
            };
          }
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  result: 'Array(60)',
                  type: 'Array',
                  variablesReference: 99,
                  indexedVariables: 60,
                  collectionKind: 'array',
                },
              },
            }),
          };
        }
        const start = Number(content.arguments?.start ?? 0);
        return {
          done: Promise.resolve({
            content: {
              success: true,
              body: {
                variables: [
                  {
                    name: String(start),
                    value: String(start * 10),
                    type: 'number',
                    variablesReference: 0,
                  },
                ],
                total: 60,
              },
            },
          }),
        };
      },
    );
    const rich = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const second = renderHook(() => useVariables(rich, 'idle', true));
    await waitFor(() => expect(second.result.current.state.kind).toBe('ready'));

    let slowPromise!: Promise<void>;
    act(() => {
      slowPromise = second.result.current.evaluate('slowExpr');
    });
    await act(async () => {
      await second.result.current.evaluate('fastArr');
    });
    // Late slow reply must be dropped.
    resolveSlow({
      content: {
        success: true,
        body: { result: '"stale"', type: 'string', variablesReference: 0 },
      },
    });
    await act(async () => {
      await slowPromise;
    });

    const evalNode = findVariableNode(second.result.current.state, [EVAL_PATH_ROOT]);
    expect(evalNode?.name).toBe('fastArr');
    // Synthetic path cannot be focused.
    await act(async () => {
      await second.result.current.focus([EVAL_PATH_ROOT], evalNode);
    });
    expect(second.result.current.state).toMatchObject({ kind: 'ready', focusPath: [] });

    // Expanding and paging the eval container works via the same toggle/setPage APIs.
    await act(async () => {
      await second.result.current.toggle(evalNode!);
    });
    expect(findVariableNode(second.result.current.state, [EVAL_PATH_ROOT, '0'])?.value).toBe('0');
    await act(async () => {
      await second.result.current.setPage(evalNode!, 50);
    });
    expect(findVariableNode(second.result.current.state, [EVAL_PATH_ROOT, '50'])?.value).toBe(
      '500',
    );

    act(() => {
      second.result.current.dismissEval();
    });
    expect(second.result.current.state).toMatchObject({ kind: 'ready', evalState: null });
  });

  it('auto-re-evaluates pinned watches on idle, preserves expanded pin children, and survives concurrent unpin/add during load()', async () => {
    let version = 1;
    let resolvePinRefresh!: (v: unknown) => void;
    let holdFirstRefreshPin = false;

    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    { name: 'n', value: String(version), type: 'number', variablesReference: 0 },
                  ],
                },
              },
            }),
          };
        }
        if (content.command === 'evaluate') {
          const expr = String(content.arguments?.expression ?? '');
          if (holdFirstRefreshPin && expr === 'watchA') {
            holdFirstRefreshPin = false;
            return {
              done: new Promise(resolve => {
                resolvePinRefresh = resolve;
              }),
            };
          }
          if (expr === 'watchObj') {
            return {
              done: Promise.resolve({
                content: {
                  success: true,
                  body: {
                    result: `{v: ${version}}`,
                    type: 'Object',
                    variablesReference: 70 + version,
                    namedVariables: 1,
                    collectionKind: 'object',
                  },
                },
              }),
            };
          }
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { result: `${expr}:${version}`, type: 'string', variablesReference: 0 },
              },
            }),
          };
        }
        return {
          done: Promise.resolve({
            content: {
              success: true,
              body: {
                variables: [
                  { name: 'v', value: String(version), type: 'number', variablesReference: 0 },
                ],
                total: 1,
              },
            },
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ k, status }) => useVariables(k, status, true), {
      initialProps: { k: kernel, status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));

    await act(async () => {
      await result.current.pinExpression('watchObj');
      await result.current.pinExpression('watchA');
      // Duplicate valid pin does not create a second entry.
      await result.current.pinExpression('watchA');
    });
    if (result.current.state.kind !== 'ready') throw new Error('expected ready');
    expect(result.current.state.pinned).toHaveLength(2);
    const watchObjPin = result.current.state.pinned![0]!;
    const watchAPin = result.current.state.pinned![1]!;

    // Expand pinned container watchObj.
    await act(async () => {
      await result.current.toggle(watchObjPin.node!);
    });
    expect(findVariableNode(result.current.state, [...watchObjPin.node!.path, 'v'])?.value).toBe(
      '1',
    );

    // Trigger refresh #2 while holding watchA's refresh evaluation.
    version = 2;
    holdFirstRefreshPin = true;
    rerender({ k: kernel, status: 'busy' });
    rerender({ k: kernel, status: 'idle' });
    await waitFor(() => expect(resolvePinRefresh).toBeDefined());

    // While load() is awaiting watchA, unpin watchA AND add a brand-new watchB!
    let pinBPromise!: Promise<PinResult>;
    act(() => {
      result.current.unpinExpression(watchAPin.id);
      pinBPromise = result.current.pinExpression('watchB');
    });
    await act(async () => {
      await pinBPromise;
    });

    // Now watchA's refresh resolves — watchA must NOT resurrect, watchObj must be v=2 with expanded child, and watchB must stay!
    resolvePinRefresh({
      content: {
        success: true,
        body: { result: 'watchA:2', type: 'string', variablesReference: 0 },
      },
    });
    await waitFor(() =>
      expect(findVariableNode(result.current.state, [...watchObjPin.node!.path, 'v'])?.value).toBe(
        '2',
      ),
    );
    if (result.current.state.kind !== 'ready') throw new Error('expected ready');
    expect(result.current.state.pinned?.map(p => p.expression)).toEqual(['watchObj', 'watchB']);
    expect(result.current.state.pinned?.[1]?.node?.value).toBe('watchB:2');

    // Switching kernels clears pinned watches and eval state cleanly.
    const nextKernel = kernelWith('fresh');
    rerender({ k: nextKernel, status: 'idle' });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({
        kind: 'ready',
        variables: [{ name: 'fresh' }],
        pinned: [],
      }),
    );
  });

  it('drills into a child container from a server-filtered focused collection and reloads ancestor unfiltered on breadcrumb back', async () => {
    const kernel = debugKernel({
      debugInfo: {
        supportsVariablePaging: true,
        supportsVariableFilter: true,
        supportsVariableSort: true,
      },
      inspectVariables: {
        variables: [
          {
            name: 'flights',
            value: 'Map(2)',
            type: 'Map',
            variablesReference: 100,
            indexedVariables: 2,
            collectionKind: 'map',
          },
        ],
      },
      variables: (args: Record<string, unknown>) => {
        if (args.variablesReference === 100) {
          const all = [
            { name: 'JFK', value: '{count: 10}', type: 'Object', variablesReference: 101 },
            { name: 'SEA', value: '{count: 42}', type: 'Object', variablesReference: 102 },
          ];
          const q = typeof args.query === 'string' ? args.query.toLowerCase() : '';
          const filtered = q ? all.filter(it => it.name.toLowerCase().includes(q)) : all;
          return { variables: filtered, total: all.length, totalMatched: filtered.length };
        }
        if (args.variablesReference === 102) {
          return {
            variables: [{ name: 'count', value: '42', type: 'number', variablesReference: 0 }],
            total: 1,
          };
        }
        return { variables: [], total: 0 };
      },
    });

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const flights = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    // Focus flights and server-filter to "SEA".
    await act(async () => {
      await result.current.focus(['flights'], flights());
    });
    act(() => {
      result.current.setCollectionFilter('SEA');
    });
    await waitFor(() => expect(flights().children?.map(c => c.name)).toEqual(['SEA']));

    // Drill down from filtered ['flights'] -> ['flights', 'SEA']!
    const seaNode = flights().children![0]!;
    await act(async () => {
      await result.current.focus(['flights', 'SEA'], seaNode);
    });
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: ['flights', 'SEA'] });
    const focusedSea = findVariableNode(result.current.state, ['flights', 'SEA']);
    expect(focusedSea?.children?.map(c => [c.name, c.value])).toEqual([['count', '42']]);

    // Navigate back via breadcrumb to ['flights']: must reload flights unfiltered (both JFK and SEA)!
    await act(async () => {
      await result.current.focus(['flights'], flights());
    });
    await waitFor(() => expect(flights().children?.map(c => c.name)).toEqual(['JFK', 'SEA']));
  });

  it('preserves expanded pinned children across pinning/unpinning other watches and preserves expanded eval children across idle refresh', async () => {
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true, supportsPureEvaluate: true },
      inspectVariables: {
        variables: [{ name: 'x', value: '1', type: 'number', variablesReference: 0 }],
      },
      evaluate: (args: Record<string, unknown>) => {
        const expr = String(args.expression ?? '');
        if (expr === 'box') {
          return {
            result: '{k: 7}',
            type: 'Object',
            variablesReference: 201,
            namedVariables: 1,
            collectionKind: 'object',
          };
        }
        return { result: '99', type: 'number', variablesReference: 0 };
      },
      variables: {
        variables: [{ name: 'k', value: '7', type: 'number', variablesReference: 0 }],
        total: 1,
      },
    });

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));

    // Expand a pinned watch container, then pin + unpin a different watch: first pin's children must survive!
    await act(async () => {
      await result.current.pinExpression('box');
    });
    if (result.current.state.kind !== 'ready') throw new Error('expected ready');
    const boxPin = result.current.state.pinned![0]!;
    await act(async () => {
      await result.current.toggle(boxPin.node!);
    });
    expect(findVariableNode(result.current.state, [...boxPin.node!.path, 'k'])?.value).toBe('7');

    await act(async () => {
      await result.current.pinExpression('other');
    });
    expect(findVariableNode(result.current.state, [...boxPin.node!.path, 'k'])?.value).toBe('7');
    if (result.current.state.kind !== 'ready') throw new Error('expected ready');
    const otherId = result.current.state.pinned!.find(p => p.expression === 'other')!.id;
    act(() => {
      result.current.unpinExpression(otherId);
    });
    expect(findVariableNode(result.current.state, [...boxPin.node!.path, 'k'])?.value).toBe('7');

    // Expand an ephemeral eval container, then run an idle refresh: eval children must survive!
    await act(async () => {
      await result.current.evaluate('box');
    });
    const evalNode = findVariableNode(result.current.state, [EVAL_PATH_ROOT])!;
    await act(async () => {
      await result.current.toggle(evalNode);
    });
    expect(findVariableNode(result.current.state, [EVAL_PATH_ROOT, 'k'])?.value).toBe('7');

    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await act(() => new Promise(r => setTimeout(r, 220)));
    expect(findVariableNode(result.current.state, [EVAL_PATH_ROOT, 'k'])?.value).toBe('7');
  });

  it('respects focus([]) and collectionFilter changes that occur while load() is awaiting pinned refreshes', async () => {
    let holdPin = false;
    let resolvePin!: (v: unknown) => void;
    const allItems = [
      { name: 'sea_1', value: '1', type: 'number', variablesReference: 0 },
      { name: 'sfo_2', value: '2', type: 'number', variablesReference: 0 },
    ];

    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  supportsVariablePaging: true,
                  supportsVariableFilter: true,
                  supportsVariableSort: true,
                  supportsPureEvaluate: true,
                },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  variables: [
                    {
                      name: 'routes',
                      value: 'Map(2)',
                      type: 'Map',
                      variablesReference: 300,
                      indexedVariables: 2,
                      collectionKind: 'map',
                    },
                  ],
                },
              },
            }),
          };
        }
        if (content.command === 'evaluate') {
          if (holdPin) {
            holdPin = false;
            return {
              done: new Promise(resolve => {
                resolvePin = resolve;
              }),
            };
          }
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { result: '2', type: 'number', variablesReference: 0 },
              },
            }),
          };
        }
        const q =
          typeof content.arguments?.query === 'string' ? content.arguments.query.toLowerCase() : '';
        const list = q ? allItems.filter(it => it.name.toLowerCase().includes(q)) : allItems;
        return {
          done: Promise.resolve({
            content: {
              success: true,
              body: { variables: list, total: allItems.length, totalMatched: list.length },
            },
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const routes = () => {
      if (result.current.state.kind !== 'ready') throw new Error('expected ready');
      return result.current.state.variables[0]!;
    };

    // Pin a watch, expand & focus routes with filter "sea".
    await act(async () => {
      await result.current.pinExpression('routes.size');
      await result.current.toggle(routes());
      await result.current.focus(['routes'], routes());
    });
    act(() => {
      result.current.setCollectionFilter('sea');
    });
    await waitFor(() => expect(routes().children?.map(c => c.name)).toEqual(['sea_1']));

    // Case 1: Change collectionFilter to "sfo" while load() is awaiting the pinned watch refresh.
    holdPin = true;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(resolvePin).toBeDefined());
    act(() => {
      result.current.setCollectionFilter('sfo');
    });
    const finishFirst = resolvePin;
    resolvePin = undefined as unknown as (v: unknown) => void;
    finishFirst({
      content: { success: true, body: { result: '2', type: 'number', variablesReference: 0 } },
    });
    await waitFor(() => expect(routes().children?.map(c => c.name)).toEqual(['sfo_2']));
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: ['routes'] });

    // Case 2: Click Globals (focus([])) while load() is awaiting the pinned watch refresh.
    holdPin = true;
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(resolvePin).toBeDefined());
    await act(async () => {
      await result.current.focus([]);
    });
    resolvePin({
      content: { success: true, body: { result: '2', type: 'number', variablesReference: 0 } },
    });
    await waitFor(() => expect(routes().children?.map(c => c.name)).toEqual(['sea_1', 'sfo_2']));
    // Must stay at Globals ([]), NOT revert to ['routes']!
    expect(result.current.state).toMatchObject({ kind: 'ready', focusPath: [] });
  });

  it('drops out-of-order EVAL_PATH_ROOT loadNodePage replies from a previous evaluation', async () => {
    const pendingVars = new Map<number, (v: unknown) => void>();
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
        }
        if (content.command === 'evaluate') {
          const expr = String(content.arguments?.expression ?? '');
          const ref = expr === 'firstExpr' ? 91 : 92;
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: {
                  result: `${expr}(1)`,
                  type: 'Array',
                  variablesReference: ref,
                  indexedVariables: 1,
                },
              },
            }),
          };
        }
        const ref = Number(content.arguments?.variablesReference);
        return {
          done: new Promise(resolve => {
            pendingVars.set(ref, resolve);
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));

    // Evaluate firstExpr and start expanding it (leaves ref 91 in flight).
    await act(async () => {
      await result.current.evaluate('firstExpr');
    });
    const firstEval =
      result.current.state.kind === 'ready' && result.current.state.evalState?.kind === 'result'
        ? result.current.state.evalState.node
        : undefined;
    expect(firstEval?.variablesReference).toBe(91);
    act(() => {
      void result.current.toggle(firstEval!);
    });
    await waitFor(() => expect(pendingVars.has(91)).toBe(true));

    // Re-evaluate secondExpr and expand it (ref 92) BEFORE ref 91 resolves.
    await act(async () => {
      await result.current.evaluate('secondExpr');
    });
    const secondEval =
      result.current.state.kind === 'ready' && result.current.state.evalState?.kind === 'result'
        ? result.current.state.evalState.node
        : undefined;
    expect(secondEval?.variablesReference).toBe(92);
    act(() => {
      void result.current.toggle(secondEval!);
    });
    await waitFor(() => expect(pendingVars.has(92)).toBe(true));

    // Resolve secondExpr's children first, then let stale firstExpr reply arrive out of order.
    await act(async () => {
      pendingVars.get(92)!({
        content: {
          success: true,
          body: {
            variables: [{ name: '0', value: '"fresh"', type: 'string', variablesReference: 0 }],
            total: 1,
          },
        },
      });
      await Promise.resolve();
    });
    await waitFor(() => {
      const ev = result.current.state.kind === 'ready' ? result.current.state.evalState : null;
      expect(ev?.kind === 'result' && ev.node.children?.[0]?.value).toBe('"fresh"');
    });

    await act(async () => {
      pendingVars.get(91)!({
        content: {
          success: true,
          body: {
            variables: [{ name: '0', value: '"stale"', type: 'string', variablesReference: 0 }],
            total: 1,
          },
        },
      });
      await Promise.resolve();
    });
    const finalEval = result.current.state.kind === 'ready' ? result.current.state.evalState : null;
    expect(finalEval?.kind === 'result' && finalEval.node.children?.[0]?.value).toBe('"fresh"');
  });

  it('drops a stale pinned retry reply that spans two idle refreshes (#1101)', async () => {
    // Each evaluate of `w` takes the next behaviour: fail fast, hold, or succeed.
    const plan: Array<'fail' | 'hold' | 'fresh'> = ['fail', 'fail', 'hold', 'fail', 'fresh'];
    let resolveHeld!: (v: unknown) => void;
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
        }
        if (content.command === 'evaluate') {
          const step = plan.shift();
          if (step === 'hold') {
            return {
              done: new Promise(resolve => {
                resolveHeld = resolve;
              }),
            };
          }
          if (step === 'fresh') {
            return {
              done: Promise.resolve({
                content: {
                  success: true,
                  body: { result: 'fresh', type: 'string', variablesReference: 0 },
                },
              }),
            };
          }
          return {
            done: Promise.resolve({
              content: { success: false, message: 'ReferenceError: w is not defined' },
            }),
          };
        }
        return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const pinnedOf = () =>
      result.current.state.kind === 'ready' ? (result.current.state.pinned ?? []) : [];
    const refresh = async () => {
      const before = plan.length;
      const entry = pinnedOf()[0];
      rerender({ status: 'busy' });
      rerender({ status: 'idle' });
      await waitFor(() => expect(plan.length).toBe(before - 1));
      // `load()` commits a new pinned entry (and deletes the pin's sequence entry).
      await waitFor(() => expect(pinnedOf()[0]).not.toBe(entry));
    };

    // The first pin fails, and an idle refresh re-evaluates it (and fails).
    await act(async () => {
      await result.current.pinExpression('w');
    });
    expect(pinnedOf()[0]?.error).toBeDefined();
    await refresh();

    // A slow retry starts, another idle refresh passes, then a fast retry wins.
    let slow!: Promise<PinResult>;
    act(() => {
      slow = result.current.pinExpression('w');
    });
    await waitFor(() => expect(resolveHeld).toBeDefined());
    await refresh();
    await act(async () => {
      await result.current.pinExpression('w');
    });
    expect(pinnedOf()[0]?.node?.value).toBe('fresh');

    // The slow retry's reply arrives last and must not overwrite the newer result.
    let slowResult!: PinResult;
    await act(async () => {
      resolveHeld({
        content: {
          success: true,
          body: { result: 'stale', type: 'string', variablesReference: 0 },
        },
      });
      slowResult = await slow;
    });
    // The pin exists with the newer value, so `pin-variable` reports success (#1132).
    expect(slowResult).toBe('superseded');
    expect(pinSucceeded(slowResult)).toBe(true);
    expect(pinnedOf()[0]?.node?.value).toBe('fresh');
    expect(pinnedOf()).toHaveLength(1);
  });

  it('ignores a stale evaluation page rejection while a newer evaluate is pending (#1101)', async () => {
    const pendingVars = new Map<number, { reject: (e: unknown) => void }>();
    let resolveSecond!: (v: unknown) => void;
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
        }
        if (content.command === 'evaluate') {
          const expr = String(content.arguments?.expression ?? '');
          const reply = {
            content: {
              success: true,
              body: {
                result: `${expr}(1)`,
                type: 'Array',
                variablesReference: expr === 'firstExpr' ? 91 : 92,
                indexedVariables: 1,
              },
            },
          };
          if (expr === 'secondExpr') {
            return {
              done: new Promise(resolve => {
                resolveSecond = () => resolve(reply);
              }),
            };
          }
          return { done: Promise.resolve(reply) };
        }
        const ref = Number(content.arguments?.variablesReference);
        return {
          done: new Promise((_resolve, reject) => {
            pendingVars.set(ref, { reject });
          }),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));

    await act(async () => {
      await result.current.evaluate('firstExpr');
    });
    const firstEval =
      result.current.state.kind === 'ready' && result.current.state.evalState?.kind === 'result'
        ? result.current.state.evalState.node
        : undefined;
    expect(firstEval?.variablesReference).toBe(91);
    act(() => {
      void result.current.toggle(firstEval!);
    });
    await waitFor(() => expect(pendingVars.has(91)).toBe(true));

    // Start a newer evaluation and keep it pending.
    let second!: Promise<void>;
    act(() => {
      second = result.current.evaluate('secondExpr');
    });
    await waitFor(() => expect(resolveSecond).toBeDefined());

    // firstExpr's page request now fails: only the stale-evaluation check drops it.
    await act(async () => {
      pendingVars.get(91)!.reject(new Error('stale page failed'));
      await Promise.resolve();
    });
    expect(result.current.state.kind).toBe('ready');

    await act(async () => {
      resolveSecond(undefined);
      await second;
    });
    const finalEval = result.current.state.kind === 'ready' ? result.current.state.evalState : null;
    expect(finalEval?.kind).toBe('result');
    expect(finalEval?.kind === 'result' && finalEval.node.variablesReference).toBe(92);
  });

  it('keeps a pin retry result that commits while an older idle refresh is in flight (#1101)', async () => {
    const plan: Array<'fail' | 'hold' | 'fresh'> = ['fail', 'hold', 'fresh'];
    let resolveHeld!: (v: unknown) => void;
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: true },
              },
            }),
          };
        }
        if (content.command === 'inspectVariables') {
          return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
        }
        if (content.command === 'evaluate') {
          const step = plan.shift();
          if (step === 'hold') {
            return {
              done: new Promise(resolve => {
                resolveHeld = resolve;
              }),
            };
          }
          if (step === 'fresh') {
            return {
              done: Promise.resolve({
                content: {
                  success: true,
                  body: { result: 'fresh', type: 'string', variablesReference: 0 },
                },
              }),
            };
          }
          return {
            done: Promise.resolve({
              content: { success: false, message: 'ReferenceError: w is not defined' },
            }),
          };
        }
        return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;

    const { result, rerender } = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const pinnedOf = () =>
      result.current.state.kind === 'ready' ? (result.current.state.pinned ?? []) : [];

    await act(async () => {
      await result.current.pinExpression('w');
    });
    expect(pinnedOf()[0]?.error).toBeDefined();

    // An idle refresh sends its evaluation of the pin and waits.
    rerender({ status: 'busy' });
    rerender({ status: 'idle' });
    await waitFor(() => expect(resolveHeld).toBeDefined());

    // A retry sent after it commits a fresh value first.
    await act(async () => {
      expect(await result.current.pinExpression('w')).toBe('pinned');
    });
    expect(pinnedOf()[0]?.node?.value).toBe('fresh');
    const beforeCommit = pinnedOf();

    // The refresh's older failure arrives and must not replace it.
    await act(async () => {
      resolveHeld({ content: { success: false, message: 'ReferenceError: w is not defined' } });
    });
    // Wait for `load()` to commit (it always sets a new pinned array) before checking (#1132).
    await waitFor(() => expect(pinnedOf()).not.toBe(beforeCommit));
    expect(pinnedOf()[0]?.error).toBeUndefined();
    expect(pinnedOf()[0]?.node?.value).toBe('fresh');
  });

  it('pinSucceeded treats a superseded pin as success and the rest as failure (#1132)', () => {
    expect(pinSucceeded('pinned')).toBe(true);
    expect(pinSucceeded('superseded')).toBe(true);
    expect(pinSucceeded('limit')).toBe(false);
    expect(pinSucceeded('unsupported')).toBe(false);
    expect(pinSucceeded('dropped')).toBe(false);
  });

  /** A kernel whose `evaluate` replies wait until the test releases them (#1132). */
  function heldEvalKernel(pureEvaluate = true) {
    const held: Array<(v: unknown) => void> = [];
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        if (content.command === 'debugInfo') {
          return {
            done: Promise.resolve({
              content: {
                success: true,
                body: { supportsVariablePaging: true, supportsPureEvaluate: pureEvaluate },
              },
            }),
          };
        }
        if (content.command === 'evaluate') {
          return { done: new Promise(resolve => held.push(resolve)) };
        }
        return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;
    const fresh = {
      content: { success: true, body: { result: '1', type: 'number', variablesReference: 0 } },
    };
    return { kernel, held, fresh };
  }

  it('returns dropped when the pin is unpinned while it evaluates (#1132)', async () => {
    const { kernel, held, fresh } = heldEvalKernel();
    const { result } = renderHook(() => useVariables(kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    let pending!: Promise<PinResult>;
    act(() => {
      pending = result.current.pinExpression('w');
    });
    await waitFor(() => expect(held).toHaveLength(1));
    const id =
      result.current.state.kind === 'ready' ? result.current.state.pinned?.[0]?.id : undefined;
    expect(id).toBeDefined();
    act(() => {
      result.current.unpinExpression(id!);
    });
    let res!: PinResult;
    await act(async () => {
      held[0]!(fresh);
      res = await pending;
    });
    expect(res).toBe('dropped');
    expect(pinSucceeded(res)).toBe(false);
  });

  it('returns dropped when the kernel changes while a pin evaluates (#1132)', async () => {
    const first = heldEvalKernel();
    const second = heldEvalKernel();
    const { result, rerender } = renderHook(({ kernel }) => useVariables(kernel, 'idle', true), {
      initialProps: { kernel: first.kernel },
    });
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    let pending!: Promise<PinResult>;
    act(() => {
      pending = result.current.pinExpression('w');
    });
    await waitFor(() => expect(first.held).toHaveLength(1));
    rerender({ kernel: second.kernel });
    let res!: PinResult;
    await act(async () => {
      first.held[0]!(first.fresh);
      res = await pending;
    });
    expect(res).toBe('dropped');
  });

  it('returns unsupported without pure evaluate and limit at the pin cap (#1132)', async () => {
    const none = heldEvalKernel(false);
    const { result: noEval } = renderHook(() => useVariables(none.kernel, 'idle', true));
    await waitFor(() => expect(noEval.current.state.kind).toBe('ready'));
    expect(await noEval.current.pinExpression('w')).toBe('unsupported');
    expect(await noEval.current.pinExpression('   ')).toBe('unsupported');

    const full = heldEvalKernel();
    const { result } = renderHook(() => useVariables(full.kernel, 'idle', true));
    await waitFor(() => expect(result.current.state.kind).toBe('ready'));
    const pins: Promise<PinResult>[] = [];
    act(() => {
      for (let i = 0; i < 12; i++) pins.push(result.current.pinExpression(`e${i}`));
    });
    await waitFor(() => expect(full.held).toHaveLength(12));
    let over!: PinResult;
    await act(async () => {
      over = await result.current.pinExpression('e12');
    });
    expect(over).toBe('limit');
    expect(pinSucceeded(over)).toBe(false);
    await act(async () => {
      for (const release of full.held) release(full.fresh);
      expect(await Promise.all(pins)).toEqual(Array(12).fill('pinned'));
    });
  });
});

// A refresh that lands while a page step loads must not lose the step (#1233).
describe('useVariables page step during a refresh', () => {
  type Held = { start: number; release: () => void };

  // `plan` says, per `variables` request in order, whether to hold it until released.
  // Requests past the end of the plan answer at once.
  // `nested` puts `big` under an expanded `parent`; its fetch is not part of `plan`/`starts`.
  const setup = (nested = false) => {
    const plan: Array<'hold' | 'pass'> = [];
    const starts: number[] = [];
    const held: Held[] = [];
    // An `evaluate` of an expression named here waits for its gate to open.
    const gates = new Map<string, { open: () => void; wait: Promise<void>; hits: number }>();
    const gate = (expression: string) => {
      let open!: () => void;
      const wait = new Promise<void>(r => (open = r));
      const g = { open, wait, hits: 0 };
      gates.set(expression, g);
      return g;
    };
    const body = (start: number) => ({
      content: {
        success: true,
        body: {
          variables: [
            { name: String(start), value: `"p${start}"`, type: 'string', variablesReference: 0 },
          ],
          total: 200,
        },
      },
    });
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        const ok = (b: unknown) => ({
          done: Promise.resolve({ content: { success: true, body: b } }),
        });
        const bigVar = {
          name: 'big',
          value: 'Array(200)',
          type: 'Array',
          variablesReference: 9,
          indexedVariables: 200,
        };
        if (content.command === 'debugInfo') {
          return ok({ supportsVariablePaging: true, supportsPureEvaluate: true });
        }
        if (content.command === 'evaluate') {
          const g = gates.get(String(content.arguments?.expression));
          if (g) {
            g.hits++;
            return {
              done: g.wait.then(() => ({
                content: { success: true, body: { ...bigVar, result: bigVar.value } },
              })),
            };
          }
          return ok({ ...bigVar, result: bigVar.value });
        }
        if (content.command === 'inspectVariables') {
          return ok({
            variables: nested
              ? [{ name: 'parent', value: 'Object', type: 'Object', variablesReference: 7 }]
              : [bigVar],
          });
        }
        if (content.arguments?.variablesReference === 7) return ok({ variables: [bigVar] });
        const start = Number(content.arguments?.start ?? 0);
        starts.push(start);
        if (plan.shift() !== 'hold') return { done: Promise.resolve(body(start)) };
        return {
          done: new Promise(resolve => held.push({ start, release: () => resolve(body(start)) })),
        };
      },
    );
    const kernel = {
      requestDebug,
      info: Promise.resolve({ debugger: true }),
    } as unknown as DebugKernel;
    return { plan, starts, held, gate, kernel };
  };

  const open = async (kernel: DebugKernel, nested = false) => {
    const hook = renderHook(({ status }) => useVariables(kernel, status, true), {
      initialProps: { status: 'idle' },
    });
    await waitFor(() => expect(hook.result.current.state.kind).toBe('ready'));
    const ready = () => {
      if (hook.result.current.state.kind !== 'ready') throw new Error('expected ready');
      return hook.result.current.state;
    };
    const big = () => (nested ? ready().variables[0]!.children![0]! : ready().variables[0]!);
    if (nested) {
      await act(async () => {
        await hook.result.current.toggle(ready().variables[0]!);
      });
    }
    await act(async () => {
      await hook.result.current.toggle(big());
    });
    const refresh = () => {
      hook.rerender({ status: 'busy' });
      hook.rerender({ status: 'idle' });
    };
    return { ...hook, big, ready, refresh };
  };

  it('fetches the requested page when a refresh starts while the page loads', async () => {
    const { plan, starts, held, kernel } = setup();
    const { result, big, refresh } = await open(kernel);
    starts.length = 0;

    plan.push('hold');
    let step!: Promise<void>;
    act(() => {
      step = result.current.setPage(big(), 50);
    });
    expect(held).toHaveLength(1);
    refresh();
    await waitFor(() => expect(big().page?.start).toBe(50));
    // The refresh asked for start 50, not the old start 0.
    expect(starts).toEqual([50, 50]);

    held[0]!.release();
    await act(async () => {
      await step;
    });
    expect(big().children?.[0]?.name).toBe('50');
    expect(big().page?.start).toBe(50);
  });

  it('keeps a page step that commits before a refresh fetch of the old page', async () => {
    const { plan, starts, held, kernel } = setup();
    const { result, big, refresh } = await open(kernel);
    starts.length = 0;

    plan.push('hold');
    refresh();
    await waitFor(() => expect(held).toHaveLength(1));
    expect(held[0]!.start).toBe(0);

    await act(async () => {
      await result.current.setPage(big(), 50);
    });
    expect(big().page?.start).toBe(50);

    held[0]!.release();
    await waitFor(() => expect(starts).toEqual([0, 50, 50]));
    await waitFor(() => expect(big().page?.start).toBe(50));
    expect(big().children?.[0]?.name).toBe('50');
  });

  it('keeps a page step whose reply arrives after the refresh committed', async () => {
    const { plan, starts, held, kernel } = setup();
    const { result, big, refresh } = await open(kernel);
    starts.length = 0;

    plan.push('hold', 'hold');
    refresh();
    await waitFor(() => expect(held).toHaveLength(1));
    let step!: Promise<void>;
    act(() => {
      step = result.current.setPage(big(), 50);
    });
    expect(held).toHaveLength(2);

    // The refresh commits page 0, then asks for page 50 again.
    held[0]!.release();
    await waitFor(() => expect(big().page?.start).toBe(50));
    expect(starts).toEqual([0, 50, 50]);

    // The first page reply is stale and changes nothing.
    held[1]!.release();
    await act(async () => {
      await step;
    });
    expect(big().children?.[0]?.name).toBe('50');
    expect(big().page?.start).toBe(50);
    expect(starts).toEqual([0, 50, 50]);
  });

  it('issues no extra page fetch for a refresh with no page request in flight', async () => {
    const { starts, kernel, ...rest } = setup();
    const { result, big, refresh } = await open(kernel);
    await act(async () => {
      await result.current.setPage(big(), 50);
    });
    starts.length = 0;

    refresh();
    await waitFor(() => expect(starts).toEqual([50]));
    await act(async () => {
      await new Promise(r => setTimeout(r, 300));
    });
    expect(starts).toEqual([50]);
    expect(big().page?.start).toBe(50);
    expect(rest.held).toHaveLength(0);
  });

  const settle = () =>
    act(async () => {
      await new Promise(r => setTimeout(r, 50));
    });

  it('keeps a page step on the eval result tree when a refresh commits first', async () => {
    const { plan, starts, held, kernel } = setup();
    const { result, ready, refresh } = await open(kernel);
    await act(async () => {
      await result.current.evaluate('arr');
    });
    const evalNode = () => {
      const e = ready().evalState;
      if (e?.kind !== 'result') throw new Error('expected eval result');
      return e.node;
    };
    await act(async () => {
      await result.current.toggle(evalNode());
    });
    expect(evalNode().page?.start).toBe(0);
    starts.length = 0;

    plan.push('hold');
    let step!: Promise<void>;
    act(() => {
      step = result.current.setPage(evalNode(), 50);
    });
    expect(held).toHaveLength(1);
    refresh();
    await waitFor(() => expect(starts.length).toBeGreaterThanOrEqual(2));
    await settle();

    held[0]!.release();
    await act(async () => {
      await step;
    });
    await waitFor(() => expect(evalNode().page?.start).toBe(50));
    expect(evalNode().children?.[0]?.name).toBe('50');
  });

  it('keeps a page step on a pinned tree whose refresh fetched the old page', async () => {
    const { plan, held, kernel } = setup();
    const { result, ready, refresh } = await open(kernel);
    await act(async () => {
      await result.current.pinExpression('arr');
    });
    const pinNode = () => ready().pinned![0]!.node!;
    await act(async () => {
      await result.current.toggle(pinNode());
    });
    expect(pinNode().page?.start).toBe(0);

    // The refresh re-fetches `big` (passes), then the pinned tree (held).
    plan.push('pass', 'hold');
    refresh();
    await waitFor(() => expect(held).toHaveLength(1));
    await act(async () => {
      await result.current.setPage(pinNode(), 50);
    });
    expect(pinNode().page?.start).toBe(50);

    held[0]!.release();
    await waitFor(() => expect(pinNode().page?.start).toBe(50));
    await settle();
    expect(pinNode().page?.start).toBe(50);
    expect(pinNode().children?.[0]?.name).toBe('50');
  });

  it('keeps a page size change that lands during the refresh fetch', async () => {
    const { plan, held, kernel } = setup();
    const { result, big, refresh } = await open(kernel);

    plan.push('hold');
    refresh();
    await waitFor(() => expect(held).toHaveLength(1));
    await act(async () => {
      await result.current.setPage(big(), 0, 25);
    });
    expect(big().page?.pageSize).toBe(25);

    held[0]!.release();
    await waitFor(() => expect(big().page?.pageSize).toBe(25));
    await settle();
    expect(big().page?.pageSize).toBe(25);
    expect(big().page?.start).toBe(0);
  });

  it('re-requests the page of a paged child under an expanded parent', async () => {
    const { plan, held, kernel } = setup(true);
    const { result, big, refresh } = await open(kernel, true);

    plan.push('hold');
    refresh();
    await waitFor(() => expect(held).toHaveLength(1));
    await act(async () => {
      await result.current.setPage(big(), 50);
    });
    expect(big().page?.start).toBe(50);

    held[0]!.release();
    await waitFor(() => expect(big().page?.start).toBe(50));
    await settle();
    expect(big().page?.start).toBe(50);
    expect(big().children?.[0]?.name).toBe('50');
  });
  // A node expanded for the first time while a refresh loads: the commit drops
  // its page load and the refresh did not fetch it (#1352).
  describe('first expand during a refresh (#1352)', () => {
    const openUnexpanded = async (kernel: DebugKernel) => {
      const hook = renderHook(({ status }) => useVariables(kernel, status, true), {
        initialProps: { status: 'idle' },
      });
      await waitFor(() => expect(hook.result.current.state.kind).toBe('ready'));
      const ready = () => {
        if (hook.result.current.state.kind !== 'ready') throw new Error('expected ready');
        return hook.result.current.state;
      };
      const refresh = () => {
        hook.rerender({ status: 'busy' });
        hook.rerender({ status: 'idle' });
      };
      return { ...hook, ready, refresh };
    };

    it('loads a main tree node first expanded during the refresh', async () => {
      const { plan, starts, held, gate, kernel } = setup();
      const { result, ready, refresh } = await openUnexpanded(kernel);
      await act(async () => {
        await result.current.pinExpression('arr');
      });
      const g = gate('arr');
      refresh();
      await waitFor(() => expect(g.hits).toBe(1));

      plan.push('hold');
      let step!: Promise<void>;
      act(() => {
        step = result.current.toggle(ready().variables[0]!);
      });
      expect(held).toHaveLength(1);
      g.open();
      await waitFor(() => expect(starts).toEqual([0, 0]));
      await waitFor(() => expect(ready().variables[0]!.children?.[0]?.name).toBe('0'));

      held[0]!.release();
      await act(async () => {
        await step;
      });
      await settle();
      expect(ready().variables[0]!.children?.[0]?.name).toBe('0');
      expect(starts).toEqual([0, 0]);
    });

    it('loads a pinned tree node first expanded during the refresh', async () => {
      const { plan, starts, held, gate, kernel } = setup();
      const { result, ready, refresh } = await openUnexpanded(kernel);
      await act(async () => {
        await result.current.pinExpression('arr');
        await result.current.pinExpression('arr2');
      });
      // The first pin is filled before the second one's evaluate is held.
      const g = gate('arr2');
      refresh();
      await waitFor(() => expect(g.hits).toBe(1));

      plan.push('hold');
      let step!: Promise<void>;
      act(() => {
        step = result.current.toggle(ready().pinned![0]!.node!);
      });
      expect(held).toHaveLength(1);
      g.open();
      await waitFor(() => expect(starts).toEqual([0, 0]));
      await waitFor(() => expect(ready().pinned![0]!.node!.children?.[0]?.name).toBe('0'));

      held[0]!.release();
      await act(async () => {
        await step;
      });
      await settle();
      expect(ready().pinned![0]!.node!.children?.[0]?.name).toBe('0');
      expect(starts).toEqual([0, 0]);
    });

    it('loads an eval result first expanded during the refresh', async () => {
      const { plan, starts, held, gate, kernel } = setup();
      const { result, ready, refresh } = await openUnexpanded(kernel);
      await act(async () => {
        await result.current.pinExpression('pinned');
        await result.current.evaluate('arr');
      });
      const evalNode = () => {
        const e = ready().evalState;
        if (e?.kind !== 'result') throw new Error('expected eval result');
        return e.node;
      };
      const g = gate('pinned');
      refresh();
      await waitFor(() => expect(g.hits).toBe(1));

      plan.push('hold');
      let step!: Promise<void>;
      act(() => {
        step = result.current.toggle(evalNode());
      });
      expect(held).toHaveLength(1);
      g.open();
      await waitFor(() => expect(starts).toEqual([0, 0]));
      await waitFor(() => expect(evalNode().children?.[0]?.name).toBe('0'));

      held[0]!.release();
      await act(async () => {
        await step;
      });
      await settle();
      expect(evalNode().children?.[0]?.name).toBe('0');
      expect(starts).toEqual([0, 0]);
    });

    it('reloads a re-expanded node at its recorded page', async () => {
      const { plan, starts, held, gate, kernel } = setup();
      const { result, ready, refresh } = await openUnexpanded(kernel);
      await act(async () => {
        await result.current.pinExpression('arr');
        await result.current.pinExpression('arr2');
      });
      const node = () => ready().pinned![0]!.node!;
      await act(async () => {
        await result.current.toggle(node());
      });
      await act(async () => {
        await result.current.setPage(node(), 50);
      });
      expect(node().children?.[0]?.name).toBe('50');
      // Collapsed: no children, but the page stays recorded.
      await act(async () => {
        await result.current.toggle(node());
      });
      refresh();
      await waitFor(() => expect(node().children).toBeUndefined());
      await settle();

      const g = gate('arr2');
      refresh();
      await waitFor(() => expect(g.hits).toBe(1));
      starts.length = 0;
      plan.push('hold');
      let step!: Promise<void>;
      act(() => {
        step = result.current.toggle(node());
      });
      expect(held).toHaveLength(1);
      g.open();
      await waitFor(() => expect(starts).toEqual([50, 50]));
      await waitFor(() => expect(node().children?.[0]?.name).toBe('50'));

      held[0]!.release();
      await act(async () => {
        await step;
      });
      await settle();
      expect(node().children?.[0]?.name).toBe('50');
      expect(starts).toEqual([50, 50]);
    });

    it('does not load a node collapsed again before the refresh commits', async () => {
      const { plan, starts, held, gate, kernel } = setup();
      const { result, ready, refresh } = await openUnexpanded(kernel);
      await act(async () => {
        await result.current.pinExpression('arr');
      });
      const g = gate('arr');
      refresh();
      await waitFor(() => expect(g.hits).toBe(1));

      plan.push('hold');
      act(() => {
        void result.current.toggle(ready().variables[0]!);
      });
      expect(held).toHaveLength(1);
      await act(async () => {
        await result.current.toggle(ready().variables[0]!);
      });
      g.open();
      await settle();
      held[0]!.release();
      await settle();
      expect(starts).toEqual([0]);
      expect(ready().variables[0]!.children).toBeUndefined();
    });
  });
});

describe('useVariables Expand All and Collapse All (#1195)', () => {
  type V = { name: string; ref?: number };
  const variable = (v: V) => ({
    name: v.name,
    value: v.ref ? '{…}' : '1',
    type: v.ref ? 'object' : 'number',
    variablesReference: v.ref ?? 0,
  });

  // A kernel whose containers are `children[ref]`. `fetched` lists the
  // `variables` requests in order; `holdNext(ref)` stalls the next one until
  // released; it answers with the same members as an unheld one, so a walk that
  // went on after the release would have more to fetch and open.
  const treeKernel = (
    roots: V[],
    children: Record<number, V[]>,
    evals: Record<string, V & { ref: number }> = {},
  ) => {
    const fetched: number[] = [];
    let inflight = 0;
    let maxInflight = 0;
    const held = new Map<number, { release: () => void; wait: Promise<void> }>();
    const requestDebug = vi.fn(
      (content: { command: string; arguments?: Record<string, unknown> }) => {
        const reply = (body: unknown) => ({
          done: Promise.resolve({ content: { success: true, body } }),
        });
        if (content.command === 'debugInfo') return reply({ supportsPureEvaluate: true });
        if (content.command === 'inspectVariables') {
          return reply({ variables: roots.map(variable) });
        }
        if (content.command === 'evaluate') {
          const hit = evals[String(content.arguments?.expression)];
          return reply({
            result: '{…}',
            type: 'object',
            variablesReference: hit?.ref ?? 0,
          });
        }
        const ref = Number(content.arguments?.variablesReference);
        fetched.push(ref);
        const hold = held.get(ref);
        held.delete(ref);
        const members = children[ref] ?? [];
        inflight++;
        maxInflight = Math.max(maxInflight, inflight);
        const answer = { content: { success: true, body: { variables: members.map(variable) } } };
        return {
          done: (hold ? hold.wait : Promise.resolve()).then(() => {
            inflight--;
            return answer;
          }),
        };
      },
    );
    const holdNext = (ref: number) => {
      let release!: () => void;
      const wait = new Promise<void>(r => (release = r));
      held.set(ref, { release, wait });
      return release;
    };
    return {
      kernel: { requestDebug, info: Promise.resolve({ debugger: true }) } as unknown as DebugKernel,
      roots,
      fetched,
      holdNext,
      maxInflight: () => maxInflight,
    };
  };

  const open = async (kernel: DebugKernel) => {
    const hook = renderHook(({ k, status }) => useVariables(k, status, true), {
      initialProps: { k: kernel, status: 'idle' },
    });
    await waitFor(() => expect(hook.result.current.state.kind).toBe('ready'));
    const vars = () => {
      const state = hook.result.current.state;
      if (state.kind !== 'ready') throw new Error('expected ready');
      return state.variables;
    };
    const at = (...path: string[]) => nodeAt(vars(), path);
    const isOpen = (...path: string[]) => {
      const node = at(...path);
      return !!node && hook.result.current.expanded(node);
    };
    return { ...hook, vars, at, isOpen };
  };

  // a (1) > b (2) > c (3) > d (4) > e (5): d is 3 levels below the shown row a.
  const chain = (): [V[], Record<number, V[]>] => [
    [{ name: 'a', ref: 1 }, { name: 'n' }],
    {
      1: [{ name: 'b', ref: 2 }],
      2: [{ name: 'c', ref: 3 }],
      3: [{ name: 'd', ref: 4 }],
      4: [{ name: 'e', ref: 5 }],
    },
  ];

  it('expands shown rows and descendants to the depth cap, not past it (row 1)', async () => {
    expect(EXPAND_ALL_DEPTH).toBe(3);
    const t = treeKernel(...chain());
    const { result, at, isOpen } = await open(t.kernel);
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([1, 2, 3]);
    expect(isOpen('a')).toBe(true);
    expect(isOpen('a', 'b')).toBe(true);
    expect(isOpen('a', 'b', 'c')).toBe(true);
    // Row d is visible (3 levels below a) but not expanded, and its children weren't asked for.
    expect(at('a', 'b', 'c')?.children?.map(c => c.name)).toEqual(['d']);
    expect(isOpen('a', 'b', 'c', 'd')).toBe(false);
    expect(at('a', 'b', 'c', 'd')?.children).toBeUndefined();
    expect(result.current.expandingAll).toBe(false);
  });

  it('fetches at most 100 containers a press, continues on the next, never twice (row 2)', async () => {
    expect(EXPAND_ALL_BUDGET).toBe(100);
    const roots = Array.from({ length: 120 }, (_, i) => ({
      name: `v${String(i).padStart(3, '0')}`,
      ref: 100 + i,
    }));
    const t = treeKernel(roots, {});
    const { result, isOpen } = await open(t.kernel);
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toHaveLength(100);
    expect(new Set(t.fetched).size).toBe(100);
    expect(isOpen('v099')).toBe(true);
    expect(isOpen('v100')).toBe(false);

    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toHaveLength(120);
    expect(new Set(t.fetched).size).toBe(120);
    expect(isOpen('v119')).toBe(true);
    // One container at a time.
    expect(t.maxInflight()).toBe(1);
  });

  it('expands only filtered-in rows at Globals, and only the focused collection when focused (row 3)', async () => {
    const t = treeKernel(
      [
        { name: 'keepA', ref: 1 },
        { name: 'other', ref: 2 },
      ],
      { 1: [{ name: 'k', ref: 11 }], 2: [{ name: 'o', ref: 21 }], 11: [], 21: [] },
    );
    const { result, at, isOpen } = await open(t.kernel);
    act(() => result.current.setRootFilter('keep'));
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([1, 11]);
    expect(isOpen('other')).toBe(false);

    // Focused on other: its children and below, not keepA's tree again.
    act(() => result.current.setRootFilter(''));
    act(() => result.current.collapseAll());
    t.fetched.length = 0;
    await act(async () => {
      await result.current.focus(['other'], at('other'));
    });
    expect(t.fetched).toEqual([2]);
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([2, 21]);
    expect(isOpen('other', 'o')).toBe(true);
    expect(isOpen('keepA')).toBe(false);
  });

  it('expands pinned watch roots, not the eval result (row 4)', async () => {
    const t = treeKernel(
      [{ name: 'x' }],
      { 20: [{ name: 'p', ref: 21 }], 21: [], 30: [{ name: 'q', ref: 31 }], 31: [] },
      { watched: { name: 'watched', ref: 20 }, probe: { name: 'probe', ref: 30 } },
    );
    const { result } = await open(t.kernel);
    await act(async () => {
      await result.current.pinExpression('watched');
    });
    await act(async () => {
      await result.current.evaluate('probe');
    });
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([20, 21]);
    const state = result.current.state;
    if (state.kind !== 'ready') throw new Error('expected ready');
    expect(result.current.expanded(state.pinned![0]!.node!)).toBe(true);
    expect(
      state.evalState?.kind === 'result' && result.current.expanded(state.evalState.node),
    ).toBe(false);
  });

  it('Collapse All clears main and pinned expansions, not the eval result’s (row 5)', async () => {
    const t = treeKernel(
      [{ name: 'a', ref: 1 }],
      { 1: [{ name: 'b' }], 20: [{ name: 'p' }], 30: [{ name: 'q' }] },
      { watched: { name: 'watched', ref: 20 }, probe: { name: 'probe', ref: 30 } },
    );
    const { result, at, isOpen } = await open(t.kernel);
    await act(async () => {
      await result.current.pinExpression('watched');
      await result.current.evaluate('probe');
    });
    const readyState = () => {
      const state = result.current.state;
      if (state.kind !== 'ready') throw new Error('expected ready');
      return state;
    };
    const evalNode = () => {
      const evalState = readyState().evalState;
      if (evalState?.kind !== 'result') throw new Error('expected an eval result');
      return evalState.node;
    };
    await act(async () => {
      await result.current.toggle(at('a')!);
      await result.current.toggle(readyState().pinned![0]!.node!);
      await result.current.toggle(evalNode());
    });
    expect(isOpen('a')).toBe(true);
    expect(result.current.expanded(readyState().pinned![0]!.node!)).toBe(true);
    expect(result.current.expanded(evalNode())).toBe(true);

    act(() => result.current.collapseAll());
    expect(isOpen('a')).toBe(false);
    expect(result.current.expanded(readyState().pinned![0]!.node!)).toBe(false);
    expect(result.current.expanded(evalNode())).toBe(true);
    expect(readyState().focusPath).toEqual([]);
  });

  describe('stale runs (row 6)', () => {
    const settle = () =>
      act(async () => {
        await new Promise(r => setTimeout(r, 50));
      });

    // Whether `path` is expanded, even if no row shows it (the row may not exist).
    const keyOpen = (
      result: { current: { expanded: (n: VariableNode) => boolean } },
      ...path: string[]
    ) => result.current.expanded({ name: path.at(-1)!, path } as VariableNode);

    const startRun = async () => {
      const t = treeKernel(...chain());
      const opened = await open(t.kernel);
      const release = t.holdNext(2);
      let run!: Promise<void>;
      act(() => {
        run = opened.result.current.expandAll();
      });
      await waitFor(() => expect(t.fetched).toEqual([1, 2]));
      expect(opened.result.current.expandingAll).toBe(true);
      return { t, ...opened, release, run: () => run };
    };

    // #1431: a refresh landing mid-run resumes the walk on the committed tree. Here
    // `a` and `a/b` are already open when the refresh starts and the held fetch of
    // `a/b` is cut off by the commit, so the committed tree has no children for
    // `a/b` (the e2e race, where the refresh's fill ran before they were open): the
    // resumed walk fills it.
    it('a refresh mid-run drops the late reply and resumes the walk on the new tree', async () => {
      const { t, result, at, isOpen, release, run } = await startRun();
      await act(async () => {
        await result.current.refresh();
      });
      await waitFor(() => expect(result.current.expandingAll).toBe(false));
      await waitFor(() => expect(isOpen('a', 'b', 'c')).toBe(true));
      // The resumed walk reached the depth cap, as an undisturbed run does (row 1).
      expect(at('a', 'b')?.children?.map(c => c.name)).toEqual(['c']);
      expect(at('a', 'b', 'c')?.children?.map(c => c.name)).toEqual(['d']);
      expect(isOpen('a')).toBe(true);
      expect(isOpen('a', 'b')).toBe(true);
      expect(isOpen('a', 'b', 'c', 'd')).toBe(false);
      expect(t.fetched).not.toContain(4);
      const before = t.fetched.length;
      await act(async () => {
        release();
        await run();
      });
      await settle();
      // The old run's late reply is dropped: it adds no fetch and doesn't restart the flag.
      expect(t.fetched).toHaveLength(before);
      expect(isOpen('a', 'b', 'c', 'd')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
    });

    it('a resumed walk leaves a row the person closed shut (#1431)', async () => {
      const { t, result, at, isOpen, release, run } = await startRun();
      await act(async () => {
        await result.current.toggle(at('a')!);
      });
      expect(isOpen('a')).toBe(false);
      await act(async () => {
        await result.current.refresh();
      });
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(isOpen('a')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
      // The walk did not go below the shut row.
      expect(t.fetched).not.toContain(3);
    });

    // The budget is per press: a refresh mid-run does not give the press another 100.
    // `fetched` also holds load()'s refill of rows that are already open, but those
    // are containers the walk fetched earlier, so the count of distinct refs is the
    // count of containers the walk opened.
    it('a refresh mid-run does not raise a press past the budget (#1431)', async () => {
      const roots = Array.from({ length: 120 }, (_, i) => ({
        name: `v${String(i).padStart(3, '0')}`,
        ref: 100 + i,
      }));
      const t = treeKernel(roots, {});
      const { result, isOpen } = await open(t.kernel);
      const release = t.holdNext(150);
      let run!: Promise<void>;
      act(() => {
        run = result.current.expandAll();
      });
      await waitFor(() => expect(t.fetched).toContain(150));
      await act(async () => {
        await result.current.refresh();
      });
      await act(async () => {
        release();
        await run;
      });
      await waitFor(() => expect(result.current.expandingAll).toBe(false));
      await settle();
      expect(new Set(t.fetched).size).toBe(EXPAND_ALL_BUDGET);
      expect(isOpen('v099')).toBe(true);
      expect(isOpen('v100')).toBe(false);
    });

    // A finished or stopped run must not resume at a later refresh. A root that
    // appears after the press is what a resumed walk would open and fetch.
    const stopsResume = async (
      stop: (h: Awaited<ReturnType<typeof startRun>>) => Promise<void>,
    ) => {
      const h = await startRun();
      await stop(h);
      expect(h.result.current.expandingAll).toBe(false);
      h.t.roots.push({ name: 'z', ref: 99 });
      await act(async () => {
        await h.result.current.refresh();
      });
      await act(async () => {
        h.release();
        await h.run();
      });
      await settle();
      expect(h.t.fetched).not.toContain(99);
      expect(h.isOpen('z')).toBe(false);
      expect(h.result.current.expandingAll).toBe(false);
      return h;
    };

    it('Collapse All mid-run, then a refresh: no resume (#1431)', async () => {
      const h = await stopsResume(async ({ result }) => {
        act(() => result.current.collapseAll());
      });
      expect(h.isOpen('a')).toBe(false);
    });

    it('a focus change mid-run, then a refresh: no resume (#1431)', async () => {
      const h = await stopsResume(async ({ result, at }) => {
        await act(async () => {
          await result.current.focus(['a'], at('a'));
        });
      });
      expect(h.t.fetched).not.toContain(3);
    });

    // A refresh that begins while the walk runs and a stop that lands before it
    // commits: the commit does not resume the walk, though the run was going when
    // the load began.
    const stopsDuringLoad = async (
      stop: (h: Awaited<ReturnType<typeof startRun>>) => Promise<void>,
    ) => {
      const h = await startRun();
      h.t.roots.push({ name: 'z', ref: 99 });
      await act(async () => {
        const r = h.result.current.refresh();
        await stop(h);
        await r;
      });
      await act(async () => {
        h.release();
        await h.run();
      });
      await settle();
      expect(h.t.fetched).not.toContain(99);
      expect(h.isOpen('z')).toBe(false);
      expect(h.result.current.expandingAll).toBe(false);
      return h;
    };

    it('a refresh mid-run, Collapse All before it commits: no resume (#1431)', async () => {
      const h = await stopsDuringLoad(async ({ result }) => {
        result.current.collapseAll();
      });
      expect(h.isOpen('a')).toBe(false);
    });

    it('a refresh mid-run, a focus change before it commits: no resume (#1431)', async () => {
      const h = await stopsDuringLoad(async ({ result, at }) => {
        await result.current.focus(['a'], at('a'));
      });
      expect(h.t.fetched).not.toContain(3);
    });

    it('a finished run, a closed row, then a refresh: it stays shut, no walk fetches (#1431)', async () => {
      const t = treeKernel(...chain());
      const { result, at, isOpen } = await open(t.kernel);
      await act(async () => {
        await result.current.expandAll();
      });
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        await result.current.toggle(at('a', 'b')!);
      });
      expect(isOpen('a', 'b')).toBe(false);
      // A root that appears after the press is what a resumed walk would open.
      t.roots.push({ name: 'z', ref: 99 });
      const before = t.fetched.length;
      await act(async () => {
        await result.current.refresh();
      });
      await settle();
      expect(isOpen('a', 'b')).toBe(false);
      expect(isOpen('z')).toBe(false);
      expect(isOpen('a')).toBe(true);
      expect(result.current.expandingAll).toBe(false);
      // load() refills only rows that are open; the walk would have fetched more.
      expect(t.fetched.slice(before).every(ref => ref === 1)).toBe(true);
    });

    // The e2e race that remained (#1431): a refresh whose fill passed `a` before the
    // press commits after the run ended, and the run's fetch of `a` used a reference
    // the refresh made stale, so it got no members. The commit lacks `a`'s children
    // and nothing walks on, unless the refresh resumes the press.
    // `collapseFirst` presses Collapse All while the refresh is held, before the
    // press. `holdPress` holds the press at `y` and commits the refresh while it runs.
    // `fillers` adds that many containers after `y`, to spend the press's budget.
    const lateCommit = async (
      stopAfterRun: boolean,
      { collapseFirst = false, holdPress = false, fillers = 0 } = {},
    ) => {
      const roots: V[] = [
        { name: 'a', ref: 1 },
        { name: 'm', ref: 7 },
        { name: 'y', ref: 98 },
        ...Array.from({ length: fillers }, (_, i) => ({ name: `f${i}`, ref: 200 + i })),
      ];
      const t = treeKernel(roots, { ...chain()[1], 7: [], 98: [] });
      const { result, at, isOpen } = await open(t.kernel);
      await act(async () => {
        await result.current.toggle(at('m')!);
      });
      const original = t.kernel.requestDebug.bind(t.kernel);
      let stale = true;
      (t.kernel as unknown as { requestDebug: unknown }).requestDebug = (c: {
        command: string;
        arguments?: { variablesReference?: number };
      }) => {
        if (c.command === 'variables' && c.arguments?.variablesReference === 1 && stale) {
          stale = false;
          return { done: Promise.resolve({ content: { success: true, body: { variables: [] } } }) };
        }
        return (original as (c: unknown) => unknown)(c);
      };
      // `z` is new to the refresh, so the press never walked it: a resumed walk would.
      if (!fillers) roots.push({ name: 'z', ref: 99 });
      // The refresh fills `m` (open) after it passed `a` (shut), and is held there.
      const release = t.holdNext(7);
      let refresh!: Promise<void>;
      act(() => {
        refresh = result.current.refresh();
      });
      await waitFor(() => expect(t.fetched.filter(ref => ref === 7)).toHaveLength(2));
      if (collapseFirst) act(() => result.current.collapseAll());
      const releasePress = holdPress ? t.holdNext(98) : () => {};
      let press!: Promise<void>;
      await act(async () => {
        press = result.current.expandAll();
        if (!holdPress) await press;
      });
      if (holdPress) {
        await waitFor(() => expect(t.fetched).toContain(98));
        expect(result.current.expandingAll).toBe(true);
      } else {
        expect(result.current.expandingAll).toBe(false);
      }
      if (stopAfterRun) act(() => result.current.collapseAll());
      const before = t.fetched.length;
      await act(async () => {
        release();
        await refresh;
      });
      await act(async () => {
        releasePress();
        await press;
      });
      await waitFor(() => expect(result.current.expandingAll).toBe(false));
      await settle();
      return { t, result, at, isOpen, before };
    };

    it('a refresh that began before the press and commits after the run resumes it (#1431)', async () => {
      const { result, isOpen } = await lateCommit(false);
      expect(isOpen('a')).toBe(true);
      expect(isOpen('a', 'b')).toBe(true);
      expect(isOpen('a', 'b', 'c')).toBe(true);
      expect(result.current.expandingAll).toBe(false);
    });

    // The same race when the run began first: the refresh starts while the walk is
    // held at `a`, fills `a` (open) but not `b`, and commits after the run ended.
    it('a refresh that began during the run and commits after it ended resumes it (#1431)', async () => {
      const roots: V[] = [
        { name: 'a', ref: 1 },
        { name: 'm', ref: 7 },
      ];
      const t = treeKernel(roots, { ...chain()[1], 7: [] });
      const { result, at, isOpen } = await open(t.kernel);
      await act(async () => {
        await result.current.toggle(at('m')!);
      });
      const releaseWalk = t.holdNext(1);
      let run!: Promise<void>;
      act(() => {
        run = result.current.expandAll();
      });
      await waitFor(() => expect(t.fetched.filter(ref => ref === 1)).toHaveLength(1));
      const releaseRefresh = t.holdNext(7);
      let refresh!: Promise<void>;
      act(() => {
        refresh = result.current.refresh();
      });
      await waitFor(() => expect(t.fetched.filter(ref => ref === 7)).toHaveLength(2));
      await act(async () => {
        releaseWalk();
        await run;
      });
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        releaseRefresh();
        await refresh;
      });
      await waitFor(() => expect(result.current.expandingAll).toBe(false));
      await settle();
      expect(isOpen('a', 'b', 'c')).toBe(true);
      expect(at('a', 'b', 'c')?.children?.map(c => c.name)).toEqual(['d']);
    });

    // Collapse All while the refresh loads stops the run that was going, but a press
    // after it is a new one: the refresh that commits after that press ended still
    // resumes it, as its fetches used references the refresh made stale.
    it('Collapse All during the refresh, then a press that ends first: the commit resumes it (#1431)', async () => {
      const { result, isOpen } = await lateCommit(false, { collapseFirst: true });
      expect(isOpen('a')).toBe(true);
      expect(isOpen('a', 'b')).toBe(true);
      expect(isOpen('a', 'b', 'c')).toBe(true);
      expect(result.current.expandingAll).toBe(false);
    });

    // The refresh commits while that later press is still running: the walk resumes
    // on the committed tree and finishes it.
    it('Collapse All during the refresh, then a press the commit lands in: the walk finishes (#1431)', async () => {
      const { result, isOpen } = await lateCommit(false, { collapseFirst: true, holdPress: true });
      expect(isOpen('a')).toBe(true);
      expect(isOpen('a', 'b')).toBe(true);
      expect(isOpen('a', 'b', 'c')).toBe(true);
      expect(result.current.expandingAll).toBe(false);
    });

    // Each press starts afresh: a row closed after one press opens at the next.
    it('a new press opens a row the last press walked and the person closed (#1431)', async () => {
      const t = treeKernel(...chain());
      const { result, at, isOpen } = await open(t.kernel);
      await act(async () => {
        await result.current.expandAll();
      });
      await act(async () => {
        await result.current.toggle(at('a')!);
      });
      expect(isOpen('a')).toBe(false);
      await act(async () => {
        await result.current.expandAll();
      });
      expect(isOpen('a')).toBe(true);
      expect(isOpen('a', 'b', 'c')).toBe(true);
    });

    // The budget counts distinct containers a press fetched, so the resume's refetch
    // of `a` (the press fetched it already) is free. The press fetches `a`, `y` and
    // 96 fillers (98); the resume then refetches `a` and needs `b` and `c`: 100 in
    // all. The next test pins the free refetch once the budget is spent.
    it('a resume refetches a row the press walked at no cost to the budget (#1431)', async () => {
      const { t, result, isOpen } = await lateCommit(false, { fillers: 96 });
      expect(isOpen('a', 'b', 'c')).toBe(true);
      expect(isOpen('a', 'b', 'c', 'd')).toBe(false);
      expect(new Set(t.fetched.filter(ref => ref !== 7)).size).toBe(EXPAND_ALL_BUDGET);
      expect(result.current.expandingAll).toBe(false);
    });

    // The press spends the whole budget (`a`, `y` and 98 fillers), then the refresh
    // commits with `a` shut. The resume must still refetch `a`, which the press
    // fetched already, or `a` stays open with no children.
    it('a resume refetches a walked row after the press spent the budget (#1431)', async () => {
      const { t, result, at, isOpen } = await lateCommit(false, { fillers: 98 });
      expect(t.fetched.filter(ref => ref === 1)).toHaveLength(2);
      expect(isOpen('a')).toBe(true);
      expect(at('a')?.children?.map(c => c.name)).toEqual(['b']);
      expect(isOpen('a', 'b')).toBe(false);
      expect(new Set(t.fetched.filter(ref => ref !== 7)).size).toBe(EXPAND_ALL_BUDGET);
      expect(result.current.expandingAll).toBe(false);
    });

    it('Collapse All after the run stops that refresh from resuming it (#1431)', async () => {
      const { t, result, isOpen, before } = await lateCommit(true);
      expect(isOpen('a')).toBe(false);
      expect(isOpen('z')).toBe(false);
      // After Collapse All nothing is fetched: a resumed walk would fetch a, b, c and z.
      expect(t.fetched.slice(before)).toEqual([]);
      expect(result.current.expandingAll).toBe(false);
    });

    it('an error commit mid-run does not resume the walk', async () => {
      const { t, result, release, run } = await startRun();
      const original = t.kernel.requestDebug.bind(t.kernel);
      (t.kernel as unknown as { requestDebug: unknown }).requestDebug = (c: { command: string }) =>
        c.command === 'inspectVariables'
          ? { done: Promise.reject(new Error('boom')) }
          : (original as (c: unknown) => unknown)(c);
      await act(async () => {
        await result.current.refresh();
      });
      expect(result.current.state.kind).toBe('error');
      expect(result.current.expandingAll).toBe(false);
      const before = t.fetched.length;
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(t.fetched).toHaveLength(before);
      expect(result.current.expandingAll).toBe(false);
    });

    it('a kernel change mid-run drops the late reply', async () => {
      const { t, result, rerender, release, run } = await startRun();
      const other = treeKernel([{ name: 'z' }], {});
      await act(async () => {
        rerender({ k: other.kernel, status: 'idle' });
      });
      await waitFor(() =>
        expect(result.current.state).toMatchObject({ kind: 'ready', variables: [{ name: 'z' }] }),
      );
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(t.fetched).toEqual([1, 2]);
      expect(other.fetched).toEqual([]);
      expect(keyOpen(result, 'a')).toBe(false);
      expect(keyOpen(result, 'a', 'b')).toBe(false);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
      expect(result.current.state).toMatchObject({ variables: [{ name: 'z' }] });
    });

    it('a kernel change clears the flag at once, before the new kernel has loaded', async () => {
      const { result, rerender } = await startRun();
      // The new kernel never answers, so no load commit can clear the flag.
      const stalled = {
        requestDebug: vi.fn(() => ({ done: new Promise(() => undefined) })),
        info: Promise.resolve({ debugger: true }),
      } as unknown as DebugKernel;
      await act(async () => {
        rerender({ k: stalled, status: 'idle' });
      });
      expect(result.current.expandingAll).toBe(false);
      // Still the old rows: the new kernel's load hasn't committed.
      expect(result.current.state).toMatchObject({ variables: [{ name: 'a' }, { name: 'n' }] });
    });

    it('Collapse All mid-run stops the walk', async () => {
      const { t, result, isOpen, release, run } = await startRun();
      act(() => result.current.collapseAll());
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(t.fetched).toEqual([1, 2]);
      expect(isOpen('a')).toBe(false);
      expect(isOpen('a', 'b')).toBe(false);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
    });

    it('a focus change mid-run stops the walk', async () => {
      const { t, result, at, release, run } = await startRun();
      await act(async () => {
        await result.current.focus(['a'], at('a'));
      });
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(t.fetched).toEqual([1, 2]);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
    });

    it.each([
      ['a root filter', (r: ReturnType<typeof useVariables>) => r.setRootFilter('a')],
      ['a root sort', (r: ReturnType<typeof useVariables>) => r.setRootSort('name-desc')],
      ['a collection filter', (r: ReturnType<typeof useVariables>) => r.setCollectionFilter('c')],
      [
        'a collection sort',
        (r: ReturnType<typeof useVariables>) => r.setCollectionSort('key', 'desc'),
      ],
      ['hiding functions', (r: ReturnType<typeof useVariables>) => r.setHideFunctions(false)],
    ])('%s mid-run stops the walk', async (_name, change) => {
      const { t, result, release, run } = await startRun();
      act(() => change(result.current));
      expect(result.current.expandingAll).toBe(false);
      await act(async () => {
        release();
        await run();
      });
      await settle();
      expect(t.fetched).toEqual([1, 2]);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(false);
      expect(result.current.expandingAll).toBe(false);
    });

    it('a new press supersedes the old run, whose end doesn’t clear the flag', async () => {
      const { t, result, release, run } = await startRun();
      // The second run asks for b's members again and waits for them.
      const releaseSecond = t.holdNext(2);
      let second!: Promise<void>;
      act(() => {
        second = result.current.expandAll();
      });
      await waitFor(() => expect(t.fetched).toEqual([1, 2, 2]));
      await act(async () => {
        release();
        await run();
      });
      await settle();
      // The first run, released, adds no key and asks for nothing; the second still waits.
      expect(t.fetched).toEqual([1, 2, 2]);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(false);
      expect(result.current.expandingAll).toBe(true);
      await act(async () => {
        releaseSecond();
        await second;
      });
      expect(t.fetched).toEqual([1, 2, 2, 3]);
      expect(keyOpen(result, 'a', 'b', 'c')).toBe(true);
      expect(result.current.expandingAll).toBe(false);
    });
  });

  it('keeps the rows open across an idle refresh (row 7)', async () => {
    const t = treeKernel(...chain());
    const { result, rerender, at, isOpen } = await open(t.kernel);
    await act(async () => {
      await result.current.expandAll();
    });
    rerender({ k: t.kernel, status: 'busy' });
    rerender({ k: t.kernel, status: 'idle' });
    await waitFor(() => expect(t.fetched.length).toBeGreaterThan(3));
    await waitFor(() => expect(at('a', 'b', 'c')?.children?.[0]?.name).toBe('d'));
    expect(isOpen('a')).toBe(true);
    expect(isOpen('a', 'b')).toBe(true);
    expect(isOpen('a', 'b', 'c')).toBe(true);
  });

  it('an idle refresh with no Expand All running does not start one (#1431)', async () => {
    const t = treeKernel(...chain());
    const { result, rerender, at } = await open(t.kernel);
    await act(async () => {
      await result.current.toggle(at('a')!);
    });
    expect(t.fetched).toEqual([1]);
    rerender({ k: t.kernel, status: 'busy' });
    rerender({ k: t.kernel, status: 'idle' });
    await waitFor(() => expect(at('a')?.children?.[0]?.name).toBe('b'));
    await act(async () => {
      await new Promise(r => setTimeout(r, 50));
    });
    expect(result.current.expandingAll).toBe(false);
    // At most a's own refill; no walk went on to b.
    expect(t.fetched.every(ref => ref === 1)).toBe(true);
  });

  it('costs no fetch for a node already loaded (row 8)', async () => {
    const t = treeKernel(...chain());
    const { result, at, isOpen } = await open(t.kernel);
    await act(async () => {
      await result.current.toggle(at('a')!);
    });
    expect(t.fetched).toEqual([1]);
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([1, 2, 3]);
    await act(async () => {
      await result.current.expandAll();
    });
    expect(t.fetched).toEqual([1, 2, 3]);
    expect(isOpen('a', 'b', 'c')).toBe(true);
  });
});
