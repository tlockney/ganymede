import { act, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { VariablesPanel } from './VariablesPanel';
import { debugKernel } from '../test/debug-kernel';
import type { DebugKernel } from '../lib/variables';

// `useVariables` is replaced by a hook that returns fixed rows and one fixed `snapshot` ref.
// The real hook bumps `snapshot` in an effect when the kernel changes, which would make the
// panel's own kernel checks (the cache key, `kernelRef`) redundant in every other test; here a
// kernel change has no bump, so each check has to hold by itself (#1336).
vi.mock('../lib/useVariables', async importActual => {
  const actual = await importActual<typeof import('../lib/useVariables')>();
  const snapshot = { current: 0 };
  const state = {
    kind: 'ready' as const,
    focusPath: [] as string[],
    capabilities: { paging: false, filter: false, sort: false, pureEvaluate: false },
    variables: [
      {
        name: 'arr',
        value: 'Array(4)',
        type: 'Array',
        variablesReference: 5,
        evaluateName: 'arr',
        path: ['arr'],
      },
    ],
  };
  const noop = () => {};
  const hook = {
    state,
    expanded: () => false,
    history: [] as string[],
    toggle: noop,
    setPage: noop,
    focus: noop,
    setRootFilter: noop,
    setRootSort: noop,
    setHideFunctions: noop,
    setCollectionFilter: noop,
    setCollectionSort: noop,
    evaluate: noop,
    dismissEval: noop,
    pinExpression: noop,
    unpinExpression: noop,
    refresh: noop,
    snapshot,
  };
  return { ...actual, useVariables: () => hook };
});

const kernelNamed = (text: string, hold?: Promise<void>) => {
  const base = debugKernel({ richInspectVariables: { data: { 'text/plain': text } } });
  if (!hold) return base;
  return {
    ...base,
    requestDebug: vi.fn((content: { command: string }) =>
      content.command === 'richInspectVariables'
        ? {
            done: hold.then(() => ({
              content: { success: true, body: { data: { 'text/plain': text } } },
            })),
          }
        : base.requestDebug(content as never),
    ),
  } as unknown as typeof base;
};
const richCalls = (k: DebugKernel & { requestDebug: ReturnType<typeof vi.fn> }) =>
  k.requestDebug.mock.calls.filter(c => c[0].command === 'richInspectVariables').length;

const copyBtn = () => screen.getByRole('button', { name: 'Copy value of arr' });

const setup = () => {
  const writeText = vi.fn(async (_text: string) => {});
  Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
  return { writeText };
};

describe('VariablesPanel row Copy when the kernel prop changes (#1336)', () => {
  it('writes nothing, and shows no Copied, when the kernel changed while the fetch was out', async () => {
    const { writeText } = setup();
    let release!: () => void;
    const held = new Promise<void>(resolve => (release = resolve));
    const a = kernelNamed('from A', held);
    const b = kernelNamed('from B');
    const ui = (k: typeof a) => <VariablesPanel kernel={k} status="idle" onClose={() => {}} />;
    const view = render(ui(a));
    await userEvent.click(copyBtn());
    await waitFor(() => expect(richCalls(a)).toBe(1));
    view.rerender(ui(b));
    await act(async () => release());
    await act(async () => new Promise(r => setTimeout(r, 50)));
    expect(writeText).not.toHaveBeenCalled();
    expect(copyBtn()).toHaveTextContent('⧉');
  });

  it('asks the new kernel, and copies its text, after the kernel changed', async () => {
    const { writeText } = setup();
    const a = kernelNamed('from A');
    const b = kernelNamed('from B');
    const ui = (k: typeof a) => <VariablesPanel kernel={k} status="idle" onClose={() => {}} />;
    const view = render(ui(a));
    await userEvent.click(copyBtn());
    await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('from A'));
    expect(richCalls(a)).toBe(1);
    view.rerender(ui(b));
    await userEvent.click(copyBtn());
    await waitFor(() => expect(writeText).toHaveBeenLastCalledWith('from B'));
    expect(richCalls(b)).toBe(1);
    expect(richCalls(a)).toBe(1);
  });
});
