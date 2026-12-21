import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { KernelMessage } from '@jupyterlab/services';

const mocks = vi.hoisted(() => ({
  options: [] as Array<{
    createWorker: () => Worker;
    typescript?: { createWorker: () => Worker };
  }>,
  kernels: [] as Array<{
    send: ReturnType<typeof vi.fn>;
    close: () => void;
    closed: Promise<void>;
    onMessage: (listener: (channel: string, msg: unknown) => void) => () => void;
  }>,
}));

vi.mock('@tlockney/cdp-kernel/browser/worker?worker&url', () => ({ default: '/worker.js' }));
vi.mock('@tlockney/cdp-kernel/browser', async importOriginal => ({
  SQL_MODULES: (await importOriginal<typeof import('@tlockney/cdp-kernel/browser')>()).SQL_MODULES,
  startBrowserKernel: (options: (typeof mocks.options)[number]) => {
    mocks.options.push(options);
    let close!: () => void;
    const kernel = {
      send: vi.fn(),
      close: () => close(),
      closed: new Promise<void>(resolve => {
        close = resolve;
      }),
      onMessage: () => () => {},
    };
    mocks.kernels.push(kernel);
    return kernel;
  },
}));

function fakeWorkerFactory() {
  const created: Array<{ terminate: ReturnType<typeof vi.fn> }> = [];
  const create = vi.fn(() => {
    const worker = { terminate: vi.fn() };
    created.push(worker);
    return worker as unknown as Worker;
  });
  return { created, create };
}

beforeEach(() => {
  mocks.options.length = 0;
  mocks.kernels.length = 0;
  vi.stubGlobal(
    'Worker',
    class {
      terminate = vi.fn();
    },
  );
});

describe('createWorkerTracker', () => {
  it('terminates all spawned workers and refuses late launches after stop/terminateAll', async () => {
    const { createWorkerTracker } = await import('./kernel-workers');
    const tracker = createWorkerTracker();
    const runtime = fakeWorkerFactory();
    const ts = fakeWorkerFactory();

    const spawnRuntime = tracker.wrap(runtime.create);
    const wrappedTs = tracker.wrapTypescript({ createWorker: ts.create, extra: 'kept' });

    const w1 = spawnRuntime();
    const w2 = wrappedTs.createWorker();
    expect(wrappedTs.extra).toBe('kept');
    expect(w1).toBe(runtime.created[0]);
    expect(w2).toBe(ts.created[0]);

    tracker.stop();
    expect(() => spawnRuntime()).toThrow(/stopped/i);
    expect(() => wrappedTs.createWorker()).toThrow(/stopped/i);
    expect(runtime.created[0]!.terminate).not.toHaveBeenCalled();

    tracker.terminateAll();
    expect(runtime.created[0]!.terminate).toHaveBeenCalledTimes(1);
    expect(ts.created[0]!.terminate).toHaveBeenCalledTimes(1);

    // Repeating terminateAll is idempotent.
    tracker.terminateAll();
    expect(runtime.created[0]!.terminate).toHaveBeenCalledTimes(1);
  });
});

describe('CdpBrowserKernel worker cleanup (#945)', () => {
  it('terminates runtime + TypeScript workers on dispose and blocks post-dispose relaunches', async () => {
    const terminated: Worker[] = [];
    vi.stubGlobal(
      'Worker',
      class {
        terminate = vi.fn(() => {
          terminated.push(this as unknown as Worker);
        });
      },
    );

    const { CdpBrowserKernel } = await import('./cdp-kernel');
    const kernel = new CdpBrowserKernel({
      id: 'k1',
      name: 'cdp-browser',
      location: '',
      sendMessage: vi.fn(),
    });
    const opts = mocks.options.at(-1)!;
    const runtimeWorker = opts.createWorker();
    const tsWorker = opts.typescript!.createWorker();

    kernel.dispose();
    expect(terminated).toEqual([runtimeWorker, tsWorker]);

    // A queued comm_close reaching KernelCore.#ensureTarget after shutdown_request cannot spawn a Worker.
    expect(() => opts.createWorker()).toThrow(/stopped/i);
    expect(() => opts.typescript!.createWorker()).toThrow(/stopped/i);
    expect(terminated).toHaveLength(2);

    // Post-dispose shell messages are ignored cleanly.
    const inner = mocks.kernels.at(-1)!;
    const sendCountAfterDispose = inner.send.mock.calls.length;
    await kernel.handleMessage({
      channel: 'shell',
      header: { msg_id: 'm1', msg_type: 'comm_close', session: 's1' },
      parent_header: {},
      metadata: {},
      content: { comm_id: 'c1' },
    } as unknown as KernelMessage.IMessage);
    expect(inner.send).toHaveBeenCalledTimes(sendCountAfterDispose);
  });

  it('blocks late relaunches on shutdown_request and terminates workers when closed', async () => {
    const terminated: Worker[] = [];
    vi.stubGlobal(
      'Worker',
      class {
        terminate = vi.fn(() => {
          terminated.push(this as unknown as Worker);
        });
      },
    );

    const { CdpBrowserKernel } = await import('./cdp-kernel');
    const kernel = new CdpBrowserKernel({
      id: 'k2',
      name: 'cdp-browser',
      location: '',
      sendMessage: vi.fn(),
    });
    const opts = mocks.options.at(-1)!;
    const runtimeWorker = opts.createWorker();

    await kernel.handleMessage({
      channel: 'control',
      header: { msg_id: 'm2', msg_type: 'shutdown_request', session: 's2' },
      parent_header: {},
      metadata: {},
      content: { restart: false },
    } as unknown as KernelMessage.IMessage);

    expect(() => opts.createWorker()).toThrow(/stopped/i);
    expect(terminated).toEqual([]);

    mocks.kernels.at(-1)!.close();
    await Promise.resolve();
    expect(terminated).toEqual([runtimeWorker]);
  });
});
