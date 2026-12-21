import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { FromKernel } from './lib/kernel-relay';

// The kernel web view's page, with cdp-kernel's browser kernel faked.

type Listener = (channel: string, msg: unknown) => void;
const mocks = vi.hoisted(() => ({
  kernels: [] as { send: ReturnType<typeof vi.fn>; listener?: Listener; close(): void }[],
  options: [] as Record<string, unknown>[],
  pyodideKernels: [] as {
    send: ReturnType<typeof vi.fn>;
    stop: ReturnType<typeof vi.fn>;
    listener?: Listener;
    close(): void;
  }[],
  pyodideOptions: [] as Record<string, unknown>[],
}));

vi.mock('@tlockney/cdp-kernel/browser/worker?worker&url', () => ({ default: '/worker.js' }));
vi.mock('@tlockney/cdp-kernel/browser', async importOriginal => ({
  SQL_MODULES: (await importOriginal<typeof import('@tlockney/cdp-kernel/browser')>()).SQL_MODULES,
  startBrowserKernel: (options: Record<string, unknown>) => {
    mocks.options.push(options);
    let close!: () => void;
    const kernel = {
      send: vi.fn(),
      listener: undefined as Listener | undefined,
      close: () => close(),
      closed: new Promise<void>(r => (close = r)),
      onMessage(l: Listener) {
        kernel.listener = l;
        return () => {};
      },
    };
    mocks.kernels.push(kernel);
    return kernel;
  },
}));
vi.mock('./lib/pyodide-host', () => ({
  startPyodideHostKernel: (options: Record<string, unknown>) => {
    mocks.pyodideOptions.push(options);
    let close!: () => void;
    const kernel = {
      send: vi.fn(),
      stop: vi.fn(),
      listener: undefined as Listener | undefined,
      close: () => close(),
      closed: new Promise<void>(r => (close = r)),
      onMessage(l: Listener) {
        kernel.listener = l;
        return () => {};
      },
    };
    mocks.pyodideKernels.push(kernel);
    return kernel;
  },
}));

// The real one, watched: which requests it sees.
vi.mock('./lib/duckdb-files', async importOriginal => {
  const real = await importOriginal<typeof import('./lib/duckdb-files')>();
  return { ...real, noteKernelRequest: vi.fn(real.noteKernelRequest) };
});
const { noteKernelRequest } = await import('./lib/duckdb-files');

const posted: FromKernel[] = [];
const stubWebkit = () =>
  vi.stubGlobal('webkit', {
    messageHandlers: { kernelHost: { postMessage: (m: FromKernel) => posted.push(m) } },
  });
stubWebkit();
const { deliver, deviceOptions, parseParams } = await import('./kernel-host');
// The setup unstubs globals between tests.
beforeEach(stubWebkit);

const json = (msg: unknown) => JSON.stringify(msg);

