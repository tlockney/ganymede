import { act, renderHook, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { debugKernel } from '../test/debug-kernel';
import type { DebugKernel } from './variables';
import { useVariables } from './useVariables';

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
});