describe('kernel host page', () => {
  it('says it is ready, then runs one kernel per id and tags what it sends with the run', async () => {
    expect(posted).toEqual([{ op: 'ready' }]);
    deliver({ kernel: 'k1', op: 'start', run: 1 });
    const [kernel] = mocks.kernels;
    deliver({ kernel: 'k1', op: 'send', channel: 'shell', json: json({ buffers: ['AQI='] }) });
    deliver({ kernel: 'k1', op: 'send', channel: 'iopub', json: json({}) });
    deliver({ kernel: 'nope', op: 'send', channel: 'shell', json: json({}) });
    expect(kernel!.send).toHaveBeenCalledTimes(1);
    const [channel, msg] = kernel!.send.mock.calls[0]!;
    expect(channel).toBe('shell');
    expect([...new Uint8Array((msg as { buffers: ArrayBuffer[] }).buffers[0]!)]).toEqual([1, 2]);

    kernel!.listener!('iopub', { header: {}, buffers: [new Uint8Array([1, 2])] });
    kernel!.close();
    await Promise.resolve();
    await Promise.resolve();
    expect(posted.slice(1)).toEqual([
      {
        kernel: 'k1',
        run: 1,
        op: 'message',
        channel: 'iopub',
        json: json({ header: {}, buffers: ['AQI='] }),
      },
      { kernel: 'k1', run: 1, op: 'closed' },
    ]);
  });

  it('gives the kernel TypeScript for typed help (#668)', () => {
    deliver({ kernel: 't1', op: 'start', run: 9 });
    const ts = mocks.options.at(-1)?.typescript as Record<string, unknown>;
    expect(typeof ts.createWorker).toBe('function');
    for (const key of ['module', 'libs', 'runtimeTypes']) {
      expect(new URL(ts[key] as string).pathname).toMatch(/\/kernel-typescript\//);
    }
  });

  it("passes a start's parameters to the kernel as jupyter.params", () => {
    deliver({ kernel: 'p1', op: 'start', run: 7, params: '{"name":"Ada","n":2}' });
    expect(mocks.options.at(-1)?.params).toEqual({ name: 'Ada', n: 2 });
    deliver({ kernel: 'p2', op: 'start', run: 8 });
    expect(mocks.options.at(-1)?.params).toBeUndefined();
  });

  it('reads only a JSON object as parameters', () => {
    expect(parseParams('{}')).toEqual({});
    expect(parseParams(undefined)).toBeUndefined();
    expect(parseParams('')).toBeUndefined();
    expect(parseParams('[1]')).toBeUndefined();
    expect(parseParams('null')).toBeUndefined();
    expect(parseParams('nope')).toBeUndefined();
  });

  it('gives kernels the device preload only when the app registered its handler', () => {
    expect(deviceOptions()).toEqual({});
    vi.stubGlobal('webkit', {
      messageHandlers: {
        kernelHost: { postMessage: () => {} },
        device: { postMessage: async () => ({}) },
      },
    });
    const options = deviceOptions() as {
      preload?: string[];
      host?: unknown;
      capabilities?: unknown;
    };
    expect(options.preload).toHaveLength(1);
    expect(new URL(options.preload![0]!).pathname).toMatch(/preload/);
    expect(typeof options.host).toBe('function');
    expect(options.capabilities).toEqual({ device: true });
  });

  it('starts kernels with the device options and sql-files preload', () => {
    vi.stubGlobal('webkit', {
      messageHandlers: {
        kernelHost: { postMessage: () => {} },
        device: { postMessage: async () => ({}) },
      },
    });
    deliver({ kernel: 'dev', op: 'start', run: 2 });
    const withDevice = mocks.options.at(-1) as { preload?: string[]; capabilities?: unknown };
    expect(withDevice).toMatchObject({ capabilities: { device: true } });
    expect(withDevice.preload?.some(u => /sql-preload/.test(u))).toBe(true);
    expect(withDevice.preload?.some(u => /preload/.test(u) && !/sql-preload/.test(u))).toBe(true);
  });

  it('starts kernels with the sql-files preload even without the device handler', () => {
    deliver({ kernel: 'plain-sql', op: 'start', run: 5 });
    const plain = mocks.options.at(-1) as { preload?: string[]; capabilities?: unknown };
    expect(plain.capabilities).toBeUndefined();
    expect(plain.preload).toHaveLength(1);
    expect(plain.preload![0]).toMatch(/sql-preload/);
  });

  it("tells Swift each kernel's device owner, for the permission ledger (#383)", () => {
    const got: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        kernelHost: { postMessage: (m: unknown) => got.push(m) },
        device: { postMessage: async () => ({}) },
      },
    });
    deliver({ kernel: 'o1', op: 'start', run: 3 });
    const owner = (mocks.options.at(-1)!.host as { owner: number }).owner;
    expect(got).toEqual([{ kernel: 'o1', op: 'owner', owner }]);
  });

  it('says no owner without the device handler', () => {
    const before = posted.length;
    deliver({ kernel: 'plain', op: 'start', run: 4 });
    expect(posted.slice(before)).toEqual([]);
  });

  it("releases a kernel's device handler when the kernel closes, and only that one", async () => {
    const sent: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        kernelHost: { postMessage: () => {} },
        device: { postMessage: async (m: unknown) => (sent.push(m), {}) },
      },
    });
    deliver({ kernel: 'a', op: 'start', run: 5 });
    const a = mocks.kernels.at(-1)!;
    const aOwner = (mocks.options.at(-1)!.host as { owner: number }).owner;
    deliver({ kernel: 'b', op: 'start', run: 6 });
    a.close();
    await Promise.resolve();
    expect(sent).toEqual([{ owner: aOwner, release: true }]);
  });

  it.each(['control', 'shell'])(
    "doesn't say closed for a kernel shut down on %s (#394)",
    async channel => {
      posted.length = 0;
      deliver({ kernel: 'r', op: 'start', run: 7 });
      const old = mocks.kernels.at(-1)!;
      const shutdown = { header: { msg_type: 'shutdown_request' }, content: { restart: false } };
      deliver({ kernel: 'r', op: 'send', channel, json: json(shutdown) });
      expect(old.send).toHaveBeenCalledOnce();
      old.close();
      await Promise.resolve();
      await Promise.resolve();
      expect(posted).toEqual([]);
    },
  );

  it('stops a kernel: its Worker is asked to end, and nothing it sends after goes anywhere', async () => {
    posted.length = 0;
    deliver({ kernel: 's', op: 'start', run: 8 });
    const old = mocks.kernels.at(-1)!;
    deliver({ kernel: 's', op: 'stop' });
    expect(old.send).toHaveBeenCalledOnce();
    const [channel, msg] = old.send.mock.calls[0]!;
    expect(channel).toBe('control');
    expect(msg).toMatchObject({ header: { msg_type: 'shutdown_request' } });
    // A restart under the same id: the old run's late reply and end say
    // nothing, and the new one runs.
    deliver({ kernel: 's', op: 'start', run: 9 });
    const next = mocks.kernels.at(-1)!;
    old.listener!('control', { header: { msg_type: 'shutdown_reply' } });
    old.close();
    await Promise.resolve();
    await Promise.resolve();
    expect(posted).toEqual([]);
    deliver({ kernel: 's', op: 'send', channel: 'shell', json: json({ n: 1 }) });
    expect(next.send).toHaveBeenCalledWith('shell', { n: 1 });
    next.listener!('iopub', { n: 2 });
    expect(posted).toEqual([
      { kernel: 's', run: 9, op: 'message', channel: 'iopub', json: json({ n: 2 }) },
    ]);
  });

  it('a start under a running id replaces that kernel', () => {
    deliver({ kernel: 't', op: 'start', run: 10 });
    const old = mocks.kernels.at(-1)!;
    deliver({ kernel: 't', op: 'start', run: 11 });
    expect(old.send).toHaveBeenCalledWith(
      'control',
      expect.objectContaining({
        header: expect.objectContaining({ msg_type: 'shutdown_request' }),
      }),
    );
  });

  // #794: a cell that may use SQL starts the page's DuckDB download.
  it('shows each request it passes on to DuckDB’s loader', () => {
    deliver({ kernel: 's1', op: 'start', run: 1 });
    vi.mocked(noteKernelRequest).mockClear();
    const execute = {
      header: { msg_type: 'execute_request' },
      content: { code: 'await jupyter.sql`select 1`' },
    };
    deliver({ kernel: 's1', op: 'send', channel: 'shell', json: json(execute) });
    deliver({ kernel: 's1', op: 'send', channel: 'iopub', json: json(execute) });
    expect(vi.mocked(noteKernelRequest).mock.calls).toEqual([[execute]]);
  });

  it('terminates spawned workers on stop and rejects late worker relaunches (#945)', async () => {
    const terminated: Worker[] = [];
    vi.stubGlobal(
      'Worker',
      class {
        terminate = vi.fn(() => {
          terminated.push(this as unknown as Worker);
        });
      },
    );
    deliver({ kernel: 'w1', op: 'start', run: 12 });
    const opts = mocks.options.at(-1) as {
      createWorker: () => Worker;
      typescript: { createWorker: () => Worker };
    };
    const runtimeWorker = opts.createWorker();
    const tsWorker = opts.typescript.createWorker();

    deliver({ kernel: 'w1', op: 'stop' });
    expect(terminated).toEqual([runtimeWorker, tsWorker]);
    expect(() => opts.createWorker()).toThrow(/stopped/i);
    expect(() => opts.typescript.createWorker()).toThrow(/stopped/i);

    deliver({ kernel: 'w2', op: 'start', run: 13 });
    const opts2 = mocks.options.at(-1) as { createWorker: () => Worker };
    const kernel2 = mocks.kernels.at(-1)!;
    const w2 = opts2.createWorker();
    deliver({
      kernel: 'w2',
      op: 'send',
      channel: 'shell',
      json: json({ header: { msg_type: 'shutdown_request' }, content: { restart: false } }),
    });
    expect(() => opts2.createWorker()).toThrow(/stopped/i);
    kernel2.close();
    await Promise.resolve();
    expect(terminated).toEqual([runtimeWorker, tsWorker, w2]);
  });

  it('starts a Pyodide kernel for name: "python" through the same relay without device or DuckDB preload (#292)', async () => {
    const got: FromKernel[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        kernelHost: { postMessage: (m: FromKernel) => got.push(m) },
        device: { postMessage: async () => ({}) },
      },
    });
    vi.mocked(noteKernelRequest).mockClear();

    deliver({
      kernel: 'py-1',
      op: 'start',
      run: 20,
      name: 'python',
      location: 'Ganymede/trips',
      params: '{"city":"Paris"}',
      allowPackageInstalls: false,
      contents: { baseUrl: 'http://127.0.0.1:8888/', token: 'tok' },
    });

    const py = mocks.pyodideKernels.at(-1)!;
    expect(mocks.pyodideOptions.at(-1)).toEqual({
      id: 'py-1',
      location: 'Ganymede/trips',
      params: '{"city":"Paris"}',
      allowPackageInstalls: false,
      contents: { baseUrl: 'http://127.0.0.1:8888/', token: 'tok' },
    });
    // No device owner message is posted for Python kernels.
    expect(got).toEqual([]);

    deliver({
      kernel: 'py-1',
      op: 'send',
      channel: 'shell',
      json: json({ header: { msg_type: 'comm_msg' }, buffers: ['AQI='] }),
    });
    expect(vi.mocked(noteKernelRequest)).not.toHaveBeenCalled();
    const [channel, decoded] = py.send.mock.calls[0]!;
    expect(channel).toBe('shell');
    expect([...new Uint8Array((decoded as { buffers: ArrayBuffer[] }).buffers[0]!)]).toEqual([
      1, 2,
    ]);

    py.listener!('iopub', { header: { msg_type: 'comm_msg' }, buffers: [new Uint8Array([3, 4])] });
    expect(got).toEqual([
      {
        kernel: 'py-1',
        run: 20,
        op: 'message',
        channel: 'iopub',
        json: json({ header: { msg_type: 'comm_msg' }, buffers: ['AwQ='] }),
      },
    ]);

    deliver({ kernel: 'py-1', op: 'stop' });
    expect(py.stop).toHaveBeenCalledOnce();
    // Late messages after stop are dropped.
    py.listener!('iopub', { header: { msg_type: 'status' } });
    expect(got).toHaveLength(1);
  });
});
